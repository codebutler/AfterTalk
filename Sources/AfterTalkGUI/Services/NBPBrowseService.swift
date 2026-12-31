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
import AFPSession
import AppleTalkCore
import AFPProtocol
import PAPProtocol
import Shared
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

    var workerTasks: [Task<Void, Never>] = []
    var generation: UInt64 = 0
    var zoneSelectionVersion: UInt64 = 0
    var peerLookupVersion: UInt64 = 0

    /// Per-interface live entity table keyed by `entity.id`.
    var entriesByInterface: [String: [String: DiscoveredServer]] = [:]
    var statusByInterface: [String: InterfaceBrowseStatus] = [:]
    var routerByInterface: [String: AppleTalkRouterInfo] = [:]
    var routerLastHeardByInterface: [String: Date] = [:]
    var zonesByInterface: [String: [String]] = [:]
    var myZoneByInterface: [String: String] = [:]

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

    func isBrowsing(_ interface: String) -> Bool {
        isBrowsing && statusByInterface[interface] != nil
    }

    /// Look for the servers of peers now, because a peer connected or left.
    func lookUpPeersAgain() {
        entriesByInterface[PeerAppleTalkNode.interface] = [:]
        peerLookupVersion &+= 1
        recomputePublished()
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

    // `runInterfaceWorker` lives in `Backends/NBPBrowse+Native.swift` and `WASI/Backends/NBPBrowse+WASI.swift`.

    func registerDiscoveredRouter(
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

    func recomputeZones() {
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

    func setStatus(interface: String, state: InterfaceBrowseState, generation gen: UInt64) {
        guard generation == gen else { return }
        var st = statusByInterface[interface] ?? InterfaceBrowseStatus(interface: interface, state: state)
        st.state = state
        statusByInterface[interface] = st
        recomputePublished()
    }

    func pruneStaleEntries(for interface: String, now: Date) -> Bool {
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

    /// Which of two entries for one address to list. What a peer offers is reached without the LAN bridge
    /// that also shows it.
    private static func isBetterRoute(_ new: DiscoveredServer, than old: DiscoveredServer) -> Bool {
        if PeerAppleTalkNode.isPeerInterface(new.interface) { return true }
        return new.interface.hasPrefix("vmenet") && !old.interface.hasPrefix("vmenet")
            && !PeerAppleTalkNode.isPeerInterface(old.interface)
    }

    func recomputePublished() {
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
                if Self.isBetterRoute(srv, than: existing) { bridgedMap[bridgeKey] = srv }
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
        // Of peers' printers only those that the Chooser can print to: it speaks PAP, and the Color
        // StyleWriters speak GrayShare on ADSP. The Network Map shows them all.
        let rawPrinters = allRaw.filter {
            guard let type = ClassicPrinterType.from(nbpType: $0.type) else { return false }
            return type.transport == .pap || !PeerAppleTalkNode.isPeerInterface($0.interface)
        }
        var bridgedPrinters: [String: DiscoveredServer] = [:]
        for printer in rawPrinters {
            let bridgeKey = "\(printer.object.lowercased()):\(printer.type.lowercased())@\(printer.network).\(printer.node).\(printer.socket)"
            if let existing = bridgedPrinters[bridgeKey] {
                if Self.isBetterRoute(printer, than: existing) { bridgedPrinters[bridgeKey] = printer }
            } else {
                bridgedPrinters[bridgeKey] = printer
            }
        }
        laserWriters = bridgedPrinters.values.sorted { a, b in
            let cmp = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return (a.type, a.interface) < (b.type, b.interface)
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
