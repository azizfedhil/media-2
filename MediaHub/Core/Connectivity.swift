import Foundation
import Network
import Observation
import os

/// Network state readable from any thread without hopping to the main actor (image loading, cache decisions).
/// Written by `Connectivity`'s path monitor, so there is still only one NWPathMonitor in the app.
enum NetworkConditions {
    struct Snapshot: Sendable, Equatable {
        var online = true
        var expensive = false       // cellular or personal hotspot
        var constrained = false     // Low Data Mode
    }

    private static let lock = OSAllocatedUnfairLock(initialState: Snapshot())
    static var current: Snapshot { lock.withLock { $0 } }
    fileprivate static func set(_ s: Snapshot) { lock.withLock { $0 = s } }

    /// Optional, bandwidth- or battery-hungry extras (rotated high-res artwork) are only worth it on an unrestricted
    /// connection with no power pressure.
    static var upgradesAllowed: Bool {
        let n = current, p = ProcessInfo.processInfo
        return n.online && !n.expensive && !n.constrained
            && !p.isLowPowerModeEnabled && p.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }
}

/// Always-on reachability for the offline start and the downloader.
/// `isOnline` is nil until the first path update arrives (a few ms after launch).
@MainActor @Observable
final class Connectivity {
    static let shared = Connectivity()
    private(set) var isOnline: Bool?
    /// Which network the device is on right now (see `NetworkIdentity`). Observable, so views that depend on
    /// per-network settings refresh when the user moves between Wi-Fi, a hotspot and cellular.
    /// This is what settings are saved under: the detected network after the user's links and choice (see
    /// `NetworkLinks`). `detected` is the network as recognised, before any of that.
    private(set) var network = NetworkIdentity.unknown
    private(set) var detected = NetworkIdentity.unknown
    /// Bumped for each path update, so a slow lookup that finishes late cannot overwrite a newer answer.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var macRetry: Task<Void, Never>?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private let queue = DispatchQueue(label: "connectivity", qos: .utility)

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            NetworkConditions.set(.init(online: online, expensive: path.isExpensive, constrained: path.isConstrained))
            let fingerprint = NetworkIdentity.fingerprint(of: path)
            Task { @MainActor in
                self?.isOnline = online
                await self?.updateNetwork(fingerprint)
            }
        }
        monitor.start(queue: queue)
    }

    /// Works out which network this is. The Wi-Fi name needs the Wi-Fi Information entitlement and location access,
    /// which sideloaded builds don't have. Without it the router's hardware address is read from the ARP table
    /// (see `GatewayMAC`), and failing that the router's IP address is used. The ARP entry can take a moment to
    /// exist right after joining a network, so the lookup is retried a few times in the background.
    private func updateNetwork(_ fingerprint: NetworkIdentity.Fingerprint) async {
        generation += 1
        let mine: Int = generation
        macRetry?.cancel()
        if fingerprint.kind == .other || fingerprint.kind == .cellular {
            // Leaving a network ends a choice made for it.
            NetworkLinks.clearManualChoice()
        }
        let hasWiFi = fingerprint.kind == .wifi || fingerprint.kind == .hotspot
        let ssid = hasWiFi ? await NetworkIdentity.currentSSID() : nil
        guard mine == generation else { return }
        var mac: String? = nil
        if ssid == nil, fingerprint.canReadRouterMAC, let g = fingerprint.gateway {
            mac = await NetworkIdentity.routerMAC(gateway: g)
            guard mine == generation else { return }
        }
        publish(fingerprint, ssid: ssid, mac: mac)
        if ssid == nil, mac == nil, fingerprint.canReadRouterMAC {
            retryMAC(fingerprint, generation: mine)
        }
    }

    private func retryMAC(_ fingerprint: NetworkIdentity.Fingerprint, generation mine: Int) {
        guard let g = fingerprint.gateway else { return }
        macRetry = Task { @MainActor [weak self] in
            let delays: [Int] = [1000, 2500, 5000, 10000]
            for ms in delays {
                try? await Task.sleep(for: .milliseconds(ms))
                guard !Task.isCancelled, let self, self.generation == mine else { return }
                if let mac = await NetworkIdentity.routerMAC(gateway: g) {
                    guard !Task.isCancelled, self.generation == mine else { return }
                    self.publish(fingerprint, ssid: nil, mac: mac)
                    return
                }
            }
        }
    }

    private func publish(_ fingerprint: NetworkIdentity.Fingerprint, ssid: String?, mac: String?) {
        let raw: NetworkIdentity = NetworkIdentity.make(fingerprint, ssid: ssid, mac: mac)
        // A choice made for one connection does not follow the phone to another.
        if let c = NetworkLinks.manualChoice(), c.raw != raw.key {
            if raw.method == .routerMAC, let g = fingerprint.gateway, c.raw == "wifi:\(g)" || c.raw == "wired:\(g)" {
                // Same connection, now recognised by its router's address instead of its IP.
                NetworkLinks.setManualChoice(raw: raw.key, target: c.target)
            } else {
                NetworkLinks.clearManualChoice()
            }
        }
        NetworkLinks.adoptLegacySettings(for: raw, gateway: fingerprint.gateway)
        if raw != detected { detected = raw }
        let next: NetworkIdentity = NetworkLinks.resolve(raw)
        if next != network { network = next }
    }

    /// Applies the user's links and choice again, after Settings changed them.
    func refreshNetwork() {
        let next: NetworkIdentity = NetworkLinks.resolve(detected)
        if next != network { network = next }
    }

    /// Waits (max ~1.5 s) for the first path so a fresh launch doesn't read "offline" by mistake.
    func ready() async -> Bool {
        var waited = 0
        while isOnline == nil && waited < 15 {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        return isOnline ?? true
    }
}
