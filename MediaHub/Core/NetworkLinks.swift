import Foundation

/// A network the app has recognised before, kept so Settings can list it and the user can organise it even when
/// nothing is saved for it yet.
struct SeenNetwork: Codable, Equatable {
    var name: String
    var kind: String
    var lastSeen: Date
}

/// "For as long as this connection lasts, treat it as that network": the answer to "which network is this?" when
/// the app cannot tell (only the router's IP address is known and several networks share it).
struct ManualNetworkChoice: Codable, Equatable {
    /// The detected key the choice was made on. It stops applying when the detected key changes.
    var raw: String
    var target: String
    var at: Date
}

/// The user's own organisation of networks, on top of what the app can detect.
///
/// - Links: a detected network can be linked to another one ("this is also my home"), so both share one set of
///   saved sources and quality filters. A link maps the detected key to the main key. Links are one level deep:
///   the main key never links onward.
/// - Seen networks: every network the app has recognised, with its automatic name.
/// - The manual choice, for the current connection only.
///
/// Everything is stored as a JSON string in UserDefaults, like `NetworkNames`, so Settings can watch it with
/// `@AppStorage` and it travels in a settings backup.
enum NetworkLinks {
    static let linksKey = "network.links"
    static let seenKey = "network.seen"
    static let choiceKey = "network.choice"
    private static let claimedKey = "network.legacyClaimed"
    private static let maxSeen = 60
    private static let choiceLifetime: TimeInterval = 24 * 3600

    // MARK: Storage

    private static func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let raw = UserDefaults.standard.string(forKey: key), let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func save<T: Encodable>(_ value: T, key: String, empty: Bool) {
        if empty {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value), let out = String(data: data, encoding: .utf8) else { return }
        UserDefaults.standard.set(out, forKey: key)
    }

    // MARK: Links

    static func links() -> [String: String] {
        load([String: String].self, key: linksKey) ?? [:]
    }

    private static func saveLinks(_ d: [String: String]) {
        save(d, key: linksKey, empty: d.isEmpty)
    }

    /// The main key of the group a key belongs to (the key itself when it is not linked).
    static func resolvedKey(_ key: String) -> String {
        let d: [String: String] = links()
        var k: String = key
        var hops = 0
        while let next = d[k], next != k, hops < 4 {
            k = next
            hops += 1
        }
        return k
    }

    /// The keys linked to a main key, not counting the key itself.
    static func aliases(of main: String) -> [String] {
        let d: [String: String] = links()
        let keys: [String] = d.keys.filter { $0 != main && resolvedKey($0) == main }
        return keys.sorted()
    }

    /// Links `alias` to `target`'s group. Aliases of `alias` follow it. Does nothing when both are already the same
    /// network. Saved data is not touched here; `NetworkOrganizer.merge` moves it.
    @discardableResult
    static func link(_ alias: String, to target: String) -> Bool {
        let main: String = resolvedKey(target)
        guard main != alias, main != resolvedKey(alias) else { return false }
        var d: [String: String] = links()
        for (k, v) in d where v == alias { d[k] = main }
        d[alias] = main
        saveLinks(d)
        return true
    }

    static func unlink(_ alias: String) {
        var d: [String: String] = links()
        d[alias] = nil
        saveLinks(d)
    }

    /// Removes a main key's group: every key that was linked to it becomes its own network again.
    static func dissolve(_ main: String) {
        var d: [String: String] = links()
        for (k, v) in d where v == main || k == main { d[k] = nil }
        saveLinks(d)
    }

    static func clearAllLinks() {
        UserDefaults.standard.removeObject(forKey: linksKey)
    }

    // MARK: Seen networks

    static func seen() -> [String: SeenNetwork] {
        load([String: SeenNetwork].self, key: seenKey) ?? [:]
    }

    private static func saveSeen(_ d: [String: SeenNetwork]) {
        save(d, key: seenKey, empty: d.isEmpty)
    }

    /// Notes a detected network. Writes at most once an hour per network unless its name changed.
    static func remember(_ id: NetworkIdentity) {
        guard id.kind != .other else { return }
        var d: [String: SeenNetwork] = seen()
        let now = Date()
        if let e = d[id.key], e.name == id.name, e.kind == id.kind.rawValue, now.timeIntervalSince(e.lastSeen) < 3600 {
            return
        }
        d[id.key] = SeenNetwork(name: id.name, kind: id.kind.rawValue, lastSeen: now)
        prune(&d)
        saveSeen(d)
    }

    /// Keeps the list short: the oldest networks nobody refers to go first.
    private static func prune(_ d: inout [String: SeenNetwork]) {
        guard d.count > maxSeen else { return }
        let keep: Set<String> = referencedKeys()
        let oldestFirst: [String] = d.filter { !keep.contains($0.key) }
            .sorted { $0.value.lastSeen < $1.value.lastSeen }
            .map { $0.key }
        var extra: Int = d.count - maxSeen
        for k in oldestFirst where extra > 0 {
            d[k] = nil
            extra -= 1
        }
    }

    /// Keys that have a link, a name or saved settings.
    private static func referencedKeys() -> Set<String> {
        var keys: Set<String> = savedDataKeys()
        let l: [String: String] = links()
        keys.formUnion(l.keys)
        keys.formUnion(l.values)
        keys.formUnion(NetworkNames.all().keys)
        return keys
    }

    /// Networks with a pinned source or a quality filter saved. Read straight from UserDefaults, so it works
    /// anywhere (the pins live in `PinnedSources`, which the views get from the environment).
    static func savedDataKeys() -> Set<String> {
        var keys: Set<String> = []
        if let data = UserDefaults.standard.data(forKey: "pinned.sources.network"),
           let d = try? JSONDecoder().decode([String: [String: Pin]].self, from: data) {
            for (k, v) in d where !v.isEmpty { keys.insert(k) }
        }
        let quality: String = UserDefaults.standard.string(forKey: QualityPrefs.storageKey) ?? ""
        keys.formUnion(QualityPrefs.networkKeys(in: quality))
        return keys
    }

    /// The automatic name of a network key: the name it was seen under, else one read from the key.
    static func autoName(for key: String) -> String {
        if let e = seen()[key] { return e.name }
        switch key {
        case "cellular": return "Cellular"
        case "hotspot": return "Personal Hotspot"
        case "wifi": return "Wi-Fi"
        case "wired": return "Ethernet"
        default:
            if key.hasPrefix("ssid:") { return String(key.dropFirst(5)) }
            if key.hasPrefix("wifi:") { return "Wi-Fi (\(key.dropFirst(5)))" }
            if key.hasPrefix("wired:") { return "Ethernet (\(key.dropFirst(6)))" }
            if key.hasPrefix("gw:") { return "Wi-Fi (router \(NetworkIdentity.shortMAC(String(key.dropFirst(3)))))" }
            return "Network"
        }
    }

    /// The name to show: the one the user gave, else the automatic one.
    static func title(for key: String) -> String {
        NetworkNames.name(forKey: key) ?? autoName(for: key)
    }

    /// A network the user made up by name, for places the app cannot recognise by itself.
    @discardableResult
    static func createNetwork(named name: String, kind: NetworkIdentity.Kind = .wifi) -> String {
        let trimmed: String = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let key: String = "custom:" + UUID().uuidString
        var d: [String: SeenNetwork] = seen()
        d[key] = SeenNetwork(name: trimmed.isEmpty ? "Network" : trimmed, kind: kind.rawValue, lastSeen: Date())
        saveSeen(d)
        return key
    }

    static func forgetSeen(_ keys: [String]) {
        var d: [String: SeenNetwork] = seen()
        for k in keys { d[k] = nil }
        saveSeen(d)
    }

    // MARK: Manual choice for this connection

    static func manualChoice() -> ManualNetworkChoice? {
        guard let c = load(ManualNetworkChoice.self, key: choiceKey) else { return nil }
        return Date().timeIntervalSince(c.at) < choiceLifetime ? c : nil
    }

    static func setManualChoice(raw: String, target: String) {
        save(ManualNetworkChoice(raw: raw, target: target, at: Date()), key: choiceKey, empty: false)
    }

    static func clearManualChoice() {
        UserDefaults.standard.removeObject(forKey: choiceKey)
    }

    // MARK: Resolving

    /// The identity to use for settings: the detected one, run through the user's links and manual choice.
    static func resolve(_ raw: NetworkIdentity) -> NetworkIdentity {
        guard raw.kind != .other else { return raw }
        remember(raw)
        var key: String = raw.key
        var how: NetworkIdentity.Choice = .automatic
        if let c = manualChoice(), c.raw == raw.key {
            key = resolvedKey(c.target)
            how = .chosen
        } else {
            let linked: String = resolvedKey(raw.key)
            if linked != raw.key {
                key = linked
                how = .linked
            }
        }
        guard key != raw.key else { return raw }
        let entry: SeenNetwork? = seen()[key]
        let kind: NetworkIdentity.Kind = entry.flatMap { NetworkIdentity.Kind(rawValue: $0.kind) } ?? raw.kind
        return NetworkIdentity(key: key, name: autoName(for: key), kind: kind, method: raw.method,
                               detectedKey: raw.key, choice: how)
    }

    // MARK: Older saved settings

    /// Before the router's hardware address was used, a Wi-Fi network was saved under its router's IP
    /// ("wifi:192.168.1.1"). The first time a router's address is read for an IP, the settings saved under that IP
    /// carry over by linking the new key to the old one. Only the first network seen with that IP claims them,
    /// since the old key could belong to any of several networks that share it; Settings can undo the link.
    static func adoptLegacySettings(for raw: NetworkIdentity, gateway: String?) {
        guard raw.method == .routerMAC, let gateway else { return }
        let legacy: String = (raw.kind == .wired ? "wired:" : "wifi:") + gateway
        var claimed: Set<String> = Set(UserDefaults.standard.stringArray(forKey: claimedKey) ?? [])
        guard !claimed.contains(legacy) else { return }
        claimed.insert(legacy)
        UserDefaults.standard.set(Array(claimed).sorted(), forKey: claimedKey)
        guard links()[raw.key] == nil, resolvedKey(raw.key) == raw.key else { return }
        let used: Set<String> = savedDataKeys().union(NetworkNames.all().keys)
        guard used.contains(legacy) else { return }
        var d: [String: SeenNetwork] = seen()
        if d[legacy] == nil {
            d[legacy] = SeenNetwork(name: autoName(for: legacy), kind: raw.kind.rawValue, lastSeen: Date())
            saveSeen(d)
        }
        link(raw.key, to: legacy)
    }
}

/// Edits that touch saved settings as well as the links: merging two networks moves the pinned sources, the
/// quality filter and the name along.
@MainActor
enum NetworkOrganizer {
    /// Makes `key` the same network as `target`. What was saved for `key` moves to the target's group; where both
    /// have something, the target's wins.
    static func merge(_ key: String, into target: String, pins: PinnedSources) {
        let main: String = NetworkLinks.resolvedKey(target)
        guard main != key, main != NetworkLinks.resolvedKey(key) else { return }
        moveSettings(from: key, to: main, pins: pins)
        NetworkLinks.link(key, to: main)
        NetworkLinks.clearManualChoice()
        Connectivity.shared.refreshNetwork()
    }

    /// For the current, ambiguous connection only.
    static func choose(_ target: String, on raw: String) {
        NetworkLinks.setManualChoice(raw: raw, target: NetworkLinks.resolvedKey(target))
        Connectivity.shared.refreshNetwork()
    }

    /// Goes back to what was detected, for a connection that was linked or chosen.
    static func useDetected(_ raw: String) {
        NetworkLinks.clearManualChoice()
        NetworkLinks.unlink(raw)
        Connectivity.shared.refreshNetwork()
    }

    static func unlink(_ key: String) {
        NetworkLinks.unlink(key)
        Connectivity.shared.refreshNetwork()
    }

    /// Clears the pinned sources and the quality filter saved for a network, keeping the network itself.
    static func forgetSettings(_ key: String, pins: PinnedSources) {
        pins.clearPins(forNetwork: key)
        let quality: String = UserDefaults.standard.string(forKey: QualityPrefs.storageKey) ?? ""
        UserDefaults.standard.set(QualityPrefs.clearing(quality, networkKey: key), forKey: QualityPrefs.storageKey)
    }

    /// Removes a network completely: its settings, its name and its links.
    static func forget(_ key: String, pins: PinnedSources) {
        let group: [String] = [key] + NetworkLinks.aliases(of: key)
        for k in group {
            forgetSettings(k, pins: pins)
            NetworkNames.set(nil, forKey: k)
        }
        NetworkLinks.dissolve(key)
        NetworkLinks.forgetSeen(group)
        if let c = NetworkLinks.manualChoice(), group.contains(c.target) { NetworkLinks.clearManualChoice() }
        Connectivity.shared.refreshNetwork()
    }

    static func resetLinks() {
        NetworkLinks.clearAllLinks()
        NetworkLinks.clearManualChoice()
        Connectivity.shared.refreshNetwork()
    }

    private static func moveSettings(from key: String, to main: String, pins: PinnedSources) {
        pins.moveNetworkPins(from: key, to: main)
        let quality: String = UserDefaults.standard.string(forKey: QualityPrefs.storageKey) ?? ""
        UserDefaults.standard.set(QualityPrefs.moving(quality, from: key, to: main), forKey: QualityPrefs.storageKey)
        if NetworkNames.name(forKey: main) == nil, let n = NetworkNames.name(forKey: key) {
            NetworkNames.set(n, forKey: main)
        }
        NetworkNames.set(nil, forKey: key)
    }
}
