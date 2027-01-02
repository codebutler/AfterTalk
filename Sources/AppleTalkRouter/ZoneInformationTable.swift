// ZoneInformationTable.swift
// AppleTalkRouter
//
// ZIP Zone Information Table (ZIT) and reply builders per Inside AppleTalk, 2nd Ed., Chapter 8.

public import Foundation
public import AppleTalkCore

/// One entry in the router's Zone Information Table (ZIT), keyed by network range.
public struct ZITEntry: Equatable, Sendable {
    public var networkRange: AppleTalkNetworkRange
    public var zones: [String]
    public var isComplete: Bool
    /// Total zone count promised by a multi-packet ZIP `ExtendedReply` (`0x08`).
    public var expectedZoneCount: Int?
    public var defaultZone: String?

    public init(
        networkRange: AppleTalkNetworkRange,
        zones: [String] = [],
        isComplete: Bool = false,
        expectedZoneCount: Int? = nil,
        defaultZone: String? = nil
    ) {
        self.networkRange = networkRange
        self.zones = zones
        self.isComplete = isComplete
        self.expectedZoneCount = expectedZoneCount
        self.defaultZone = defaultZone
    }

    public var effectiveDefaultZone: String? {
        if let explicit = defaultZone, !explicit.isEmpty {
            return explicit
        }
        return zones.first
    }
}

/// Zone names with the networks that have them, and the order of `GetZoneList`. Upper and lower case letters are
/// equal (*Inside AppleTalk, 2nd Ed.*, App. D, Table D-2), so a zone is known by its normalized name.
private struct ZoneIndex: Sendable {
    struct Zone {
        /// Each network, by the start of its range, with its own spelling of the name.
        var spellings: [UInt16: String]
        /// The network whose spelling is shown.
        var first: UInt16
    }

    private var zones: [[UInt8]: Zone] = [:]
    /// The keys of `zones`, sorted.
    private var order: [[UInt8]] = []

    /// The names that `isIncluded` lets through, in order.
    func sorted(where isIncluded: (Zone) -> Bool) -> [String] {
        order.compactMap { key in
            zones[key].flatMap { isIncluded($0) ? $0.spellings[$0.first] : nil }
        }
    }

    func networks(in name: String) -> [UInt16] {
        zones[AppleTalkNameCodec.normalizedBytes(name)].map { Array($0.spellings.keys) } ?? []
    }

    mutating func add(_ names: [String], of network: UInt16) {
        for name in names {
            let key = AppleTalkNameCodec.normalizedBytes(name)
            guard zones[key] == nil else {
                zones[key]?.spellings[network] = name
                if let first = zones[key]?.first, network < first { zones[key]?.first = network }
                continue
            }
            zones[key] = Zone(spellings: [network: name], first: network)
            order.insert(key, at: position(of: key))
        }
    }

    mutating func remove(_ names: [String], of network: UInt16) {
        for name in names {
            let key = AppleTalkNameCodec.normalizedBytes(name)
            zones[key]?.spellings[network] = nil
            guard let zone = zones[key] else { continue }
            if zone.spellings.isEmpty {
                zones[key] = nil
                order.remove(at: position(of: key))
            } else if zone.first == network, let next = zone.spellings.keys.min() {
                zones[key]?.first = next
            }
        }
    }

    /// Where `key` is, or belongs, in `order`.
    private func position(of key: [UInt8]) -> Int {
        var (low, high) = (0, order.count)
        while low < high {
            let middle = (low + high) / 2
            if order[middle].lexicographicallyPrecedes(key) { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

/// The zones of every network that a router knows, as a value without I/O.
///
/// It does this:
/// - Complete vs incomplete zone list tracking (never answers ZIP/NBP from incomplete entries)
/// - `ZIP Reply (0x02)` and multi-packet `ZIP Extended Reply (0x08)` reassembly
/// - `GetNetInfo` validation, flag computation (`ZoneInvalid`, `UseBroadcast`, `OnlyOneZone`),
///   and Phase 2 ELAP zone multicast address calculation
/// - Paginated ATP `GetMyZone`, `GetZoneList`, and `GetLocalZones` responses (<= 578 bytes)
public struct ZoneInformationTable: Sendable {
    private var entriesByStart: [UInt16: ZITEntry] = [:]
    /// The zones of the complete entries, kept up to date with each change. A peer can offer thousands of zones,
    /// so a request must not go through all of them.
    private var index = ZoneIndex()
    /// Whether `index` also has networks that this table leaves out. See ``restricted(to:)``.
    private var isRestricted = false

    public init() {}

    public var allEntries: [ZITEntry] {
        entriesByStart.values.sorted { $0.networkRange.start < $1.networkRange.start }
    }

    public func entry(for range: AppleTalkNetworkRange) -> ZITEntry? {
        entriesByStart[range.start]
    }

    public func entry(forNetworkStart start: UInt16) -> ZITEntry? {
        entriesByStart[start]
    }

    /// The table with only the networks that start at one of `networkStarts`.
    public func restricted(to networkStarts: Set<UInt16>) -> ZoneInformationTable {
        var result = self
        result.entriesByStart = entriesByStart.filter { networkStarts.contains($0.key) }
        result.isRestricted = true
        return result
    }

    /// Install a complete zone list (e.g. from a seeded local port or AURP `ZI-Rsp`).
    ///
    /// Names are kept exactly as given: a space at the start or end belongs to a zone name, and
    /// other routers compare with it (*Inside AppleTalk, 2nd Ed.*, Ch. 8). Names from the user's
    /// settings are cleaned before, in ``RouterPortConfig/seedZones``.
    public mutating func setCompleteZones(
        for range: AppleTalkNetworkRange,
        zones: [String],
        defaultZone: String? = nil
    ) {
        var deduped: [String] = []
        var seen = Set<[UInt8]>()
        for z in zones {
            guard !z.isEmpty else { continue }
            let key = AppleTalkNameCodec.normalizedBytes(z)
            if seen.insert(key).inserted {
                deduped.append(z)
            }
        }
        let resolvedDefault: String?
        if let def = defaultZone,
           deduped.contains(where: { AppleTalkNameCodec.equalsCaseInsensitive($0, def) }) {
            resolvedDefault = def
        } else {
            resolvedDefault = deduped.first
        }
        store(ZITEntry(
            networkRange: range,
            zones: deduped,
            isComplete: !deduped.isEmpty,
            expectedZoneCount: deduped.count,
            defaultZone: resolvedDefault
        ))
    }

    /// Puts `entry` in the table and in the index, in place of the one for the same network.
    private mutating func store(_ entry: ZITEntry) {
        let start = entry.networkRange.start
        let indexed = entriesByStart[start].flatMap { $0.isComplete ? $0.zones : nil } ?? []
        let zones = entry.isComplete ? entry.zones : []
        if indexed != zones {
            index.remove(indexed, of: start)
            index.add(zones, of: start)
        }
        entriesByStart[start] = entry
    }

    /// Update just the default zone for a network (e.g. learned via `GetNetInfoReply` on a non-seed port).
    public mutating func setDefaultZone(_ zone: String, for range: AppleTalkNetworkRange) {
        guard var entry = entriesByStart[range.start] else {
            entriesByStart[range.start] = ZITEntry(
                networkRange: range,
                zones: [],
                isComplete: false,
                defaultZone: zone
            )
            return
        }
        entry.defaultZone = zone
        entriesByStart[range.start] = entry
    }

    /// Ensure a ZIT placeholder exists for a newly learned RTMP network so ZIP Query can populate it.
    public mutating func ensureNetwork(_ range: AppleTalkNetworkRange) {
        if entriesByStart[range.start] == nil {
            entriesByStart[range.start] = ZITEntry(networkRange: range, zones: [], isComplete: false)
        }
    }

    /// Remove the ZIT entry for a network deleted from RTMP.
    public mutating func removeNetwork(_ range: AppleTalkNetworkRange) {
        guard let entry = entriesByStart.removeValue(forKey: range.start), entry.isComplete else { return }
        index.remove(entry.zones, of: range.start)
    }

    /// Network start numbers whose zone lists are currently NIL or incomplete and need ZIP Queries.
    public func incompleteNetworks() -> [UInt16] {
        entriesByStart.values
            .filter { !$0.isComplete }
            .map(\.networkRange.start)
            .sorted()
    }

    /// Ingest a received `ZIP Reply (0x02)` or `ZIP Extended Reply (0x08)` packet.
    public mutating func ingestZIPReply(
        isExtended: Bool,
        countField: UInt8,
        entries: [(network: UInt16, zone: String)]
    ) {
        guard !entries.isEmpty else { return }

        if isExtended {
            // Extended Reply carries tuples for one network; countField is total zone count across all packets.
            let targetNet = entries[0].network
            guard var entry = entriesByStart[targetNet] else { return }
            var seen = Set(entry.zones.map { AppleTalkNameCodec.normalizedBytes($0) })
            for pair in entries where pair.network == targetNet {
                let key = AppleTalkNameCodec.normalizedBytes(pair.zone)
                if seen.insert(key).inserted {
                    entry.zones.append(pair.zone)
                }
            }
            let expected = max(1, Int(countField))
            entry.expectedZoneCount = expected
            if entry.zones.count >= expected {
                entry.isComplete = true
                if entry.defaultZone == nil {
                    entry.defaultZone = entry.zones.first
                }
            }
            store(entry)
        } else {
            // Regular ZIP Reply: each network appearing in the packet has its entire zone list included.
            var grouped: [UInt16: [String]] = [:]
            for pair in entries {
                grouped[pair.network, default: []].append(pair.zone)
            }
            for (net, zones) in grouped {
                guard let existing = entriesByStart[net] else { continue }
                setCompleteZones(
                    for: existing.networkRange,
                    zones: zones,
                    defaultZone: existing.defaultZone
                )
            }
        }
    }

    /// Unique sorted list of all zones across complete ZIT entries (for `GetZoneList`).
    public func allZones() -> [String] {
        index.sorted { zone in
            !isRestricted || zone.spellings.keys.contains { entriesByStart[$0] != nil }
        }
    }

    /// Local zones for a specific network range (for `GetLocalZones` / `GetMyZone`).
    public func localZones(for range: AppleTalkNetworkRange) -> [String] {
        guard let entry = entriesByStart[range.start], entry.isComplete else { return [] }
        return entry.zones
    }

    /// All networks whose **complete** ZIT zone list contains `zone` (case-insensitive Table D-2).
    public func networks(inZone zone: String) -> [AppleTalkNetworkRange] {
        index.networks(in: zone).compactMap { entriesByStart[$0]?.networkRange }.sorted { $0.start < $1.start }
    }

    /// Complete `(network, zones)` pairs answering a `ZIP Query` for `requestedNetworks`.
    ///
    /// Incomplete or unknown networks are omitted per *Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-6.
    /// When `singleZoneOnly` is `true` (answering a Phase 1 / non-extended port or Phase 1
    /// EtherTalk frame), each network returns at most one zone (its effective default zone)
    /// per Ch. 8 p. 8-4 non-extended single-zone rules.
    ///
    /// - Parameter maxBytes: Leaves out the networks whose zones would make the answer, with the cost of its packets, longer.
    public func answerZIPQuery(
        for requestedNetworks: [UInt16],
        singleZoneOnly: Bool = false,
        maxBytes: Int = .max
    ) -> [(network: UInt16, zones: [String])] {
        var bytes = 0
        var pairs: [(UInt16, [String])] = []
        var seenNets = Set<UInt16>()
        for net in requestedNetworks where seenNets.insert(net).inserted {
            if let entry = entriesByStart[net], entry.isComplete, !entry.zones.isEmpty {
                // Network number and length byte before each name (Ch. 8, Fig. 8-2), and what each packet costs
                // besides: a part of a network's zones would be of no use to the router that asked.
                let tuples = entry.zones.reduce(0) { $0 + $1.utf8.count + 3 }
                let leastFilled = ZIPConstants.maxDDPPayload - 2 - (3 + 32)
                bytes += tuples + (tuples / leastFilled + 1) * (2 + Int(AppleTalkRouter.AnswerAllowance.packetBytes))
                guard bytes <= maxBytes else { break }
                if singleZoneOnly {
                    if let single = entry.effectiveDefaultZone {
                        pairs.append((net, [single]))
                    }
                } else {
                    pairs.append((net, entry.zones))
                }
            }
        }
        return pairs
    }

    /// Build a ZIP `GetNetInfo` Reply (`0x06`) for a port's network range (Inside AppleTalk Ch. 8 p. 8-16..8-18).
    public func buildGetNetInfoReply(
        for range: AppleTalkNetworkRange,
        requestedZone: String,
        supportsMulticast: Bool
    ) -> Data? {
        guard let entry = entriesByStart[range.start], entry.isComplete,
              let defaultZone = entry.effectiveDefaultZone else {
            return nil
        }

        let matchedZone: String? = requestedZone.isEmpty
            ? nil
            : entry.zones.first { AppleTalkNameCodec.equalsCaseInsensitive($0, requestedZone) }
        let zoneInvalid = (matchedZone == nil)

        var flags: UInt8 = 0
        if zoneInvalid {
            flags |= ZIPConstants.flagZoneInvalid
        }
        if !supportsMulticast {
            flags |= ZIPConstants.flagUseBroadcast
        }
        if entry.zones.count == 1 {
            flags |= ZIPConstants.flagOnlyOneZone
        }

        let effectiveZone = matchedZone ?? defaultZone
        let mcastAddress = supportsMulticast ? ZIPZoneMulticast.ethernetAddress(for: effectiveZone) : []

        return ZIPBuilder.getNetInfoReply(
            flags: flags,
            networkRange: range,
            requestedZoneName: requestedZone,
            multicastAddress: mcastAddress,
            defaultZoneName: zoneInvalid ? defaultZone : nil
        )
    }

    /// Build an ATP `TResp+EOM` reply for `GetMyZone (7)`, `GetZoneList (8)`, or `GetLocalZones (9)`
    /// (Inside AppleTalk Ch. 8 pp. 8-7..8-8), obeying the 578-byte ATP data limit.
    public func buildATPZoneReply(
        function: UInt8,
        transactionID: UInt16,
        startIndex: UInt16,
        portRange: AppleTalkNetworkRange?,
        isExtendedPort: Bool
    ) -> Data? {
        switch function {
        case ZIPConstants.atpGetMyZone:
            guard let portRange,
                  let entry = entriesByStart[portRange.start],
                  entry.isComplete,
                  let myZone = entry.effectiveDefaultZone else {
                return ZIPBuilder.atpQueryReplyPacket(transactionID: transactionID, isLastPacket: false, zones: [])
            }
            // GetMyZone uses lastFlag = 0, count = 1 per Inside AppleTalk Ch. 8 p. 8-7
            return ZIPBuilder.atpQueryReplyPacket(transactionID: transactionID, isLastPacket: false, zones: [myZone])

        case ZIPConstants.atpGetZoneList:
            return paginateATPZones(allZones(), transactionID: transactionID, startIndex: startIndex)

        case ZIPConstants.atpGetLocalZones:
            guard let portRange else { return nil }
            let local = localZones(for: portRange)
            if !isExtendedPort {
                // Non-extended port: GetLocalZones behaves like GetMyZone (1 zone, lastFlag = 1; Ch. 8 p. 8-8)
                let defaultZone = entriesByStart[portRange.start]?.effectiveDefaultZone ?? local.first
                let single = defaultZone.map { [$0] } ?? []
                return ZIPBuilder.atpQueryReplyPacket(transactionID: transactionID, isLastPacket: true, zones: single)
            }
            return paginateATPZones(local, transactionID: transactionID, startIndex: startIndex)

        default:
            return nil
        }
    }

    private func paginateATPZones(_ list: [String], transactionID: UInt16, startIndex: UInt16) -> Data {
        let zeroBasedStart = max(0, Int(startIndex) - 1)
        guard zeroBasedStart < list.count else {
            return ZIPBuilder.atpQueryReplyPacket(transactionID: transactionID, isLastPacket: true, zones: [])
        }

        var page: [String] = []
        var usedBytes = 0
        var idx = zeroBasedStart
        while idx < list.count {
            let zone = list[idx]
            let encodedLen = 1 + AppleTalkNameCodec.encode(zone).count
            if usedBytes + encodedLen > ZIPConstants.maxATPDataPayload {
                break
            }
            page.append(zone)
            usedBytes += encodedLen
            idx += 1
        }
        let isLast = (idx >= list.count)
        return ZIPBuilder.atpQueryReplyPacket(transactionID: transactionID, isLastPacket: isLast, zones: page)
    }
}
