import Foundation
import Network
import NetworkExtension

/// Which network the device is on, as far as the app can tell without special entitlements.
///
/// Used to remember a different source per network (see `PinnedSources`): a lower quality on a phone hotspot, a
/// better one at home. The key is stable between launches; the name is only for display.
///
/// Detection, best first: the Wi-Fi name (needs an entitlement that sideloaded builds lack), the router's hardware
/// address (`GatewayMAC`), the router's IP address. The user can also link networks together or say which network
/// this is (see `NetworkLinks`); `key` is the result of all of that, `detectedKey` is what was detected.
struct NetworkIdentity: Equatable, Sendable {
    enum Kind: String, Sendable { case wifi, hotspot, cellular, wired, other }

    /// How the network was recognised.
    enum Method: String, Sendable {
        case wifiName, routerMAC, routerAddress, none
    }

    /// Whether the user changed what was detected.
    enum Choice: String, Sendable {
        case automatic
        /// The detected network is permanently linked to another one.
        case linked
        /// The user picked the network for as long as this connection lasts.
        case chosen
    }

    let key: String
    let name: String
    let kind: Kind
    let method: Method
    /// The key as detected, before links and the user's choice.
    let detectedKey: String
    let choice: Choice

    init(key: String, name: String, kind: Kind, method: Method = .none, detectedKey: String? = nil,
         choice: Choice = .automatic) {
        self.key = key
        self.name = name
        self.kind = kind
        self.method = method
        self.detectedKey = detectedKey ?? key
        self.choice = choice
    }

    static let unknown = NetworkIdentity(key: "other", name: "Unknown network", kind: .other)

    /// True when two different networks could produce this same identity (only the router's IP is known), so the
    /// user may want to say which one it is.
    var isAmbiguous: Bool {
        switch kind {
        case .wifi, .wired: return method == .routerAddress || method == .none
        case .hotspot: return method != .wifiName
        case .cellular, .other: return false
        }
    }

    /// What the path monitor can see on its own thread.
    struct Fingerprint: Sendable {
        var kind: Kind
        var gateway: String?

        /// The router's hardware address can be looked up for an IPv4 gateway on Wi-Fi or Ethernet. A phone's
        /// Personal Hotspot keeps sharing one identity on purpose.
        var canReadRouterMAC: Bool {
            guard kind == .wifi || kind == .wired, let gateway else { return false }
            return !gateway.contains(":")
        }
    }

    static func fingerprint(of path: Network.NWPath) -> Fingerprint {
        guard path.status == .satisfied else { return Fingerprint(kind: .other, gateway: nil) }
        let all: [String] = path.gateways.compactMap { endpoint -> String? in
            if case .hostPort(let host, _) = endpoint {
                // Drops the interface suffix ("fe80::1%en0" -> "fe80::1") so the key doesn't depend on it.
                return "\(host)".split(separator: "%").first.map(String.init)
            }
            return nil
        }
        // The IPv4 gateway is the useful one: it is what the MAC lookup needs, and an IPv6 link-local gateway
        // ("fe80::1") is the same on many routers.
        let v4: String? = all.first { !$0.contains(":") }
        let gateway: String? = v4 ?? all.first
        if path.usesInterfaceType(.wifi) {
            // A phone's Personal Hotspot is reported as an expensive Wi-Fi link.
            return Fingerprint(kind: path.isExpensive ? .hotspot : .wifi, gateway: gateway)
        }
        if path.usesInterfaceType(.cellular) { return Fingerprint(kind: .cellular, gateway: nil) }
        if path.usesInterfaceType(.wiredEthernet) { return Fingerprint(kind: .wired, gateway: gateway) }
        return Fingerprint(kind: .other, gateway: gateway)
    }

    /// The last two bytes of a MAC address, enough to tell two routers apart in a list ("d4:7e").
    static func shortMAC(_ mac: String) -> String {
        let parts: [Substring] = mac.split(separator: ":")
        return parts.suffix(2).joined(separator: ":")
    }

    static func make(_ f: Fingerprint, ssid: String?, mac: String? = nil) -> NetworkIdentity {
        switch f.kind {
        case .cellular:
            return NetworkIdentity(key: "cellular", name: "Cellular", kind: .cellular)
        case .hotspot:
            // Several hotspots look alike (same gateway), so they share one key unless the name is known.
            if let ssid { return NetworkIdentity(key: "ssid:\(ssid)", name: ssid, kind: .hotspot, method: .wifiName) }
            return NetworkIdentity(key: "hotspot", name: "Personal Hotspot", kind: .hotspot, method: .none)
        case .wifi:
            if let ssid { return NetworkIdentity(key: "ssid:\(ssid)", name: ssid, kind: .wifi, method: .wifiName) }
            if let g = f.gateway, let mac {
                return NetworkIdentity(key: "gw:\(mac)", name: "Wi-Fi (\(g) · \(shortMAC(mac)))", kind: .wifi,
                                       method: .routerMAC)
            }
            if let g = f.gateway {
                return NetworkIdentity(key: "wifi:\(g)", name: "Wi-Fi (\(g))", kind: .wifi, method: .routerAddress)
            }
            return NetworkIdentity(key: "wifi", name: "Wi-Fi", kind: .wifi, method: .none)
        case .wired:
            if let g = f.gateway, let mac {
                return NetworkIdentity(key: "gw:\(mac)", name: "Ethernet (\(g) · \(shortMAC(mac)))", kind: .wired,
                                       method: .routerMAC)
            }
            if let g = f.gateway {
                return NetworkIdentity(key: "wired:\(g)", name: "Ethernet (\(g))", kind: .wired, method: .routerAddress)
            }
            return NetworkIdentity(key: "wired", name: "Ethernet", kind: .wired, method: .none)
        case .other:
            return .unknown
        }
    }

    /// The router's hardware address, looked up off the main thread.
    static func routerMAC(gateway: String) async -> String? {
        await Task.detached(priority: .utility) { GatewayMAC.lookup(ip: gateway) }.value
    }

    /// The Wi-Fi name, or nil when the system won't give it (no entitlement, no location access, or not on Wi-Fi).
    static func currentSSID() async -> String? {
        guard let net = await NEHotspotNetwork.fetchCurrent() else { return nil }
        let name = net.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

/// Names the user gave to networks (the automatic ones read like "Wi-Fi (192.168.1.1)"), stored by network key.
/// Kept as one JSON string so Settings can watch it with `@AppStorage`.
enum NetworkNames {
    static let storageKey = "network.names"

    static func all() -> [String: String] {
        guard let raw = UserDefaults.standard.string(forKey: storageKey),
              let data = raw.data(using: .utf8),
              let d = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return d
    }

    static func name(for network: NetworkIdentity) -> String {
        all()[network.key] ?? network.name
    }

    static func name(forKey k: String) -> String? { all()[k] }

    static func set(_ name: String?, forKey k: String) {
        var d = all()
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { d[k] = nil } else { d[k] = trimmed }
        guard let data = try? JSONEncoder().encode(d), let out = String(data: data, encoding: .utf8) else { return }
        UserDefaults.standard.set(out, forKey: storageKey)
    }
}

/// The "Remember per network" switch (Settings -> Playback). On by default. Read from UserDefaults so non-view code,
/// like the pins and the quality filter, sees the same answer as the Settings toggle that writes it.
enum PerNetwork {
    static let key = "pinned.perNetwork"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}
