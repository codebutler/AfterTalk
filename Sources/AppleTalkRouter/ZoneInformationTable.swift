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

/// Pure-value Phase 2 Zone Information Table (ZIT) implementing:
/// - Complete vs incomplete zone list tracking (never answers ZIP/NBP from incomplete entries)
/// - `ZIP Reply (0x02)` and multi-packet `ZIP Extended Reply (0x08)` reassembly
/// - `GetNetInfo` validation, flag computation (`ZoneInvalid`, `UseBroadcast`, `OnlyOneZone`),
///   and Phase 2 ELAP zone multicast address calculation
/// - Paginated ATP `GetMyZone`, `GetZoneList`, and `GetLocalZones` responses (<= 578 bytes)
public struct ZoneInformationTable: Sendable {
    private var entriesByStart: [UInt16: ZITEntry] = [:]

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
        entriesByStart[range.start] = ZITEntry(
            networkRange: range,
            zones: deduped,
            isComplete: !deduped.isEmpty,
            expectedZoneCount: deduped.count,
            defaultZone: resolvedDefault
        )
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
        entriesByStart.removeValue(forKey: range.start)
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
            entriesByStart[targetNet] = entry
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
        var seen = Set<[UInt8]>()
        var result: [String] = []
        for entry in allEntries where entry.isComplete {
            for zone in entry.zones {
                let key = AppleTalkNameCodec.normalizedBytes(zone)
                if seen.insert(key).inserted {
                    result.append(zone)
                }
            }
        }
        return result.sorted { $0.lowercased() < $1.lowercased() }
    }

    /// Local zones for a specific network range (for `GetLocalZones` / `GetMyZone`).
    public func localZones(for range: AppleTalkNetworkRange) -> [String] {
        guard let entry = entriesByStart[range.start], entry.isComplete else { return [] }
        return entry.zones
    }

    /// All networks whose **complete** ZIT zone list contains `zone` (case-insensitive Table D-2).
    public func networks(inZone zone: String) -> [AppleTalkNetworkRange] {
        allEntries
            .filter { entry in
                entry.isComplete && entry.zones.contains { AppleTalkNameCodec.equalsCaseInsensitive($0, zone) }
            }
            .map(\.networkRange)
    }

    /// Complete `(network, zones)` pairs answering a `ZIP Query` for `requestedNetworks`.
    ///
    /// Incomplete or unknown networks are omitted per *Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-6.
    /// When `singleZoneOnly` is `true` (answering a Phase 1 / non-extended port or Phase 1
    /// EtherTalk frame), each network returns at most one zone (its effective default zone)
    /// per Ch. 8 p. 8-4 non-extended single-zone rules.
    public func answerZIPQuery(
        for requestedNetworks: [UInt16],
        singleZoneOnly: Bool = false
    ) -> [(network: UInt16, zones: [String])] {
        var pairs: [(UInt16, [String])] = []
        var seenNets = Set<UInt16>()
        for net in requestedNetworks where seenNets.insert(net).inserted {
            if let entry = entriesByStart[net], entry.isComplete, !entry.zones.isEmpty {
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
