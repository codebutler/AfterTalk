// NBPBrowseService.swift
// AfterTalkGUI
//
// Shared multi-interface AppleTalk NBP (`=:=@*`) browse service.
// Runs one lightweight worker per active interface (Direct for `vmenet*`,
// AfterTalkHelper XPC for physical `en*` in Automatic mode) and feeds:
// - Chooser > AppleShare (AFPServer rows)
// - Chooser > Devices (node-grouped AppleTalk devices)
// - AppleTalk Tools > NBP Lookup (raw NBP tuples)
// - AppleTalk Control Panel (per-interface live status)

import Foundation
import AppleTalkCore
import AFPProtocol
import PAPProtocol
import SwiftImGui

@MainActor
final class NBPBrowseService {
    @State var isBrowsing: Bool = false
    @State var afpServers: [DiscoveredServer] = []
    @State var laserWriters: [DiscoveredServer] = []
    @State var deviceNodes: [AppleTalkDeviceNode] = []
    @State var allEntries: [DiscoveredServer] = []
    @State var interfaceStatuses: [InterfaceBrowseStatus] = []
    @State var availableZones: [String] = []
    @State var selectedZone: String = "*"

    /// Callback fired whenever published results or statuses update.
    var onUpdate: (() -> Void)?

    private var workerTasks: [Task<Void, Never>] = []
    private var generation: UInt64 = 0
    private var zoneSelectionVersion: UInt64 = 0

    /// Per-interface live entity table keyed by `entity.id`.
    private var entriesByInterface: [String: [String: DiscoveredServer]] = [:]
    private var statusByInterface: [String: InterfaceBrowseStatus] = [:]
    private var routerByInterface: [String: AppleTalkRouterInfo] = [:]
    private var routerLastHeardByInterface: [String: Date] = [:]
    private var zonesByInterface: [String: [String]] = [:]
    private var myZoneByInterface: [String: String] = [:]

    /// The learned local AppleTalk router (`A-ROUTER`) on a given interface, if any.
    func routerInfo(for interface: String) -> AppleTalkRouterInfo? {
        routerByInterface[interface]
    }

    // MARK: - Lifecycle

    func start(
        interfaces: [String],
        accessMode: NetworkAccessMode,
        helperWorking: Bool
    ) {
        stop()

        let valid = interfaces.filter { !$0.isEmpty && $0 != "(none)" }
        guard !valid.isEmpty else {
            isBrowsing = false
            interfaceStatuses = []
            recomputePublished()
            return
        }

        generation &+= 1
        let gen = generation
        isBrowsing = true
        entriesByInterface = [:]
        statusByInterface = [:]
        routerByInterface = [:]
        routerLastHeardByInterface = [:]
        zonesByInterface = [:]
        myZoneByInterface = [:]
        availableZones = []
        selectedZone = "*"

        for iface in valid {
            statusByInterface[iface] = InterfaceBrowseStatus(interface: iface, state: .starting)
            entriesByInterface[iface] = [:]
        }
        recomputePublished()

        for iface in valid {
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runInterfaceWorker(
                    interface: iface,
                    accessMode: accessMode,
                    helperWorking: helperWorking,
                    generation: gen
                )
            }
            workerTasks.append(task)
        }
    }

    func stop() {
        generation &+= 1
        for task in workerTasks {
            task.cancel()
        }
        workerTasks.removeAll()
        isBrowsing = false
    }

    func clearResults() {
        entriesByInterface = [:]
        statusByInterface = [:]
        routerByInterface = [:]
        routerLastHeardByInterface = [:]
        zonesByInterface = [:]
        myZoneByInterface = [:]
        afpServers = []
        laserWriters = []
        deviceNodes = []
        allEntries = []
        interfaceStatuses = []
        availableZones = []
        selectedZone = "*"
        onUpdate?()
    }

    /// Select an AppleTalk zone to browse via NBP `BrRq` on interfaces whose router advertises it.
    func setSelectedZone(_ zone: String) {
        let normalized = zone.isEmpty ? "*" : zone
        guard normalized != selectedZone else { return }
        selectedZone = normalized
        zoneSelectionVersion &+= 1
        for key in entriesByInterface.keys {
            entriesByInterface[key] = [:]
        }
        recomputePublished()
    }

    /// Populate deterministic demo entries & statuses for automated UI screenshot capture.
    func seedDemo(
        entries: [DiscoveredServer],
        statuses: [InterfaceBrowseStatus],
        zones: [String] = [],
        selectedZone: String = "*"
    ) {
        stop()
        entriesByInterface = [:]
        statusByInterface = [:]
        routerByInterface = [:]
        zonesByInterface = [:]
        myZoneByInterface = [:]
        for st in statuses {
            statusByInterface[st.interface] = st
            entriesByInterface[st.interface] = [:]
        }
        for entry in entries {
            let iface = entry.interface.isEmpty ? "vmenet0" : entry.interface
            if statusByInterface[iface] == nil {
                statusByInterface[iface] = InterfaceBrowseStatus(interface: iface, state: .browsing)
            }
            entriesByInterface[iface, default: [:]][entry.id] = entry
        }
        self.availableZones = zones
        self.selectedZone = zones.isEmpty ? "*" : (zones.contains(selectedZone) ? selectedZone : (zones.first ?? "*"))
        isBrowsing = true
        recomputePublished()
    }

    // MARK: - Per-Interface Worker

    private func runInterfaceWorker(
        interface: String,
        accessMode: NetworkAccessMode,
        helperWorking: Bool,
        generation gen: UInt64
    ) async {
        let isLToUDP = interface.lowercased().hasPrefix(LToUDPConstants.interfacePrefix)
        let isAURP = interface.lowercased().hasPrefix(AURPConstants.interfacePrefix)
        let isTashTalk = TashTalkConstants.isTashTalkInterface(interface)
        let isVirtual = interface.hasPrefix("vmenet")

        let io: AppleTalkDatagramIO
        if isLToUDP {
            // Zero-privilege userspace UDP multicast — never needs AfterTalk Helper
            if let parsed = LToUDPConstants.parseSpec(interface) {
                io = LToUDPService(group: parsed.group, port: parsed.port)
            } else {
                io = LToUDPService()
            }
        } else if isTashTalk {
            // Direct USB serial port (1 Mbps, RTS/CTS) — never needs AfterTalk Helper
            guard let devPath = TashTalkConstants.parseSpec(interface) else {
                setStatus(interface: interface, state: .failed("Invalid TashTalk serial device"), generation: gen)
                return
            }
            io = TashTalkService(devicePath: devPath)
        } else if isAURP {
            // RFC 1504 AURP over UDP port 387 — connects directly to remote AIR / GlobalTalk peer
            guard let parsed = AURPConstants.parseSpec(interface) else {
                setStatus(interface: interface, state: .failed("Invalid AURP peer"), generation: gen)
                return
            }
            io = AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
        } else {
            // Determine transport: Direct vs Helper XPC
            let useXPC: Bool
            switch accessMode {
            case .direct:
                useXPC = false
            case .helper:
                if !helperWorking {
                    setStatus(interface: interface, state: .needsHelper, generation: gen)
                    return
                }
                useXPC = true
            case .automatic:
                #if os(macOS)
                if isVirtual {
                    useXPC = false
                } else if helperWorking {
                    useXPC = true
                } else {
                    // Physical en* requires BPF privilege on macOS; avoid surfacing raw EACCES
                    setStatus(interface: interface, state: .needsHelper, generation: gen)
                    return
                }
                #else
                useXPC = false
                #endif
            }

            #if os(macOS)
            io = useXPC ? XPCDDPDatagramIO(socket: 0x20) : LocalAppleTalkService()
            #else
            io = LocalAppleTalkService()
            #endif
        }
        var isOpen = false
        do {
            try await io.open(interface: interface, promiscuous: true)
            isOpen = true

            // Phase 2 startup: acquire provisional address, probe for A-ROUTER (ZIP GetNetInfo / RTMP),
            // re-acquire inside THIS-NET-RANGE if routed, and fetch the zone list.
            let (localAddress, zoneDiscovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: interface,
                io: io,
                replySocket: 0x20,
                fetchZoneList: true,
                probeTimeout: .milliseconds(350),
                queryTimeout: .milliseconds(900)
            )
            guard generation == gen else {
                await io.close()
                return
            }
            if let router = zoneDiscovery.router {
                registerDiscoveredRouter(
                    router,
                    myZone: zoneDiscovery.myZone,
                    zones: zoneDiscovery.zones,
                    for: interface,
                    generation: gen
                )
            }

            setStatus(interface: interface, state: .browsing, generation: gen)

            let replyAddr = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)

            // Progressive backoff: 1s, 2s, 4s, then steady 10s
            let backoffSchedule: [TimeInterval] = [1.0, 2.0, 4.0, 10.0]
            var sendCount = 0
            var lastLookup = Date.distantPast
            var lastPublish = Date.distantPast
            var lastZoneVersion = zoneSelectionVersion
            var dirty = false

            while !Task.isCancelled && generation == gen {
                // Immediately re-query when the user selects a different zone in the Chooser
                if zoneSelectionVersion != lastZoneVersion {
                    lastZoneVersion = zoneSelectionVersion
                    sendCount = 0
                    lastLookup = Date.distantPast
                }

                let interval = backoffSchedule[min(sendCount, backoffSchedule.count - 1)]
                if Date().timeIntervalSince(lastLookup) >= interval {
                    let targetZone = selectedZone
                    if let router = routerByInterface[interface] {
                        let ifaceZones = zonesByInterface[interface] ?? []
                        let zoneMatchesInterface = targetZone == "*"
                            || ifaceZones.isEmpty
                            || ifaceZones.contains(where: { $0.caseInsensitiveCompare(targetZone) == .orderedSame })
                        if zoneMatchesInterface {
                            let effectiveZone = router.effectiveNBPZone(for: targetZone)
                            let brRq = NBPBuilder.broadcastRequestPacket(
                                object: "=",
                                type: "=",
                                zone: effectiveZone,
                                id: UInt8.random(in: 1...255),
                                address: replyAddr
                            )
                            let routerNIS = AppleTalkAddress(
                                network: router.address.network,
                                node: router.address.node,
                                socket: NBPConstants.nisSocket
                            )
                            try await io.sendDDP(
                                destination: routerNIS,
                                sourceSocket: 0x20,
                                protocolType: DDPConstants.protocolNBP,
                                payload: brRq
                            )
                        }
                    } else if targetZone == "*" || availableZones.isEmpty {
                        // Zoneless local link: broadcast NBP LkUp to all local nodes
                        let nbpRequest = NBPBuilder.lookupPacket(
                            object: "=",
                            type: "=",
                            zone: "*",
                            id: UInt8.random(in: 1...255),
                            address: replyAddr
                        )
                        try await io.sendDDP(
                            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                            sourceSocket: 0x20,
                            protocolType: DDPConstants.protocolNBP,
                            payload: nbpRequest
                        )
                        try await io.sendDDP(
                            destination: AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
                            sourceSocket: 0x20,
                            protocolType: DDPConstants.protocolNBP,
                            payload: nbpRequest
                        )
                    }
                    lastLookup = Date()
                    sendCount += 1
                }

                if let datagram = try await io.readDDP() {
                    if datagram.protocolType == DDPConstants.protocolNBP {
                        let tuples = NBPParser.parseLookupReply(datagram.payload)
                        if !tuples.isEmpty {
                            let now = Date()
                            let activeZone = selectedZone
                            for tuple in tuples {
                                // Per Inside AppleTalk Ch. 7: non-extended responders may echo "*"
                                // even when queried for a named zone.
                                let resolvedZone = (tuple.zone == "*" && activeZone != "*") ? activeZone : tuple.zone
                                let entity = DiscoveredServer(
                                    object: tuple.object,
                                    type: tuple.type,
                                    zone: resolvedZone,
                                    network: tuple.network,
                                    node: tuple.node,
                                    socket: tuple.socket,
                                    interface: interface,
                                    lastSeen: now,
                                    isUnavailable: false
                                )
                                entriesByInterface[interface, default: [:]][entity.id] = entity
                                dirty = true
                            }
                        }
                    } else if datagram.protocolType == RTMPConstants.dataProtocolType,
                              let rtmp = RTMPParser.parseData(datagram.payload) {
                        if let existing = routerByInterface[interface] {
                            // Inside AppleTalk Ch. 5 p. 5-20: verify cable range matches THIS-NET-RANGE
                            // and refresh the 50s router aging timer.
                            if rtmp.networkRange == existing.networkRange {
                                routerLastHeardByInterface[interface] = Date()
                                if existing.address != rtmp.routerAddress {
                                    let rotated = AppleTalkRouterInfo(
                                        address: rtmp.routerAddress,
                                        networkRange: existing.networkRange,
                                        isExtended: existing.isExtended,
                                        defaultZone: existing.defaultZone,
                                        multicastAddress: existing.multicastAddress,
                                        onlyOneZone: existing.onlyOneZone,
                                        useBroadcast: existing.useBroadcast
                                    )
                                    routerByInterface[interface] = rotated
                                    if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                                        await routerConfigurable.setRouter(rotated)
                                    }
                                }
                            }
                        } else {
                            // Passively detected a router from its periodic 10s RTMP Data broadcast
                            let detected = AppleTalkRouterInfo(
                                address: rtmp.routerAddress,
                                networkRange: rtmp.networkRange,
                                isExtended: rtmp.isExtended
                            )
                            if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                                await routerConfigurable.setRouter(detected)
                            }
                            let fetched = await AppleTalkZoneDiscovery.fetchZones(
                                from: detected,
                                io: io,
                                replySocket: 0x20,
                                timeout: .milliseconds(900)
                            )
                            if let finalRouter = fetched.router {
                                if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                                    await routerConfigurable.setRouter(finalRouter)
                                }
                                registerDiscoveredRouter(
                                    finalRouter,
                                    myZone: fetched.myZone,
                                    zones: fetched.zones,
                                    for: interface,
                                    generation: gen
                                )
                                sendCount = 0
                                lastLookup = Date.distantPast
                            }
                        }
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(15))
                }

                let now = Date()
                // Inside AppleTalk Ch. 5 p. 5-20 & Ch. 8 p. 8-10: age out A-ROUTER & zones after 50s without RTMP.
                if let lastHeard = routerLastHeardByInterface[interface],
                   now.timeIntervalSince(lastHeard) >= RTMPConstants.agingTimeout {
                    routerByInterface.removeValue(forKey: interface)
                    routerLastHeardByInterface.removeValue(forKey: interface)
                    zonesByInterface.removeValue(forKey: interface)
                    myZoneByInterface.removeValue(forKey: interface)
                    if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
                        await routerConfigurable.setRouter(nil)
                    }
                    recomputeZones()
                    sendCount = 0
                    lastLookup = Date.distantPast
                }
                if now.timeIntervalSince(lastPublish) >= 0.5 {
                    let expired = pruneStaleEntries(for: interface, now: now)
                    if dirty || expired {
                        recomputePublished()
                        dirty = false
                    }
                    lastPublish = now
                }
            }
        } catch is CancellationError {
            // Normal stop
        } catch {
            if generation == gen {
                let msg = error.localizedDescription
                let lowered = msg.lowercased()
                if lowered.contains("permission") || lowered.contains("eperm") || lowered.contains("eacces") || lowered.contains("operation not permitted") {
                    setStatus(interface: interface, state: .needsHelper, generation: gen)
                } else {
                    setStatus(interface: interface, state: .failed(msg), generation: gen)
                }
            }
        }

        if isOpen {
            await io.close()
        }
    }

    private func registerDiscoveredRouter(
        _ router: AppleTalkRouterInfo,
        myZone: String?,
        zones: [String],
        for interface: String,
        generation gen: UInt64
    ) {
        guard generation == gen else { return }
        routerByInterface[interface] = router
        routerLastHeardByInterface[interface] = Date()
        zonesByInterface[interface] = zones
        if let myZone, !myZone.isEmpty {
            myZoneByInterface[interface] = myZone
        }
        recomputeZones()
    }

    private func recomputeZones() {
        var seen = Set<String>()
        var union: [String] = []
        for list in zonesByInterface.values {
            for z in list {
                let key = z.lowercased()
                if seen.insert(key).inserted {
                    union.append(z)
                }
            }
        }
        union.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        availableZones = union

        if union.isEmpty {
            selectedZone = "*"
        } else if selectedZone == "*" || !union.contains(where: { $0.caseInsensitiveCompare(selectedZone) == .orderedSame }) {
            // Default to this node's own zone (learned via GetNetInfo / GetMyZone), else first zone
            if let preferred = myZoneByInterface.values.first(where: { !$0.isEmpty }),
               let match = union.first(where: { $0.caseInsensitiveCompare(preferred) == .orderedSame }) {
                selectedZone = match
            } else {
                selectedZone = union[0]
            }
        }
        onUpdate?()
    }

    private func setStatus(interface: String, state: InterfaceBrowseState, generation gen: UInt64) {
        guard generation == gen else { return }
        var st = statusByInterface[interface] ?? InterfaceBrowseStatus(interface: interface, state: state)
        st.state = state
        statusByInterface[interface] = st
        recomputePublished()
    }

    private func pruneStaleEntries(for interface: String, now: Date) -> Bool {
        guard var map = entriesByInterface[interface] else { return false }
        var removed = false
        for (key, entry) in map where now.timeIntervalSince(entry.lastSeen) >= 35.0 {
            map.removeValue(forKey: key)
            removed = true
        }
        if removed {
            entriesByInterface[interface] = map
        }
        return removed
    }

    // MARK: - Aggregation & Deduplication

    private func recomputePublished() {
        let allRaw = entriesByInterface.values.flatMap(\.values)

        // 1. Raw tuples sorted alphabetically (for AppleTalk Tools)
        allEntries = allRaw.sorted { a, b in
            let cmp = a.object.localizedCaseInsensitiveCompare(b.object)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.type.localizedCaseInsensitiveCompare(b.type) == .orderedAscending
        }

        // 2. AFPServer rows: dedupe bridged duplicates (same name + net.node.socket on 2 links -> prefer vmenet*)
        let rawAFP = allRaw.filter { $0.type == "AFPServer" }
        var bridgedMap: [String: DiscoveredServer] = [:]
        for srv in rawAFP {
            let bridgeKey = "\(srv.object.lowercased())@\(srv.network).\(srv.node).\(srv.socket)"
            if let existing = bridgedMap[bridgeKey] {
                if srv.interface.hasPrefix("vmenet") && !existing.interface.hasPrefix("vmenet") {
                    bridgedMap[bridgeKey] = srv
                }
            } else {
                bridgedMap[bridgeKey] = srv
            }
        }
        afpServers = bridgedMap.values.sorted { a, b in
            let cmp = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.interface < b.interface
        }

        // 2b. AppleTalk PAP printer rows (LaserWriter, ImageWriter II, LQ, DeskWriter, StyleWriter)
        let rawPrinters = allRaw.filter { ClassicPrinterType.from(nbpType: $0.type) != nil }
        var bridgedPrinters: [String: DiscoveredServer] = [:]
        for printer in rawPrinters {
            let bridgeKey = "\(printer.object.lowercased()):\(printer.type.lowercased())@\(printer.network).\(printer.node).\(printer.socket)"
            if let existing = bridgedPrinters[bridgeKey] {
                if printer.interface.hasPrefix("vmenet") && !existing.interface.hasPrefix("vmenet") {
                    bridgedPrinters[bridgeKey] = printer
                }
            } else {
                bridgedPrinters[bridgeKey] = printer
            }
        }
        laserWriters = bridgedPrinters.values.sorted { a, b in
            let cmp = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.interface < b.interface
        }

        // 3. Node-grouped AppleTalk Devices (grouped by interface + network.node, bridged dedupe preferring vmenet*)
        var byNode: [String: [DiscoveredServer]] = [:]
        for entry in allRaw {
            let key = "\(entry.interface)|\(entry.network).\(entry.node)"
            byNode[key, default: []].append(entry)
        }
        var groupedNodes: [AppleTalkDeviceNode] = []
        for (key, list) in byNode {
            guard let first = list.first else { continue }
            let afp = list.first(where: { $0.type == "AFPServer" })
            let workstation = list.first(where: { $0.type == "Workstation" })
            let displayName = workstation?.object ?? afp?.object ?? first.object
            let uniqueTypes = Array(Set(list.map(\.type))).sorted { a, b in
                // Prefer AFPServer first, Workstation second, then alphabetical
                if a == "AFPServer" { return true }
                if b == "AFPServer" { return false }
                if a == "Workstation" { return true }
                if b == "Workstation" { return false }
                return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
            }
            groupedNodes.append(AppleTalkDeviceNode(
                id: key,
                displayName: displayName,
                network: first.network,
                node: first.node,
                zone: first.zone,
                interface: first.interface,
                types: uniqueTypes,
                afpServer: afp,
                entries: list
            ))
        }
        // Collapse bridged identical devices (same displayName + net.node across links -> prefer vmenet*)
        var dedupNodes: [String: AppleTalkDeviceNode] = [:]
        for node in groupedNodes {
            let bKey = "\(node.displayName.lowercased())@\(node.network).\(node.node)"
            if let existing = dedupNodes[bKey] {
                if node.interface.hasPrefix("vmenet") && !existing.interface.hasPrefix("vmenet") {
                    dedupNodes[bKey] = node
                }
            } else {
                dedupNodes[bKey] = node
            }
        }
        deviceNodes = dedupNodes.values.sorted { a, b in
            let cmp = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.interface < b.interface
        }

        // 4. Per-interface statuses with counts
        var updatedStatuses: [InterfaceBrowseStatus] = []
        for iface in statusByInterface.keys.sorted() {
            var st = statusByInterface[iface]!
            let list = entriesByInterface[iface]?.values ?? Dictionary<String, DiscoveredServer>().values
            st.serverCount = list.filter { $0.type == "AFPServer" }.count
            let uniqueNodes = Set(list.map { "\($0.network).\($0.node)" })
            st.deviceCount = uniqueNodes.count
            updatedStatuses.append(st)
        }
        interfaceStatuses = updatedStatuses

        onUpdate?()
    }
}
