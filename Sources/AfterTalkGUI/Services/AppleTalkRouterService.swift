// AppleTalkRouterService.swift
// AfterTalkGUI
//
// In-app Phase 2 AppleTalk Internet Router service wrapping `AppleTalkRouter`.
// Persists configured router ports across launches and polls live routing table,
// zone list, and packet counters for the Platinum Router UI.

import Foundation
import SwiftImGui
import AfterTalkClient
import AppleTalkCore
import AppleTalkRouter

/// Editable port configuration row persisted in UserDefaults.
struct RouterPortDraft: Identifiable, Codable, Equatable {
    let id: UUID
    var kind: RouterPortKind
    var interface: String
    var seedMode: RouterSeedMode
    var rangeStart: String
    var rangeEnd: String
    var zones: String
    var localPort: String

    init(
        id: UUID = UUID(),
        kind: RouterPortKind = .etherTalk,
        interface: String = "",
        seedMode: RouterSeedMode = .softSeed,
        rangeStart: String = "100",
        rangeEnd: String = "105",
        zones: String = AppleTalkRouterConfig.Defaults.defaultZoneName,
        localPort: String = "\(AppleTalkRouterConfig.Defaults.aurpLocalPort)"
    ) {
        self.id = id
        self.kind = kind
        self.interface = interface
        self.seedMode = seedMode
        self.rangeStart = rangeStart
        self.rangeEnd = rangeEnd
        self.zones = zones
        self.localPort = localPort
    }

    var displayPortName: String {
        switch kind {
        case .etherTalk:
            return interface.isEmpty ? "Unassigned" : interface
        case .udpEthernet:
            if interface.isEmpty { return "Unassigned" }
            if let spec = UDPEthernetSpec.resolve(interface) {
                return spec.canonicalString
            }
            return interface
        case .ltoUDP:
            return interface.isEmpty ? "239.192.76.84:1954" : interface
        case .tashTalk:
            return interface.isEmpty ? "No USB Device" : TashTalkConstants.shortDeviceName(for: interface)
        case .aurp:
            return interface.isEmpty ? "Peer" : interface
        case .p2p:
            return interface.isEmpty ? "P2P Peer" : interface
        case .arap:
            return interface.isEmpty ? "ARAP Dial-In" : interface
        }
    }

    var displayRange: String {
        if kind == .aurp || kind == .p2p { return "—" }
        if seedMode == .nonSeed { return "Auto" }
        let s = rangeStart.trimmingCharacters(in: .whitespaces)
        let e = rangeEnd.trimmingCharacters(in: .whitespaces)
        if kind == .ltoUDP || kind == .tashTalk || e.isEmpty || s == e {
            return s.isEmpty ? "—" : s
        }
        return "\(s)–\(e)"
    }

    func toRouterPortConfig(index: Int) throws -> RouterPortConfig {
        let trimmedIface = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .etherTalk:
            guard !trimmedIface.isEmpty else {
                throw RouterConfigError.invalidPortSpec("Port \(index + 1) requires a network interface.")
            }
            if seedMode == .nonSeed {
                return RouterPortConfig(
                    id: trimmedIface,
                    kind: .etherTalk,
                    interface: trimmedIface,
                    seedMode: .nonSeed
                )
            }
            let rangeStr = rangeEnd.trimmingCharacters(in: .whitespaces).isEmpty
                ? rangeStart
                : "\(rangeStart)-\(rangeEnd)"
            let range = try RouterPortConfig.parseNetworkRange(rangeStr)
            let zoneList = parsedZones
            let cfg = RouterPortConfig(
                id: trimmedIface,
                kind: .etherTalk,
                interface: trimmedIface,
                seedMode: seedMode,
                networkRange: range,
                zones: zoneList,
                defaultZone: zoneList.first
            )
            try cfg.validate()
            return cfg

        case .udpEthernet:
            guard let spec = UDPEthernetSpec.resolve(trimmedIface) else {
                throw RouterConfigError.invalidPortSpec(
                    "UDP Ethernet port \(index + 1) requires a valid endpoint (e.g. udp://127.0.0.1:15000)."
                )
            }
            let normalizedEndpoint = UDPEthernetSpec.isUDPEthernetInterface(trimmedIface)
                ? trimmedIface
                : spec.canonicalString
            if seedMode == .nonSeed {
                return RouterPortConfig(
                    id: normalizedEndpoint,
                    kind: .udpEthernet,
                    interface: normalizedEndpoint,
                    seedMode: .nonSeed
                )
            }
            let rangeStr = rangeEnd.trimmingCharacters(in: .whitespaces).isEmpty
                ? rangeStart
                : "\(rangeStart)-\(rangeEnd)"
            let range = try RouterPortConfig.parseNetworkRange(rangeStr)
            let zoneList = parsedZones
            let cfg = RouterPortConfig(
                id: normalizedEndpoint,
                kind: .udpEthernet,
                interface: normalizedEndpoint,
                seedMode: seedMode,
                networkRange: range,
                zones: zoneList,
                defaultZone: zoneList.first
            )
            try cfg.validate()
            return cfg

        case .ltoUDP:
            let endpoint = trimmedIface.isEmpty
                ? "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)"
                : trimmedIface
            if seedMode == .nonSeed {
                return RouterPortConfig(
                    id: "ltoudp",
                    kind: .ltoUDP,
                    interface: endpoint,
                    seedMode: .nonSeed
                )
            }
            let range = try RouterPortConfig.parseNetworkRange(rangeStart)
            let singleRange = AppleTalkNetworkRange(start: range.start, end: range.start)
            let zoneList = parsedZones
            let cfg = RouterPortConfig(
                id: "ltoudp",
                kind: .ltoUDP,
                interface: endpoint,
                seedMode: seedMode,
                networkRange: singleRange,
                zones: zoneList,
                defaultZone: zoneList.first
            )
            try cfg.validate()
            return cfg

        case .tashTalk:
            let devPath = TashTalkConstants.parseSpec(trimmedIface) ?? trimmedIface
            guard !devPath.isEmpty else {
                throw RouterConfigError.invalidPortSpec("TashTalk port \(index + 1) requires a USB serial device path.")
            }
            let portID = "tashtalk:\(TashTalkConstants.shortDeviceName(for: devPath))"
            if seedMode == .nonSeed {
                return RouterPortConfig(
                    id: portID,
                    kind: .tashTalk,
                    interface: devPath,
                    seedMode: .nonSeed
                )
            }
            let range = try RouterPortConfig.parseNetworkRange(rangeStart)
            let singleRange = AppleTalkNetworkRange(start: range.start, end: range.start)
            let zoneList = parsedZones
            let cfg = RouterPortConfig(
                id: portID,
                kind: .tashTalk,
                interface: devPath,
                seedMode: seedMode,
                networkRange: singleRange,
                zones: zoneList,
                defaultZone: zoneList.first
            )
            try cfg.validate()
            return cfg

        case .aurp:
            guard !trimmedIface.isEmpty else {
                throw RouterConfigError.invalidPortSpec("AURP port requires a peer host or IP address.")
            }
            let localPortNum = UInt16(localPort.trimmingCharacters(in: .whitespaces)) ?? AppleTalkRouterConfig.Defaults.aurpLocalPort
            return try RouterPortConfig.parseAURPPeerSpec(trimmedIface, localPort: localPortNum)

        case .p2p:
            return RouterPortConfig(
                id: "p2p-\(index)",
                kind: .p2p,
                interface: trimmedIface.isEmpty ? "p2p" : trimmedIface,
                seedMode: .nonSeed
            )

        case .arap:
            let range = try RouterPortConfig.parseNetworkRange(rangeStart.isEmpty ? "500" : rangeStart)
            let zoneList = parsedZones.isEmpty ? ["Dial-In"] : parsedZones
            return RouterPortConfig(
                id: "arap-\(index)",
                kind: .arap,
                interface: trimmedIface.isEmpty ? "arap" : trimmedIface,
                seedMode: .seed,
                networkRange: AppleTalkNetworkRange(start: range.start, end: range.start),
                zones: zoneList,
                defaultZone: zoneList.first
            )
        }
    }

    private var parsedZones: [String] {
        zones
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

extension MountPlatformLabels {
    /// Port kinds the port editor offers and the router can open on this platform.
    ///
    /// AURP tunnels have their own tab. Browsers have no UDP multicast or raw UDP sockets, and
    /// the browser's TashTalk adapter already joins the virtual Ethernet (`wasm0`), so an
    /// EtherTalk port reaches the Macs behind it.
    var routerPortKinds: [RouterPortKind] {
        platform == .web ? [.etherTalk] : [.etherTalk, .udpEthernet, .ltoUDP, .tashTalk]
    }

    /// Why a port of `kind` cannot be opened on this platform, or `nil` when it can.
    func routerPortProblem(_ kind: RouterPortKind) -> String? {
        switch kind {
        case .aurp, .p2p, .arap:
            return nil
        case .etherTalk, .udpEthernet, .ltoUDP, .tashTalk:
            guard !routerPortKinds.contains(kind) else { return nil }
            return "\(kind.displayName) ports do not work in the browser. Remove the port to start the router."
        }
    }
}

/// Timestamped AppleTalk Router lifecycle, port, route, and zone event shown in Router Activity.
struct RouterActivityLogEntry: Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let category: String
    let source: String
    let message: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        category: String,
        source: String,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.source = source
        self.message = message
    }
}

@MainActor
final class AppleTalkRouterService {
    private static let defaultsKey = "AfterTalkGUI.RouterPorts.v1"
    private static let autoStartDefaultsKey = "AfterTalkGUI.RouterAutoStart.v1"
    private static let phase1TransitionDefaultsKey = "AfterTalkGUI.RouterPhase1Transition.v1"

    @State var ports: [RouterPortDraft] = []
    @State var selectedPortIndex: Int32 = -1
    var customSerialPathPortIDs: Set<UUID> = []
    @State var selectedSettingsTab: Int32 = 0 // 0 = Ports, 1 = AURP Tunnels
    @State var selectedAURPIndex: Int32 = -1
    @State var aurpPeerDraft: String = ""
    @State var aurpLocalPortDraft: String = "\(AppleTalkRouterConfig.Defaults.aurpLocalPort)"

    // Add / Edit Port & AURP Tunnel Modal State
    @State var showPortModal: Bool = false
    var editingPortIndex: Int? = nil
    /// Decides which port kinds can be opened. Tests set another platform.
    var platformLabels = MountPlatformLabels(platform: .current)
    @State var portModalDraft: RouterPortDraft = RouterPortDraft()
    @State var portModalUseCustomSerialPath: Bool = false
    @State var portModalError: String = ""

    @State var showAURPModal: Bool = false
    var editingAURPPortIndex: Int? = nil
    @State var aurpModalPeer: String = ""
    @State var aurpModalLocalPort: String = "\(AppleTalkRouterConfig.Defaults.aurpLocalPort)"
    @State var aurpModalError: String = ""
    @State var selectedTabIndex: Int32 = 0 // 0 = Ports, 1 = Routing Table, 2 = Zones, 3 = Log
    @State var phase1TransitionRouting: Bool = false
    @State var autoStart: Bool = false
    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var errorMessage: String = ""
    @State var snapshot: RouterSnapshot = .stopped
    @State var activityLog: [RouterActivityLogEntry] = []

    private static let maxLogEntries = 250
    private var previousRouteStates: [String: RouteState] = [:]
    private var previousZoneNames: Set<String> = []
    private var previousActivePorts: Set<String> = []

    private var router: AppleTalkRouter?
    private var pollTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    /// Invoked before a user-configured router opens local ports so P2P's auto-managed
    /// `.softSeed` bridge yields any shared interfaces (e.g. TashTalk USB serial) cleanly.
    var onRouterWillStart: (() async -> Void)?
    var onRouterStateChanged: ((AppleTalkRouter?) -> Void)?

    /// Currently running `AppleTalkRouter` instance (for hot-plugging ARAP dial-in ports).
    var activeRouter: AppleTalkRouter? {
        isRunning ? router : nil
    }

    init() {
        loadPersistedPorts()
    }

    func ensureDefaultPorts(defaultInterface: String) {
        guard ports.isEmpty else { return }
        let iface = defaultInterface.isEmpty ? "en0" : defaultInterface
        ports = [
            RouterPortDraft(
                kind: .etherTalk,
                interface: iface,
                seedMode: .softSeed,
                rangeStart: "100",
                rangeEnd: "105",
                zones: AppleTalkRouterConfig.Defaults.defaultZoneName
            ),
        ]
        if platformLabels.supportsLToUDP {
            ports.append(RouterPortDraft(
                kind: .ltoUDP,
                interface: "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)",
                seedMode: .softSeed,
                rangeStart: "200",
                rangeEnd: "200",
                zones: AppleTalkRouterConfig.Defaults.defaultZoneName
            ))
        }
        selectedPortIndex = 0
        persistPorts()
    }

    func persistPorts() {
        if let data = try? JSONEncoder().encode(ports) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        UserDefaults.standard.set(phase1TransitionRouting, forKey: Self.phase1TransitionDefaultsKey)
    }

    func setPhase1TransitionRouting(_ enabled: Bool) {
        guard phase1TransitionRouting != enabled else { return }
        phase1TransitionRouting = enabled
        UserDefaults.standard.set(enabled, forKey: Self.phase1TransitionDefaultsKey)
    }

    private func loadPersistedPorts() {
        autoStart = UserDefaults.standard.bool(forKey: Self.autoStartDefaultsKey)
        phase1TransitionRouting = UserDefaults.standard.bool(forKey: Self.phase1TransitionDefaultsKey)
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode([RouterPortDraft].self, from: data),
              !saved.isEmpty else {
            return
        }
        ports = saved
        selectedPortIndex = 0
    }

    /// Indices into `ports` for non-AURP local/dynamic ports (shown in Settings -> Router -> Ports).
    var localPortIndices: [Int] {
        ports.indices.filter { ports[$0].kind != .aurp }
    }

    /// Indices into `ports` for AURP tunnel ports (shown in Settings -> Router -> AURP Tunnels).
    var aurpPortIndices: [Int] {
        ports.indices.filter { ports[$0].kind == .aurp }
    }

    /// Configured AURP peer specs (`host` or `host:port`) for direct discovery when Router is off.
    var aurpPeerSpecs: [String] {
        ports.compactMap { port in
            guard port.kind == .aurp else { return nil }
            let trimmed = port.interface.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    func addAURPTunnel(peer raw: String, localPort rawLocalPort: String = "\(AURPConstants.defaultPort)") {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = AURPConstants.parseSpec(trimmed) else {
            errorMessage = "Enter a valid AURP peer host or IP (optional :port)."
            return
        }
        let normalized = parsed.peerPort == AURPConstants.defaultPort
            ? parsed.peerHost
            : "\(parsed.peerHost):\(parsed.peerPort)"
        guard !ports.contains(where: { $0.kind == .aurp && $0.interface.caseInsensitiveCompare(normalized) == .orderedSame }) else {
            aurpPeerDraft = ""
            return
        }
        let cleanLocalPort = String(rawLocalPort.filter(\.isNumber).prefix(5))
        let resolvedLocalPort = cleanLocalPort.isEmpty ? "\(AURPConstants.defaultPort)" : cleanLocalPort
        ports.append(RouterPortDraft(
            kind: .aurp,
            interface: normalized,
            seedMode: .nonSeed,
            rangeStart: "",
            rangeEnd: "",
            zones: "",
            localPort: resolvedLocalPort
        ))
        selectedAURPIndex = Int32(max(0, aurpPortIndices.count - 1))
        aurpPeerDraft = ""
        errorMessage = ""
        persistPorts()
    }

    func removeSelectedAURPTunnel() {
        let indices = aurpPortIndices
        let sel = Int(selectedAURPIndex)
        guard sel >= 0, sel < indices.count else { return }
        let removeIdx = indices[sel]
        ports.remove(at: removeIdx)
        if Int(selectedPortIndex) == removeIdx {
            selectedPortIndex = localPortIndices.first.map(Int32.init) ?? -1
        } else if Int(selectedPortIndex) > removeIdx {
            selectedPortIndex -= 1
        }
        let newCount = aurpPortIndices.count
        if newCount == 0 {
            selectedAURPIndex = -1
        } else if sel >= newCount {
            selectedAURPIndex = Int32(newCount - 1)
        }
        errorMessage = ""
        persistPorts()
    }

    func addPort(defaultInterface: String) {
        let nextBase = nextAvailableNetworkBase()
        let inheritedZone = ports
            .compactMap { draft -> String? in
                let first = draft.zones
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                return first
            }
            .first ?? RouterPortConfig.defaultZoneName
        let draft = RouterPortDraft(
            kind: .etherTalk,
            interface: defaultInterface,
            seedMode: .softSeed,
            rangeStart: "\(nextBase)",
            rangeEnd: "\(nextBase + 5)",
            zones: inheritedZone
        )
        ports.append(draft)
        selectedPortIndex = Int32(ports.count - 1)
        errorMessage = ""
        persistPorts()
    }

    func removeSelectedPort() {
        let idx = Int(selectedPortIndex)
        guard idx >= 0, idx < ports.count else { return }
        let removed = ports.remove(at: idx)
        customSerialPathPortIDs.remove(removed.id)
        let remainingLocal = localPortIndices
        if remainingLocal.isEmpty {
            selectedPortIndex = -1
        } else if let next = remainingLocal.first(where: { $0 >= idx }) ?? remainingLocal.last {
            selectedPortIndex = Int32(next)
        }
        errorMessage = ""
        persistPorts()
    }

    func updatePort(at index: Int, _ mutate: (inout RouterPortDraft) -> Void) {
        guard index >= 0, index < ports.count else { return }
        mutate(&ports[index])
        errorMessage = ""
        persistPorts()
    }

    // MARK: - Add / Edit Port & AURP Tunnel Modals

    func openAddPortModal(defaultInterface: String) {
        let nextBase = nextAvailableNetworkBase()
        let inheritedZone = ports
            .compactMap { draft -> String? in
                draft.zones
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
            }
            .first ?? RouterPortConfig.defaultZoneName
        editingPortIndex = nil
        portModalDraft = RouterPortDraft(
            kind: .etherTalk,
            interface: defaultInterface,
            seedMode: .softSeed,
            rangeStart: "\(nextBase)",
            rangeEnd: "\(nextBase + 5)",
            zones: inheritedZone
        )
        portModalUseCustomSerialPath = false
        portModalError = ""
        showPortModal = true
    }

    func openEditPortModal(at index: Int) {
        guard index >= 0, index < ports.count else { return }
        selectedPortIndex = Int32(index)
        editingPortIndex = index
        portModalDraft = ports[index]
        portModalUseCustomSerialPath = customSerialPathPortIDs.contains(ports[index].id)
        portModalError = ""
        showPortModal = true
    }

    @discardableResult
    func savePortModal() -> Bool {
        if let problem = platformLabels.routerPortProblem(portModalDraft.kind) {
            portModalError = problem
            return false
        }
        let checkIdx = editingPortIndex ?? ports.count
        do {
            _ = try portModalDraft.toRouterPortConfig(index: checkIdx)
        } catch {
            portModalError = error.localizedDescription
            return false
        }
        if let idx = editingPortIndex, idx >= 0, idx < ports.count {
            ports[idx] = portModalDraft
            selectedPortIndex = Int32(idx)
        } else {
            ports.append(portModalDraft)
            selectedPortIndex = Int32(ports.count - 1)
        }
        if portModalUseCustomSerialPath {
            customSerialPathPortIDs.insert(portModalDraft.id)
        } else {
            customSerialPathPortIDs.remove(portModalDraft.id)
        }
        portModalError = ""
        errorMessage = ""
        persistPorts()
        showPortModal = false
        return true
    }

    func openAddAURPModal() {
        editingAURPPortIndex = nil
        aurpModalPeer = ""
        aurpModalLocalPort = "\(AppleTalkRouterConfig.Defaults.aurpLocalPort)"
        aurpModalError = ""
        showAURPModal = true
    }

    func openEditAURPModal(rowIndex: Int) {
        let indices = aurpPortIndices
        guard rowIndex >= 0, rowIndex < indices.count else { return }
        let portIdx = indices[rowIndex]
        selectedAURPIndex = Int32(rowIndex)
        editingAURPPortIndex = portIdx
        aurpModalPeer = ports[portIdx].interface
        aurpModalLocalPort = ports[portIdx].localPort.isEmpty
            ? "\(AppleTalkRouterConfig.Defaults.aurpLocalPort)"
            : ports[portIdx].localPort
        aurpModalError = ""
        showAURPModal = true
    }

    @discardableResult
    func saveAURPModal() -> Bool {
        let trimmed = aurpModalPeer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = AURPConstants.parseSpec(trimmed) else {
            aurpModalError = "Enter a valid AURP peer host or IP (optional :port)."
            return false
        }
        let normalized = parsed.peerPort == AURPConstants.defaultPort
            ? parsed.peerHost
            : "\(parsed.peerHost):\(parsed.peerPort)"
        let cleanLocalPort = String(aurpModalLocalPort.filter(\.isNumber).prefix(5))
        let resolvedLocalPort = cleanLocalPort.isEmpty ? "\(AURPConstants.defaultPort)" : cleanLocalPort

        if let editIdx = editingAURPPortIndex, editIdx >= 0, editIdx < ports.count {
            ports[editIdx].interface = normalized
            ports[editIdx].localPort = resolvedLocalPort
        } else {
            if !ports.contains(where: { $0.kind == .aurp && $0.interface.caseInsensitiveCompare(normalized) == .orderedSame }) {
                ports.append(RouterPortDraft(
                    kind: .aurp,
                    interface: normalized,
                    seedMode: .nonSeed,
                    rangeStart: "",
                    rangeEnd: "",
                    zones: "",
                    localPort: resolvedLocalPort
                ))
                selectedAURPIndex = Int32(max(0, aurpPortIndices.count - 1))
            }
        }
        aurpModalError = ""
        errorMessage = ""
        persistPorts()
        showAURPModal = false
        return true
    }

    private var runToken: UInt64 = 0
    private var pendingStopTask: Task<Void, Never>?

    func start() {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard !ports.isEmpty else {
            errorMessage = "Add at least one port before starting the router."
            return
        }

        // Settings saved by an older version can hold ports this platform cannot open.
        if let problem = ports.lazy.compactMap({ self.platformLabels.routerPortProblem($0.kind) }).first {
            errorMessage = problem
            appendLog(category: "Error", source: "Config", message: problem)
            return
        }

        let builtConfigs: [RouterPortConfig]
        do {
            builtConfigs = try ports.enumerated().map { idx, draft in
                try draft.toRouterPortConfig(index: idx)
            }
            let routerConfig = try AppleTalkRouterConfig.build(
                additionalPorts: builtConfigs,
                phase1TransitionRouting: phase1TransitionRouting
            )

            let customPorts = PlatformBridge.makeCustomRouterPorts(for: routerConfig.ports)
            let instance = AppleTalkRouter(config: routerConfig, ports: customPorts)
            runToken &+= 1
            let myToken = runToken
            let priorStop = pendingStopTask
            self.router = instance
            self.autoStart = true
            UserDefaults.standard.set(true, forKey: Self.autoStartDefaultsKey)
            self.isStarting = true
            self.previousRouteStates.removeAll()
            self.previousZoneNames.removeAll()
            self.previousActivePorts.removeAll()
            self.appendLog(
                category: "Router",
                source: "Core",
                message: "Starting AppleTalk Router with \(PlatinumForm.plural(builtConfigs.count, "port"))..."
            )

            startTask = Task { @MainActor [weak self] in
                if let priorStop {
                    await priorStop.value
                }
                guard let self, self.runToken == myToken, !Task.isCancelled else { return }
                do {
                    if let willStart = self.onRouterWillStart {
                        await willStart()
                    }
                    guard self.runToken == myToken, !Task.isCancelled else { return }
                    try await instance.start()
                    guard self.runToken == myToken, !Task.isCancelled else {
                        await instance.stop()
                        return
                    }
                    self.isStarting = false
                    self.isRunning = true
                    let initialSnap = await instance.snapshot()
                    guard self.runToken == myToken, !Task.isCancelled else {
                        await instance.stop()
                        return
                    }
                    self.applyPolledSnapshot(initialSnap, initial: true)
                    self.appendLog(
                        category: "Router",
                        source: "Core",
                        message: "Router started, \(PlatinumForm.plural(initialSnap.ports.count, "port")), \(PlatinumForm.plural(initialSnap.routes.count, "route")), \(PlatinumForm.plural(initialSnap.zones.count, "zone"))."
                    )
                    self.onRouterStateChanged?(instance)
                    self.startPolling(instance, token: myToken)
                } catch {
                    guard self.runToken == myToken else { return }
                    self.isStarting = false
                    self.isRunning = false
                    self.router = nil
                    self.snapshot = .stopped
                    let friendly = PlatinumForm.friendlyError(error.localizedDescription)
                    self.errorMessage = friendly
                    self.appendLog(category: "Error", source: "Core", message: friendly)
                    self.onRouterStateChanged?(nil)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            appendLog(category: "Error", source: "Config", message: error.localizedDescription)
        }
    }

    func stop(persistStop: Bool = true) {
        runToken &+= 1
        let wasActive = isRunning || isStarting
        if persistStop {
            autoStart = false
            UserDefaults.standard.set(false, forKey: Self.autoStartDefaultsKey)
        }
        startTask?.cancel()
        startTask = nil
        pollTask?.cancel()
        pollTask = nil
        previousRouteStates.removeAll()
        previousZoneNames.removeAll()
        previousActivePorts.removeAll()

        let active = router
        router = nil
        onRouterStateChanged?(nil)
        isStarting = false
        isRunning = false
        snapshot = .stopped
        if wasActive {
            appendLog(category: "Router", source: "Core", message: "AppleTalk Router stopped.")
        }

        if let active {
            pendingStopTask = Task {
                await active.stop()
            }
        }
    }

    func broadcastRTMPNow() async {
        guard let activeRouter else { return }
        await activeRouter.broadcastRTMPNow()
    }

    func clearActivityLog() {
        activityLog.removeAll()
    }

    private func appendLog(category: String, source: String, message: String, timestamp: Date = Date()) {
        activityLog.insert(
            RouterActivityLogEntry(timestamp: timestamp, category: category, source: source, message: message),
            at: 0
        )
        if activityLog.count > Self.maxLogEntries {
            activityLog.removeLast(activityLog.count - Self.maxLogEntries)
        }
    }

    private func applyPolledSnapshot(_ next: RouterSnapshot, initial: Bool = false) {
        // Track port activation changes
        let nextActivePorts = Set(next.ports.filter(\.isActive).map(\.id))
        for port in next.ports {
            let wasUp = previousActivePorts.contains(port.id)
            if port.isActive && !wasUp {
                let addrPart = port.address.map { " at \($0.network).\($0.node)" } ?? ""
                let rangePart = port.networkRange.map { r in
                    r.start == r.end ? " (Net \(r.start))" : " (Net \(r.start)–\(r.end))"
                } ?? ""
                appendLog(category: "Port", source: port.id, message: "\(port.kind.displayName) port active\(addrPart)\(rangePart).")
            } else if !port.isActive && wasUp {
                appendLog(category: "Port", source: port.id, message: "Port went offline.")
            }
        }
        for removedPortID in previousActivePorts.subtracting(nextActivePorts) {
            if !next.ports.contains(where: { $0.id == removedPortID }) {
                appendLog(category: "Port", source: removedPortID, message: "Port detached.")
            }
        }
        previousActivePorts = nextActivePorts

        // Track route additions, state changes (good -> suspect/bad), and expirations
        var nextRouteStates: [String: RouteState] = [:]
        for route in next.routes {
            let rangeStr = route.networkRange.start == route.networkRange.end
                ? "\(route.networkRange.start)"
                : "\(route.networkRange.start)–\(route.networkRange.end)"
            let key = "\(rangeStr)@\(route.portID)"
            nextRouteStates[key] = route.state
            if let prevState = previousRouteStates[key] {
                if prevState != route.state {
                    appendLog(category: "Route", source: route.portID, message: "Net \(rangeStr) changed state \(prevState.rawValue) to \(route.state.rawValue).")
                }
            } else if !initial {
                let hopStr = route.hops == 0 ? "direct" : "\(PlatinumForm.plural(Int(route.hops), "hop"))"
                appendLog(category: "Route", source: route.portID, message: "Learned route to Net \(rangeStr) (\(hopStr)).")
            }
        }
        if !initial {
            for (key, _) in previousRouteStates where nextRouteStates[key] == nil {
                let parts = key.split(separator: "@", maxSplits: 1)
                let rangeStr = parts.first.map(String.init) ?? key
                let portID = parts.count > 1 ? String(parts[1]) : "Router"
                appendLog(category: "Route", source: portID, message: "Expired route to Net \(rangeStr).")
            }
        }
        previousRouteStates = nextRouteStates

        // Track learned / removed ZIP zones
        let nextZones = Set(next.zones.map(\.zoneName))
        if !initial {
            for z in nextZones.subtracting(previousZoneNames).sorted() {
                let portList = next.zones.first(where: { $0.zoneName == z })?.portIDs.joined(separator: ", ") ?? "ZIP"
                appendLog(category: "Zone", source: portList, message: "Learned zone \"\(z)\".")
            }
            for z in previousZoneNames.subtracting(nextZones).sorted() {
                appendLog(category: "Zone", source: "ZIP", message: "Zone \"\(z)\" removed from ZIT.")
            }
        }
        previousZoneNames = nextZones

        self.snapshot = next
    }

    private func startPolling(_ instance: AppleTalkRouter, token myToken: UInt64) {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.runToken == myToken, self.isRunning else { break }
                let polled = await instance.snapshot()
                guard !Task.isCancelled, self.runToken == myToken, self.isRunning else { break }
                self.applyPolledSnapshot(polled)
            }
        }
    }

    private func nextAvailableNetworkBase() -> Int {
        var highest = 0
        for p in ports {
            if let e = Int(p.rangeEnd), e > highest { highest = e }
            if let s = Int(p.rangeStart), s > highest { highest = s }
        }
        return highest == 0 ? 100 : ((highest / 100) + 1) * 100
    }

    // MARK: - Demo Seeding for Automated Screenshot QA

    func seedDemo(primaryInterface: String) {
        let iface = primaryInterface.isEmpty ? "en0" : primaryInterface
        ports = [
            RouterPortDraft(
                kind: .etherTalk,
                interface: iface,
                seedMode: .seed,
                rangeStart: "100",
                rangeEnd: "105",
                zones: "Engineering, QA"
            ),
            RouterPortDraft(
                kind: .udpEthernet,
                interface: "udp://127.0.0.1:15000",
                seedMode: .seed,
                rangeStart: "110",
                rangeEnd: "115",
                zones: "QEMU Lab"
            ),
            RouterPortDraft(
                kind: .ltoUDP,
                interface: "239.192.76.84:1954",
                seedMode: .seed,
                rangeStart: "200",
                rangeEnd: "200",
                zones: "LocalTalk"
            ),
            RouterPortDraft(
                kind: .aurp,
                interface: "air.globaltalk.example:387",
                seedMode: .nonSeed,
                rangeStart: "",
                rangeEnd: "",
                zones: "",
                localPort: "387"
            ),
        ]
        selectedPortIndex = 1
        selectedAURPIndex = 0
        phase1TransitionRouting = true
        isRunning = true
        isStarting = false
        errorMessage = ""

        snapshot = RouterSnapshot(
            isRunning: true,
            startedAt: Date().addingTimeInterval(-3840),
            phase1TransitionRouting: true,
            ports: [
                RouterPortSnapshot(
                    id: iface,
                    kind: .etherTalk,
                    interface: iface,
                    seedMode: .seed,
                    isExtended: true,
                    phase1TransitionEnabled: true,
                    isActive: true,
                    isSeeded: true,
                    address: AppleTalkAddress(network: 100, node: 1, socket: 0),
                    networkRange: AppleTalkNetworkRange(start: 100, end: 105),
                    zones: ["Engineering", "QA"],
                    defaultZone: "Engineering",
                    rxPackets: 4812,
                    txPackets: 4940,
                    forwardedPackets: 1428,
                    droppedPackets: 3,
                    localDeliveredPackets: 1940
                ),
                RouterPortSnapshot(
                    id: "udp://127.0.0.1:15000",
                    kind: .udpEthernet,
                    interface: "udp://127.0.0.1:15000",
                    seedMode: .seed,
                    isExtended: true,
                    phase1TransitionEnabled: true,
                    isActive: true,
                    isSeeded: true,
                    address: AppleTalkAddress(network: 110, node: 1, socket: 0),
                    networkRange: AppleTalkNetworkRange(start: 110, end: 115),
                    zones: ["QEMU Lab"],
                    defaultZone: "QEMU Lab",
                    rxPackets: 1284,
                    txPackets: 1310,
                    forwardedPackets: 612,
                    droppedPackets: 0,
                    localDeliveredPackets: 642
                ),
                RouterPortSnapshot(
                    id: "ltoudp",
                    kind: .ltoUDP,
                    interface: "239.192.76.84:1954",
                    seedMode: .seed,
                    isExtended: false,
                    isActive: true,
                    isSeeded: true,
                    address: AppleTalkAddress(network: 200, node: 128, socket: 0),
                    networkRange: AppleTalkNetworkRange(start: 200, end: 200),
                    zones: ["LocalTalk"],
                    defaultZone: "LocalTalk",
                    rxPackets: 1926,
                    txPackets: 2104,
                    forwardedPackets: 864,
                    droppedPackets: 1,
                    localDeliveredPackets: 892
                ),
                RouterPortSnapshot(
                    id: "aurp:air.globaltalk.example:387",
                    kind: .aurp,
                    interface: "air.globaltalk.example:387",
                    seedMode: .nonSeed,
                    isExtended: true,
                    isActive: true,
                    isSeeded: true,
                    address: nil,
                    networkRange: nil,
                    zones: ["GlobalTalk", "RetroNet"],
                    defaultZone: nil,
                    rxPackets: 642,
                    txPackets: 589,
                    forwardedPackets: 412,
                    droppedPackets: 0,
                    localDeliveredPackets: 358
                ),
            ],
            routes: [
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 100, end: 105),
                    portID: iface,
                    nextHop: nil,
                    hops: 0,
                    state: .good,
                    isExtended: true,
                    zones: ["Engineering", "QA"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 110, end: 115),
                    portID: "udp://127.0.0.1:15000",
                    nextHop: nil,
                    hops: 0,
                    state: .good,
                    isExtended: true,
                    zones: ["QEMU Lab"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 200, end: 200),
                    portID: "ltoudp",
                    nextHop: nil,
                    hops: 0,
                    state: .good,
                    isExtended: false,
                    zones: ["LocalTalk"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 310, end: 315),
                    portID: iface,
                    nextHop: AppleTalkAddress(network: 100, node: 254, socket: 0),
                    hops: 1,
                    state: .good,
                    isExtended: true,
                    zones: ["Media Lab"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 4200, end: 4210),
                    portID: "aurp:air.globaltalk.example:387",
                    nextHop: nil,
                    hops: 2,
                    state: .good,
                    isExtended: true,
                    zones: ["GlobalTalk"]
                ),
                RouteTableEntrySnapshot(
                    networkRange: AppleTalkNetworkRange(start: 5100, end: 5100),
                    portID: "aurp:air.globaltalk.example:387",
                    nextHop: nil,
                    hops: 3,
                    state: .suspect,
                    isExtended: true,
                    zones: ["RetroNet"]
                ),
            ],
            zones: [
                ZoneTableEntrySnapshot(zoneName: "Engineering", networks: [AppleTalkNetworkRange(start: 100, end: 105)], portIDs: [iface]),
                ZoneTableEntrySnapshot(zoneName: "GlobalTalk", networks: [AppleTalkNetworkRange(start: 4200, end: 4210)], portIDs: ["aurp:air.globaltalk.example:387"]),
                ZoneTableEntrySnapshot(zoneName: "LocalTalk", networks: [AppleTalkNetworkRange(start: 200, end: 200)], portIDs: ["ltoudp"]),
                ZoneTableEntrySnapshot(zoneName: "Media Lab", networks: [AppleTalkNetworkRange(start: 310, end: 315)], portIDs: [iface]),
                ZoneTableEntrySnapshot(zoneName: "QA", networks: [AppleTalkNetworkRange(start: 100, end: 105)], portIDs: [iface]),
                ZoneTableEntrySnapshot(zoneName: "QEMU Lab", networks: [AppleTalkNetworkRange(start: 110, end: 115)], portIDs: ["udp://127.0.0.1:15000"]),
                ZoneTableEntrySnapshot(zoneName: "RetroNet", networks: [AppleTalkNetworkRange(start: 5100, end: 5100)], portIDs: ["aurp:air.globaltalk.example:387"]),
            ],
            stats: RouterStatsSnapshot(
                totalForwarded: 3316,
                totalDropped: 4,
                totalLocalDelivered: 3832,
                hopLimitDrops: 2,
                noRouteDrops: 2,
                checksumDrops: 0
            )
        )
        let now = Date()
        activityLog = [
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-32), category: "Route", source: "aurp:air.globaltalk.example:387", message: "Net 5100 changed state Good to Suspect (missed RTMP keepalive)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-185), category: "Zone", source: "aurp:air.globaltalk.example:387", message: "Learned zones \"GlobalTalk\", \"RetroNet\" via ZIP."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-190), category: "Route", source: "aurp:air.globaltalk.example:387", message: "Learned route to Net 4200–4210 (2 hops)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-640), category: "Route", source: iface, message: "Learned route to Net 310–315 via 100.254 (1 hop, Zone: Media Lab)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-3835), category: "Port", source: "udp://127.0.0.1:15000", message: "UDP Ethernet (QEMU) port active at 110.1 (Net 110–115, QEMU Lab)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-3836), category: "Port", source: "ltoudp", message: "LocalTalk over UDP port active at 200.128 (Net 200, LocalTalk)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-3838), category: "Port", source: iface, message: "EtherTalk port active at 100.1 (Net 100–105, Engineering, QA, Phase 1/2 transition)."),
            RouterActivityLogEntry(timestamp: now.addingTimeInterval(-3840), category: "Router", source: "Core", message: "Router started, 4 ports, 6 routes, 7 zones."),
        ]
    }

    func clearDemo() {
        isRunning = false
        isStarting = false
        errorMessage = ""
        snapshot = .stopped
        activityLog.removeAll()
        customSerialPathPortIDs.removeAll()
        loadPersistedPorts()
    }
}
