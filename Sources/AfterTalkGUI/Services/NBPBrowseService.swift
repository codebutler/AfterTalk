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
import AfterTalkChat
import AfterTalkClient
import AppleTalkCore
import AFPProtocol
import PAPProtocol
import Shared
import SwiftImGui

/// Finds AppleTalk servers, printers and other devices on every network.
@MainActor
final class NBPBrowseService {
    @State var isBrowsing: Bool = false
    @State var afpServers: [DiscoveredServer] = []
    @State var laserWriters: [DiscoveredServer] = []
    @State var chatRooms: [DiscoveredServer] = []
    /// How many people are in the rooms of `chatRooms` that answered (``RoomHeadcount``).
    @State private var roomPeople: [RoomPlace: Int] = [:]
    @State var deviceNodes: [AppleTalkDeviceNode] = []
    @State var allEntries: [DiscoveredServer] = []
    /// What was found in the other zones, for the Network Map. The Chooser shows one zone at a time.
    @State var entriesInOtherZones: [DiscoveredServer] = []
    /// The zones (``NetworkMapSnapshot/zoneKey(_:)``) of which it is known what is there.
    @State var searchedZones: Set<String> = []
    @State var interfaceStatuses: [InterfaceBrowseStatus] = []
    @State var availableZones: [String] = []
    @State var selectedZone: String = "*"

    /// Callback fired whenever published results or statuses update.
    var onUpdate: (() -> Void)?

    /// Whether someone looks at the list of rooms, so that rooms are asked how many people they have.
    var countsRoomPeople: () -> Bool = { false }
    private var roomQuestions: [RoomPlace: RoomQuestion] = [:]
    /// The zones to search for the Network Map, and which of them are open there. Nil while it is not shown.
    var zonesForMap: () -> (names: [String], open: Set<String>)? = { nil }
    var zoneSweep = ZoneSweep()

    private struct RoomPlace: Hashable {
        let interface: String
        let address: AppleTalkAddress

        init(_ entry: DiscoveredServer) {
            interface = entry.interface
            address = AppleTalkAddress(network: entry.network, node: entry.node, socket: entry.socket)
        }
    }

    private struct RoomQuestion {
        let transaction: UInt16
        let askedAt: ContinuousClock.Instant
        var answeredAt: ContinuousClock.Instant?
    }

    /// The running search on each interface.
    private var workers: [String: Task<Void, Never>] = [:]
    /// How to start a search again with the settings of the last ``start(interfaces:accessMode:helperWorking:)``.
    private var startWorker: ((_ interface: String) -> Task<Void, Never>)?
    /// Interfaces that something else needs for itself now. What was found on them stays in the list.
    private var pausedInterfaces: Set<String> = []
    var generation: UInt64 = 0
    var zoneSelectionVersion: UInt64 = 0
    var peerLookupVersion: UInt64 = 0
    private var publishTask: Task<Void, Never>?
    private var nextPublish = ContinuousClock.now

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
        zoneSweep = ZoneSweep()
        availableZones = []
        selectedZone = "*"

        for iface in valid {
            statusByInterface[iface] = InterfaceBrowseStatus(interface: iface, state: .starting)
            entriesByInterface[iface] = [:]
        }
        recomputePublished()

        let startWorker = { [weak self] (iface: String) in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runInterfaceWorker(
                    interface: iface,
                    accessMode: accessMode,
                    helperWorking: helperWorking,
                    generation: gen
                )
            }
        }
        self.startWorker = startWorker
        for iface in valid where !pausedInterfaces.contains(iface) { workers[iface] = startWorker(iface) }
    }

    /// Searches on all interfaces but these, until called again.
    func pause(_ interfaces: Set<String>) {
        guard interfaces != pausedInterfaces else { return }
        pausedInterfaces = interfaces
        guard isBrowsing, let startWorker else { return }
        for iface in statusByInterface.keys {
            if interfaces.contains(iface) {
                workers.removeValue(forKey: iface)?.cancel()
            } else if workers[iface] == nil {
                workers[iface] = startWorker(iface)
            }
        }
    }

    /// Whether a search runs on `interface`, and is not paused.
    func isSearching(_ interface: String) -> Bool { workers[interface] != nil }

    func stop() {
        generation &+= 1
        for task in workers.values {
            task.cancel()
        }
        workers = [:]
        startWorker = nil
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

    /// Nothing behind the router can be reached anymore.
    func forgetOtherZones() {
        zoneSweep = ZoneSweep()
        recomputePublished()
    }

    func clearResults() {
        entriesByInterface = [:]
        statusByInterface = [:]
        routerByInterface = [:]
        routerLastHeardByInterface = [:]
        zonesByInterface = [:]
        myZoneByInterface = [:]
        roomPeople = [:]
        roomQuestions = [:]
        afpServers = []
        laserWriters = []
        chatRooms = []
        deviceNodes = []
        allEntries = []
        zoneSweep = ZoneSweep()
        entriesInOtherZones = []
        searchedZones = []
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
        selectedZone: String = "*",
        roomPeople: [Int] = []
    ) {
        stop()
        self.roomPeople = Dictionary(zip(entries.map(RoomPlace.init), roomPeople)) { $1 }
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

    /// Remembers what was heard on `interface`. Anyone on the network can send answers, with names and
    /// addresses they make up, so more names than a network has are not taken.
    ///
    /// - Returns: Whether the list has a new entry.
    @discardableResult
    func add(_ entry: DiscoveredServer, heardOn interface: String) -> Bool {
        let known = entriesByInterface[interface] ?? [:]
        let isNew = known[entry.id] == nil
        if isNew {
            guard known.count < Self.maxEntries else { return false }
            // One peer must not take the room of the others, which share `interface`.
            var ofLink = 0, ofNode = 0
            for other in known.values where other.interface == entry.interface {
                ofLink += 1
                if other.network == entry.network, other.node == entry.node { ofNode += 1 }
            }
            guard ofNode < Self.maxEntriesPerNode,
                  ofLink < (entry.interface == interface ? Self.maxEntries : Self.maxEntriesPerPeer) else { return false }
        }
        entriesByInterface[interface, default: [:]][entry.id] = entry
        return isNew
    }

    nonisolated static let maxEntries = 2_000
    static let maxEntriesPerPeer = 250
    nonisolated static let maxEntriesPerNode = 64

    /// Updates the lists soon, for all changes until then together. A long list takes time to sort, and the
    /// app must still react: the pause grows with it, so that sorting takes a tenth of the time at most.
    func publishSoon() {
        guard publishTask == nil else { return }
        publishTask = Task { [weak self] in
            if let next = self?.nextPublish { try? await Task.sleep(until: next, clock: .continuous) }
            guard let self else { return }
            publishTask = nil
            let start = ContinuousClock.now
            recomputePublished()
            nextPublish = .now + max(.milliseconds(500), (ContinuousClock.now - start) * 9)
        }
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

    // MARK: - People in chat rooms

    /// How many people are in `room`, if it said so.
    func people(in room: DiscoveredServer) -> Int? { roomPeople[RoomPlace(room)] }

    /// The questions to send now to rooms found by the search on `interface`: to each one every 10 seconds,
    /// and after 3 seconds again to one that has not answered yet.
    func dueRoomQuestions(on interface: String) -> [(room: AppleTalkAddress, request: Data)] {
        guard countsRoomPeople() else { return [] }
        let now = ContinuousClock.now
        return (entriesByInterface[interface] ?? [:]).values.compactMap { entry in
            guard entry.type.caseInsensitiveCompare(RoomHeadcount.nbpType) == .orderedSame else { return nil }
            let place = RoomPlace(entry), last = roomQuestions[place]
            if let last, now - last.askedAt < (last.answeredAt == nil ? .seconds(3) : .seconds(10)) { return nil }
            if let answeredAt = last?.answeredAt, now - answeredAt > .seconds(35) { roomPeople[place] = nil }
            let transaction = UInt16.random(in: 1...UInt16.max)
            roomQuestions[place] = RoomQuestion(transaction: transaction, askedAt: now, answeredAt: last?.answeredAt)
            return (place.address, RoomHeadcount.request(transactionID: transaction))
        }
    }

    /// Notes how many people a room has, if `datagram` is its answer to a question.
    @discardableResult
    func takeRoomAnswer(_ datagram: AppleTalkDatagram) -> Bool {
        guard datagram.protocolType == DDPConstants.protocolATP, let answer = ATPHeader(data: datagram.payload),
              let people = RoomHeadcount.people(in: answer),
              let place = roomQuestions.first(where: { place, question in
                  question.transaction == answer.transactionID && place.address.node == datagram.sourceNode
                      && place.address.socket == datagram.sourceSocket
                      && (place.address.network == datagram.sourceNet || datagram.sourceNet == 0)
              })?.key
        else { return false }
        roomQuestions[place]?.answeredAt = .now
        if roomPeople[place] != people { roomPeople[place] = people }
        return true
    }

    // MARK: - Aggregation & Deduplication

    /// Whether an NBP type is that of a chat room. Names are compared without regard to case
    /// (*Inside AppleTalk*, 2nd Ed., Chapter 7, p. 7-5).
    static func isChatRoom(type: String) -> Bool {
        type.caseInsensitiveCompare(GlobalTalkChat.nbpType) == .orderedSame
    }

    func recomputePublished() {
        let allRaw = entriesByInterface.values.flatMap(\.values)

        // 1. Raw tuples sorted alphabetically (for AppleTalk Tools)
        allEntries = allRaw.sorted { a, b in
            let cmp = a.object.localizedCaseInsensitiveCompare(b.object)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.type.localizedCaseInsensitiveCompare(b.type) == .orderedAscending
        }

        entriesInOtherZones = zoneSweep.entries(except: selectedZone)
        searchedZones = zoneSweep.searchedZones.union(routerByInterface.isEmpty ? [] : [NetworkMapSnapshot.zoneKey(selectedZone)])

        // 2. Rows for the Chooser
        afpServers = Self.withoutBridgedCopies(allRaw.filter { $0.type == "AFPServer" })
        // The printers that AfterTalk has a driver for. The Network Map shows the others too.
        laserWriters = Self.withoutBridgedCopies(allRaw.filter { PrinterDrivers.driver(forNBPType: $0.type) != nil })
        chatRooms = Self.withoutBridgedCopies(allRaw.filter { Self.isChatRoom(type: $0.type) })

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

    /// The entries by name, each once: a LAN bridge shows the same name and address on two links.
    private static func withoutBridgedCopies(_ entries: [DiscoveredServer]) -> [DiscoveredServer] {
        // What a peer or a virtual machine offers is reached without the bridge.
        func rank(_ interface: String) -> Int {
            PeerAppleTalkNode.isPeerInterface(interface) ? 2 : interface.hasPrefix("vmenet") ? 1 : 0
        }
        var byKey: [String: DiscoveredServer] = [:]
        for entry in entries {
            let key = "\(entry.object.lowercased()):\(entry.type.lowercased())@\(entry.network).\(entry.node).\(entry.socket)"
            if let existing = byKey[key], rank(existing.interface) >= rank(entry.interface) { continue }
            byKey[key] = entry
        }
        return byKey.values.sorted { a, b in
            let order = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
            return order == .orderedSame ? (a.type, a.interface) < (b.type, b.interface) : order == .orderedAscending
        }
    }
}
