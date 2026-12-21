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
import SwiftImGui

@MainActor
final class NBPBrowseService {
    @State var isBrowsing: Bool = false
    @State var afpServers: [DiscoveredServer] = []
    @State var deviceNodes: [AppleTalkDeviceNode] = []
    @State var allEntries: [DiscoveredServer] = []
    @State var interfaceStatuses: [InterfaceBrowseStatus] = []

    /// Callback fired whenever published results or statuses update.
    var onUpdate: (() -> Void)?

    private var workerTasks: [Task<Void, Never>] = []
    private var generation: UInt64 = 0

    /// Per-interface live entity table keyed by `entity.id`.
    private var entriesByInterface: [String: [String: DiscoveredServer]] = [:]
    private var statusByInterface: [String: InterfaceBrowseStatus] = [:]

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
        afpServers = []
        deviceNodes = []
        allEntries = []
        interfaceStatuses = []
        onUpdate?()
    }

    /// Populate deterministic demo entries & statuses for automated UI screenshot capture.
    func seedDemo(
        entries: [DiscoveredServer],
        statuses: [InterfaceBrowseStatus]
    ) {
        stop()
        entriesByInterface = [:]
        statusByInterface = [:]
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
        let isVirtual = interface.hasPrefix("vmenet")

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
            if isVirtual {
                useXPC = false
            } else if helperWorking {
                useXPC = true
            } else {
                // Physical en* requires BPF privilege on macOS; avoid surfacing raw EACCES
                setStatus(interface: interface, state: .needsHelper, generation: gen)
                return
            }
        }

        let io: AppleTalkDatagramIO = useXPC ? XPCDDPDatagramIO(socket: 0x20) : LocalAppleTalkService()
        var isOpen = false
        do {
            try await io.open(interface: interface, promiscuous: true)
            isOpen = true

            let localAddress: AppleTalkAddress
            if let selfAddressing = io as? any AppleTalkSelfAddressingIO,
               let acquired = await selfAddressing.acquiredLocalAddress() {
                localAddress = acquired
            } else {
                localAddress = try await AppleTalkAddressAcquirer.acquire(interface: interface, io: io)
                try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
            }

            guard generation == gen else {
                await io.close()
                return
            }
            setStatus(interface: interface, state: .browsing, generation: gen)

            // Browse all NBP entities (`=:=@*`) so one socket/node serves AppleShare, Devices, and Tools
            let nbpRequest = NBPBuilder.lookupPacket(
                object: "=",
                type: "=",
                zone: "*",
                id: UInt8.random(in: 1...255),
                address: AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: 0x20)
            )

            // Progressive backoff: 1s, 2s, 4s, then steady 10s
            let backoffSchedule: [TimeInterval] = [1.0, 2.0, 4.0, 10.0]
            var sendCount = 0
            var lastLookup = Date.distantPast
            var lastPublish = Date.distantPast
            var dirty = false

            while !Task.isCancelled && generation == gen {
                let interval = backoffSchedule[min(sendCount, backoffSchedule.count - 1)]
                if Date().timeIntervalSince(lastLookup) >= interval {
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
                    lastLookup = Date()
                    sendCount += 1
                }

                if let datagram = try await io.readDDP() {
                    if datagram.protocolType == DDPConstants.protocolNBP {
                        let tuples = NBPParser.parseLookupReply(datagram.payload)
                        if !tuples.isEmpty {
                            let now = Date()
                            for tuple in tuples {
                                let entity = DiscoveredServer(
                                    object: tuple.object,
                                    type: tuple.type,
                                    zone: tuple.zone,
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
                    }
                } else {
                    try await Task.sleep(for: .milliseconds(15))
                }

                let now = Date()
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
