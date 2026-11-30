import SwiftUI

/// Settings -> Playback -> Networks: which network you are on, whether sources are remembered per network, and what
/// has been saved for each one.
///
/// A sideloaded build cannot read the Wi-Fi name, so the app recognises a network by its router's hardware address
/// (or, failing that, its IP address). When that is not enough, everything can be organised by hand here: say which
/// network you are on, link several addresses into one network, merge two networks, rename or forget them.
struct NetworkSettingsView: View {
    @Environment(PinnedSources.self) private var pins
    @AppStorage(PerNetwork.key) private var perNetwork = true
    @AppStorage(QualityPrefs.storageKey) private var qualityRaw = ""
    // Only read, so the lists refresh after a rename, a link or a choice.
    @AppStorage(NetworkNames.storageKey) private var namesRaw = ""
    @AppStorage(NetworkLinks.linksKey) private var linksRaw = ""
    @AppStorage(NetworkLinks.seenKey) private var seenRaw = ""
    @AppStorage(NetworkLinks.choiceKey) private var choiceRaw = ""
    @State private var showChooser = false
    @State private var confirmReset = false
    @State private var renaming: String?
    @State private var draftName = ""

    private var current: NetworkIdentity { Connectivity.shared.network }
    private var detected: NetworkIdentity { Connectivity.shared.detected }

    private var canChoose: Bool {
        switch current.kind {
        case .wifi, .wired, .hotspot: return true
        case .cellular, .other: return false
        }
    }

    /// Networks to list: those with something saved, those seen before and the one you are on, without the keys
    /// that are linked to another network (they are shown inside it).
    private var listedKeys: [String] {
        _ = linksRaw; _ = seenRaw; _ = qualityRaw; _ = namesRaw
        var keys: Set<String> = Set(pins.networksWithPins.map { $0.key })
        keys.formUnion(QualityPrefs.networkKeys(in: qualityRaw))
        keys.formUnion(NetworkLinks.seen().keys)
        keys.formUnion(NetworkLinks.links().values)
        if current.kind != .other { keys.insert(current.key) }
        let linkedAway: Set<String> = Set(NetworkLinks.links().keys)
        let main: [String] = keys.subtracting(linkedAway).sorted()
        let now: String = current.key
        return main.sorted { a, b in
            if a == now { return true }
            if b == now { return false }
            let first: String = title(for: a)
            let second: String = title(for: b)
            return first.localizedCaseInsensitiveCompare(second) == .orderedAscending
        }
    }

    private var hasLinksOrChoice: Bool { !NetworkLinks.links().isEmpty || NetworkLinks.manualChoice() != nil }

    private func title(for key: String) -> String {
        _ = namesRaw; _ = seenRaw
        return NetworkLinks.title(for: key)
    }

    private func summary(for key: String) -> String {
        _ = linksRaw
        let extra: Int = NetworkLinks.aliases(of: key).count
        var text: String = NetworkSavedSummary.text(for: key, pins: pins, qualityRaw: qualityRaw)
        if extra > 0 { text += " · \(extra) linked" }
        return text
    }

    private var iconName: String {
        switch current.kind {
        case .wifi: return "wifi"
        case .hotspot: return "personalhotspot"
        case .cellular: return "antenna.radiowaves.left.and.right"
        case .wired: return "network"
        case .other: return "wifi.slash"
        }
    }

    private var recognizedText: String {
        _ = choiceRaw; _ = linksRaw
        switch current.choice {
        case .chosen:
            return "You picked this network. It applies until you leave this connection."
        case .linked:
            return "Linked to \(NetworkLinks.title(for: current.key)). Detected as \(NetworkLinks.autoName(for: current.detectedKey))."
        case .automatic:
            switch current.method {
            case .wifiName: return "Recognized by its Wi-Fi name."
            case .routerMAC: return "Recognized by your router's hardware address."
            case .routerAddress: return "Only your router's IP address could be read, so another network with the same address looks identical."
            case .none:
                if current.kind == .cellular { return "Mobile data." }
                if current.kind == .hotspot { return "All Personal Hotspots are treated as one network." }
                return "Couldn't tell which network this is."
            }
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Remember per network", isOn: $perNetwork)
            } footer: {
                Text("Pinned sources and the quality filter are saved for the network you are on, so a phone hotspot can use a lighter source than your home Wi-Fi. A pin you made before, or while this is off, still applies wherever a network has none of its own. Wi-Fi names need a permission that sideloaded builds don't get, so a network is recognized by its router's hardware address instead, or by its IP address when that can't be read. If that gets it wrong, you can organize the networks yourself below.")
            }

            if perNetwork {
                connectionSection
                networksSection
                actionsSection
            }
        }
        .navigationTitle("Networks")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showChooser) {
            NetworkChooserSheet(detected: detected, current: current)
        }
        .alert("Rename network", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $draftName)
            Button("Save") {
                if let key = renaming { NetworkNames.set(draftName, forKey: key) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            Text("Leave it empty to use the automatic name.")
        }
        .confirmationDialog("Reset links and choices?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { NetworkOrganizer.resetLinks() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every linked address becomes its own network again. Saved sources and filters stay where they are.")
        }
    }

    // MARK: Sections

    private var connectionSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: iconName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(NetworkNames.name(for: current)).font(.archivo(.body, weight: .semibold))
                    Text(recognizedText).font(.archivo(.caption)).foregroundStyle(.secondary)
                }
            }
            if canChoose {
                Button(current.isAmbiguous ? "Choose which network this is" : "Treat as another network…") {
                    showChooser = true
                }
                Button("Rename this network") {
                    draftName = NetworkNames.name(forKey: current.key) ?? ""
                    renaming = current.key
                }
            }
            if current.choice != .automatic {
                Button("Go back to what was detected") { NetworkOrganizer.useDetected(current.detectedKey) }
            }
        } header: {
            Text("This connection")
        } footer: {
            if canChoose && current.isAmbiguous {
                Text("Several networks can share a router address, such as 192.168.1.1. If settings from another place show up here, choose which network this is.")
            }
        }
    }

    private var networksSection: some View {
        Section {
            ForEach(listedKeys, id: \.self) { key in
                NavigationLink {
                    NetworkDetailView(networkKey: key)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(title(for: key)).font(.archivo(.body, weight: .semibold))
                            if key == current.key {
                                Text("now").font(.archivo(.caption, weight: .bold)).foregroundStyle(.tint)
                            }
                        }
                        Text(summary(for: key)).font(.archivo(.caption)).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button("Forget", role: .destructive) { NetworkOrganizer.forgetSettings(key, pins: pins) }
                    Button("Rename") {
                        draftName = NetworkNames.name(forKey: key) ?? ""
                        renaming = key
                    }
                    .tint(.orange)
                }
            }
            if listedKeys.isEmpty {
                Text("No networks yet. They show up here once you are connected.")
                    .font(.archivo(.footnote)).foregroundStyle(.secondary)
            }
        } header: {
            Text("Networks")
        } footer: {
            Text("Tap a network to rename it, link other addresses to it or merge it with another. Swipe to rename it or forget what is saved for it.")
        }
    }

    private var actionsSection: some View {
        Section {
            Button("Reset links and choices", role: .destructive) { confirmReset = true }
                .disabled(!hasLinksOrChoice)
            Button("Forget everything saved per network", role: .destructive) {
                pins.clearAllNetworkPins()
                for key in QualityPrefs.networkKeys(in: qualityRaw) {
                    qualityRaw = QualityPrefs.clearing(qualityRaw, networkKey: key)
                }
            }
            .disabled(pins.networksWithPins.isEmpty && QualityPrefs.networkKeys(in: qualityRaw).isEmpty)
        }
    }
}

/// What is saved for a network, in a few words.
enum NetworkSavedSummary {
    @MainActor
    static func text(for key: String, pins: PinnedSources, qualityRaw: String) -> String {
        var parts: [String] = []
        let pinned: Int = pins.networksWithPins.first { $0.key == key }?.count ?? 0
        if pinned > 0 { parts.append("\(pinned) pinned source\(pinned == 1 ? "" : "s")") }
        if QualityPrefs.networkKeys(in: qualityRaw).contains(key) { parts.append("quality filter") }
        if parts.isEmpty { return "Nothing saved yet" }
        return parts.joined(separator: " · ")
    }

    @MainActor
    static func hasSaved(_ key: String, pins: PinnedSources, qualityRaw: String) -> Bool {
        let pinned: Int = pins.networksWithPins.first { $0.key == key }?.count ?? 0
        return pinned > 0 || QualityPrefs.networkKeys(in: qualityRaw).contains(key)
    }
}

// MARK: - Which network is this?

/// Lets the user say which network the current connection is: one of the networks seen or saved before, or a new
/// one. When the app can only see the router's IP address, the answer lasts for this connection (or, with the
/// switch on, for every network that looks like it). Otherwise it links this network to the one picked.
private struct NetworkChooserSheet: View {
    let detected: NetworkIdentity
    let current: NetworkIdentity

    @Environment(\.dismiss) private var dismiss
    @Environment(PinnedSources.self) private var pins
    @State private var remember = false
    @State private var creating = false
    @State private var newName = ""

    private var ambiguous: Bool { detected.isAmbiguous }

    /// Main keys the user can pick, without the detected network itself (that is the "automatic" row).
    private var candidates: [String] {
        var keys: Set<String> = Set(NetworkLinks.seen().keys)
        keys.formUnion(NetworkLinks.savedDataKeys())
        keys.formUnion(NetworkLinks.links().values)
        keys.remove("cellular")
        keys.remove(detected.key)
        let linkedAway: Set<String> = Set(NetworkLinks.links().keys)
        let main: [String] = keys.subtracting(linkedAway).sorted()
        return main.sorted { a, b in
            let first: String = NetworkLinks.title(for: a)
            let second: String = NetworkLinks.title(for: b)
            return first.localizedCaseInsensitiveCompare(second) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        NetworkOrganizer.useDetected(detected.key)
                        dismiss()
                    } label: {
                        row(title: "Automatic", subtitle: detected.name, selected: current.choice == .automatic)
                    }
                    ForEach(candidates, id: \.self) { key in
                        Button { pick(key) } label: {
                            row(title: NetworkLinks.title(for: key),
                                subtitle: NetworkSavedSummary.text(for: key, pins: pins,
                                                                   qualityRaw: UserDefaults.standard.string(forKey: QualityPrefs.storageKey) ?? ""),
                                selected: key == current.key && current.choice != .automatic)
                        }
                    }
                    Button { creating = true } label: {
                        Label("New network…", systemImage: "plus.circle")
                    }
                } header: {
                    Text("Which network is this?")
                } footer: {
                    Text(ambiguous
                         ? "Your router doesn't identify this network, so pick the one you are on. It applies until you leave this connection."
                         : "This network is recognized already. Picking another one shares that network's saved sources and filters from now on.")
                }

                if ambiguous {
                    Section {
                        Toggle("Always use this for networks that look like this", isOn: $remember)
                    } footer: {
                        Text("Turn this on if only one network ever has this router address. Settings saved under the address move to the network you pick.")
                    }
                }
            }
            .navigationTitle("Choose network")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert("New network", isPresented: $creating) {
                TextField("Name", text: $newName)
                Button("Create") {
                    let kind: NetworkIdentity.Kind = detected.kind == .wired ? .wired : .wifi
                    let key: String = NetworkLinks.createNetwork(named: newName, kind: kind)
                    newName = ""
                    pick(key)
                }
                Button("Cancel", role: .cancel) { newName = "" }
            } message: {
                Text("Give it a name you will recognize, like Home or Work.")
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(title: String, subtitle: String, selected: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.archivo(.body, weight: .semibold)).foregroundStyle(.primary)
                Text(subtitle).font(.archivo(.caption)).foregroundStyle(.secondary)
            }
            Spacer()
            if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
        }
        .contentShape(Rectangle())
    }

    private func pick(_ key: String) {
        if ambiguous && !remember {
            NetworkOrganizer.choose(key, on: detected.key)
        } else {
            NetworkOrganizer.merge(detected.key, into: key, pins: pins)
        }
        dismiss()
    }
}

// MARK: - One network

/// One network: its name, what is saved for it, the addresses that count as it, and ways to merge or forget it.
struct NetworkDetailView: View {
    let networkKey: String

    @Environment(PinnedSources.self) private var pins
    @Environment(\.dismiss) private var dismiss
    @AppStorage(QualityPrefs.storageKey) private var qualityRaw = ""
    @AppStorage(NetworkNames.storageKey) private var namesRaw = ""
    @AppStorage(NetworkLinks.linksKey) private var linksRaw = ""
    @AppStorage(NetworkLinks.seenKey) private var seenRaw = ""
    @State private var name: String
    @State private var mergeTarget: String?
    @State private var confirmForget = false

    init(networkKey: String) {
        self.networkKey = networkKey
        _name = State(initialValue: NetworkNames.name(forKey: networkKey) ?? "")
    }

    private var detected: NetworkIdentity { Connectivity.shared.detected }

    private var members: [String] {
        _ = linksRaw
        return [networkKey] + NetworkLinks.aliases(of: networkKey)
    }

    /// Other networks this one can be merged into.
    private var otherKeys: [String] {
        _ = linksRaw; _ = seenRaw; _ = qualityRaw
        var keys: Set<String> = Set(NetworkLinks.seen().keys)
        keys.formUnion(NetworkLinks.savedDataKeys())
        keys.formUnion(NetworkLinks.links().values)
        keys.remove("cellular")
        keys.remove(networkKey)
        let linkedAway: Set<String> = Set(NetworkLinks.links().keys)
        let main: [String] = keys.subtracting(linkedAway).sorted()
        return main.sorted { a, b in
            let first: String = NetworkLinks.title(for: a)
            let second: String = NetworkLinks.title(for: b)
            return first.localizedCaseInsensitiveCompare(second) == .orderedAscending
        }
    }

    /// The network you are on can be added to this one when it is not part of it yet.
    private var canAddCurrent: Bool {
        switch detected.kind {
        case .wifi, .wired, .hotspot: break
        case .cellular, .other: return false
        }
        return NetworkLinks.resolvedKey(detected.key) != networkKey
    }

    private var hasSaved: Bool {
        NetworkSavedSummary.hasSaved(networkKey, pins: pins, qualityRaw: qualityRaw)
    }

    var body: some View {
        Form {
            Section {
                TextField(NetworkLinks.autoName(for: networkKey), text: $name)
                    .onChange(of: name) { _, new in NetworkNames.set(new, forKey: networkKey) }
            } header: {
                Text("Name")
            } footer: {
                Text("Leave it empty to use the automatic name.")
            }

            Section {
                Text(NetworkSavedSummary.text(for: networkKey, pins: pins, qualityRaw: qualityRaw))
                    .font(.archivo(.footnote)).foregroundStyle(.secondary)
                Button("Forget saved sources and filter", role: .destructive) {
                    NetworkOrganizer.forgetSettings(networkKey, pins: pins)
                }
                .disabled(!hasSaved)
            } header: {
                Text("Saved here")
            }

            Section {
                ForEach(members, id: \.self) { member in
                    HStack {
                        Text(NetworkLinks.autoName(for: member)).font(.archivo(.body))
                        Spacer()
                        if member == networkKey {
                            Text("main").font(.archivo(.caption)).foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        if member != networkKey {
                            Button("Unlink") { NetworkOrganizer.unlink(member) }.tint(.orange)
                        }
                    }
                }
                if canAddCurrent {
                    Button("Add the network you are on (\(detected.name))") {
                        NetworkOrganizer.merge(detected.key, into: networkKey, pins: pins)
                    }
                }
            } header: {
                Text("Counts as this network")
            } footer: {
                Text("Every address listed here shares the same saved sources and quality filter. Swipe an address to unlink it so it gets settings of its own.")
            }

            if !otherKeys.isEmpty {
                Section {
                    Menu("Merge into another network") {
                        ForEach(otherKeys, id: \.self) { key in
                            Button(NetworkLinks.title(for: key)) { mergeTarget = key }
                        }
                    }
                } footer: {
                    Text("Use this when two entries are really the same place. Their addresses and saved settings are combined.")
                }
            }

            Section {
                Button("Forget this network", role: .destructive) { confirmForget = true }
            }
        }
        .navigationTitle(NetworkNames.name(forKey: networkKey) ?? NetworkLinks.autoName(for: networkKey))
        .navigationBarTitleDisplayMode(.inline)
        .alert("Merge networks?", isPresented: Binding(get: { mergeTarget != nil }, set: { if !$0 { mergeTarget = nil } })) {
            Button("Merge") {
                if let target = mergeTarget {
                    NetworkOrganizer.merge(networkKey, into: target, pins: pins)
                    mergeTarget = nil
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) { mergeTarget = nil }
        } message: {
            let other: String = mergeTarget.map { NetworkLinks.title(for: $0) } ?? ""
            Text("\(NetworkLinks.title(for: networkKey)) becomes part of \(other). If both have a pinned source for a show or a quality filter, \(other)'s is kept.")
        }
        .alert("Forget this network?", isPresented: $confirmForget) {
            Button("Forget", role: .destructive) {
                NetworkOrganizer.forget(networkKey, pins: pins)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its name, its saved sources and filter, and its links are removed. It is recognized again the next time you connect.")
        }
    }
}
