// AppleTalkRouterService.swift
// AfterTalkGUI
//
// In-app Phase 2 AppleTalk Internet Router service wrapping `AppleTalkRouter`.
// Persists configured router ports across launches and polls live routing table,
// zone list, and packet counters for the Platinum Router UI.

import Foundation
import SwiftImGui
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
        zones: String = RouterPortConfig.defaultZoneName,
        localPort: String = "387"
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
            let localPortNum = UInt16(localPort.trimmingCharacters(in: .whitespaces)) ?? AURPConstants.defaultPort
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

@MainActor
final class AppleTalkRouterService {
    private static let defaultsKey = "AfterTalkGUI.RouterPorts.v1"
    private static let autoStartDefaultsKey = "AfterTalkGUI.RouterAutoStart.v1"

    @State var ports: [RouterPortDraft] = []
    @State var selectedPortIndex: Int32 = -1
    @State var selectedTabIndex: Int32 = 0
    @State var autoStart: Bool = false
    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var errorMessage: String = ""
    @State var snapshot: RouterSnapshot = .stopped

    private var router: AppleTalkRouter?
    private var pollTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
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
                zones: RouterPortConfig.defaultZoneName
            ),
            RouterPortDraft(
                kind: .ltoUDP,
                interface: "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)",
                seedMode: .softSeed,
                rangeStart: "200",
                rangeEnd: "200",
                zones: RouterPortConfig.defaultZoneName
            ),
        ]
        selectedPortIndex = 0
        persistPorts()
    }

    func persistPorts() {
        if let data = try? JSONEncoder().encode(ports) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func loadPersistedPorts() {
        autoStart = UserDefaults.standard.bool(forKey: Self.autoStartDefaultsKey)
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode([RouterPortDraft].self, from: data),
              !saved.isEmpty else {
            return
        }
        ports = saved
        selectedPortIndex = 0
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
        ports.remove(at: idx)
        if ports.isEmpty {
            selectedPortIndex = -1
        } else if idx >= ports.count {
            selectedPortIndex = Int32(ports.count - 1)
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

    func start() {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard !ports.isEmpty else {
            errorMessage = "Add at least one port before starting the router."
            return
        }

        let builtConfigs: [RouterPortConfig]
        do {
            builtConfigs = try ports.enumerated().map { idx, draft in
                try draft.toRouterPortConfig(index: idx)
            }
            let routerConfig = AppleTalkRouterConfig(ports: builtConfigs)
            try routerConfig.validate()

            let instance = AppleTalkRouter(config: routerConfig)
            self.router = instance
            self.autoStart = true
            UserDefaults.standard.set(true, forKey: Self.autoStartDefaultsKey)
            self.isStarting = true

            startTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await instance.start()
                    guard !Task.isCancelled else {
                        await instance.stop()
                        return
                    }
                    self.isStarting = false
                    self.isRunning = true
                    self.snapshot = await instance.snapshot()
                    self.onRouterStateChanged?(instance)
                    self.startPolling(instance)
                } catch {
                    self.isStarting = false
                    self.isRunning = false
                    self.router = nil
                    self.snapshot = .stopped
                    self.errorMessage = PlatinumForm.friendlyError(error.localizedDescription)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            UserDefaults.standard.set(false, forKey: Self.autoStartDefaultsKey)
        }
        startTask?.cancel()
        startTask = nil
        pollTask?.cancel()
        pollTask = nil

        let active = router
        router = nil
        onRouterStateChanged?(nil)
        isStarting = false
        isRunning = false
        snapshot = .stopped

        if let active {
            Task.detached {
                await active.stop()
            }
        }
    }

    private func startPolling(_ instance: AppleTalkRouter) {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self, self.isRunning else { break }
                self.snapshot = await instance.snapshot()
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
        selectedPortIndex = 0
        isRunning = true
        isStarting = false
        errorMessage = ""

        snapshot = RouterSnapshot(
            isRunning: true,
            startedAt: Date().addingTimeInterval(-3840),
            ports: [
                RouterPortSnapshot(
                    id: iface,
                    kind: .etherTalk,
                    interface: iface,
                    seedMode: .seed,
                    isExtended: true,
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
                ZoneTableEntrySnapshot(zoneName: "RetroNet", networks: [AppleTalkNetworkRange(start: 5100, end: 5100)], portIDs: ["aurp:air.globaltalk.example:387"]),
            ],
            stats: RouterStatsSnapshot(
                totalForwarded: 2704,
                totalDropped: 4,
                totalLocalDelivered: 3190,
                hopLimitDrops: 2,
                noRouteDrops: 2,
                checksumDrops: 0
            )
        )
    }

    func clearDemo() {
        isRunning = false
        isStarting = false
        errorMessage = ""
        snapshot = .stopped
        loadPersistedPorts()
    }
}
