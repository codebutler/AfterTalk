// AppleTalkRouting.swift
// AppleTalkCore
//
// AppleTalk Phase 2 Router & Zone Discovery:
// - RTMP (Inside AppleTalk 2nd Ed., Ch. 5): RTMP Request/Data/Response parsing & building
// - ZIP  (Inside AppleTalk 2nd Ed., Ch. 8): Extended GetNetInfo + ATP GetMyZone / GetZoneList / GetLocalZones
// - ELAP zone multicast address hashing (Inside AppleTalk 2nd Ed., Ch. 3 & Ch. 8)
// - High-level router & zone list discovery over any AppleTalkDatagramIO

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

// MARK: - MacRoman Name Codec & Appendix D Table D-2 Matching

/// Byte-exact AppleTalk name encoding (MacRoman) and case-insensitive matching
/// per *Inside AppleTalk, Second Edition* Appendix D, Table D-2 (p. D-3) and Ch. 7 (pp. 7-13, 7-17).
public enum AppleTalkNameCodec {
    /// MacRoman byte for the NBP partial-match wildcard `≈` (U+2248).
    public static let partialWildcardByte: UInt8 = 0xC5

    /// Encode an AppleTalk object, type, or zone string to MacRoman wire bytes (max 32 bytes).
    public static func encode(_ string: String, maxBytes: Int = NBPConstants.maxNameLength) -> [UInt8] {
        if let macRoman = MacRomanCodec.encode(string) {
            return Array(macRoman.prefix(maxBytes))
        }
        return Array(string.utf8.prefix(maxBytes))
    }

    /// Whether `string` is a valid NBP name field: 1 to 32 bytes as ``encode(_:maxBytes:)`` puts
    /// them on the wire (Inside AppleTalk Ch. 7 p. 7-15), whatever its length in UTF-8.
    public static func fitsNameField(_ string: String) -> Bool {
        (1...NBPConstants.maxNameLength).contains(encode(string, maxBytes: .max).count)
    }

    /// Decode MacRoman wire bytes into a Swift `String`.
    public static func decode<C: Collection>(_ bytes: C) -> String where C.Element == UInt8 {
        let data = Data(bytes)
        return MacRomanCodec.decode(data) ?? String(decoding: data, as: UTF8.self)
    }

    /// Uppercase one MacRoman byte per *Inside AppleTalk* Appendix D, Table D-2
    /// (case-insensitive, diacritical-sensitive).
    public static func uppercaseTableD2(_ byte: UInt8) -> UInt8 {
        if byte >= 0x61 && byte <= 0x7A {
            return byte - 0x20
        }
        switch byte {
        case 0x88: return 0xCB // à -> À
        case 0x8A: return 0x80 // ä -> Ä
        case 0x8B: return 0xCC // ã -> Ã
        case 0x8C: return 0x81 // å -> Å
        case 0x8D: return 0x82 // ç -> Ç
        case 0x8E: return 0x83 // é -> É
        case 0x96: return 0x84 // ñ -> Ñ
        case 0x9A: return 0x85 // ö -> Ö
        case 0x9B: return 0xCD // õ -> Õ
        case 0x9F: return 0x86 // ü -> Ü
        case 0xBE: return 0xAE // æ -> Æ
        case 0xBF: return 0xAF // ø -> Ø
        case 0xCF: return 0xCE // œ -> Œ
        default: return byte
        }
    }

    /// Normalized Table D-2 uppercase MacRoman bytes for comparison or hashing.
    public static func normalizedBytes(_ string: String, maxBytes: Int = NBPConstants.maxNameLength) -> [UInt8] {
        encode(string, maxBytes: maxBytes).map(uppercaseTableD2)
    }

    /// Case-insensitive, diacritical-sensitive AppleTalk name equality (Table D-2).
    public static func equalsCaseInsensitive(_ a: String, _ b: String) -> Bool {
        normalizedBytes(a) == normalizedBytes(b)
    }

    /// Match an NBP object or type field against a lookup pattern.
    /// Supports `=` (any), single `≈` (MacRoman 0xC5, 0+ chars anywhere), and Table D-2 case folding.
    public static func matchesNBPField(pattern: String, value: String) -> Bool {
        if pattern == "=" { return true }
        let pBytes = normalizedBytes(pattern)
        let vBytes = normalizedBytes(value)
        if let wildcardIdx = pBytes.firstIndex(of: partialWildcardByte) {
            let prefix = pBytes[..<wildcardIdx]
            let suffix = pBytes[(wildcardIdx + 1)...]
            guard vBytes.count >= prefix.count + suffix.count else { return false }
            return vBytes.starts(with: prefix) && vBytes.suffix(suffix.count).elementsEqual(suffix)
        }
        return pBytes == vBytes
    }

    /// Match an incoming NBP lookup's zone against a locally registered entity's zone.
    /// Per *Inside AppleTalk* Ch. 7 p. 7-17 & Ch. 8 p. 8-10:
    /// - Empty zone (`""`) is equivalent to `"*"`.
    /// - When no router/zone is known (`localZone == nil`), only `"*"` (or `""`) matches.
    /// - When `localZone` is known, `"*"` matches, and an entity registered with `"*"` belongs to `localZone`.
    public static func matchesNBPZone(pattern: String, entityZone: String, localZone: String?) -> Bool {
        let normalizedPattern = pattern.isEmpty ? "*" : pattern
        if normalizedPattern == "*" {
            return true
        }
        guard let localZone, !localZone.isEmpty else {
            return false
        }
        let effectiveEntityZone = (entityZone.isEmpty || entityZone == "*") ? localZone : entityZone
        return equalsCaseInsensitive(normalizedPattern, effectiveEntityZone)
    }
}

// MARK: - Network Range & Router State

/// An AppleTalk extended network number range (`start...end`).
/// On non-extended Phase 1 networks, `start == end == routerNet`.
public struct AppleTalkNetworkRange: Equatable, Hashable, Codable, Sendable {
    public let start: UInt16
    public let end: UInt16

    public init(start: UInt16, end: UInt16) {
        self.start = min(start, end)
        self.end = max(start, end)
    }

    public func contains(_ network: UInt16) -> Bool {
        network >= start && network <= end
    }
}

/// Discovered local AppleTalk router (`A-ROUTER`) and cable configuration.
public struct AppleTalkRouterInfo: Equatable, Sendable {
    /// `A-ROUTER` DDP address (`socket` is 0; callers supply `nisSocket`, `zisSocket`, etc.).
    public let address: AppleTalkAddress
    /// Local cable's network range (`THIS-NET-RANGE`).
    public let networkRange: AppleTalkNetworkRange
    /// True if learned from an extended (Phase 2) router; false for Phase 1 / non-extended.
    public let isExtended: Bool
    /// The node's local/default zone name (`ThisZone`), if learned via ZIP.
    public let defaultZone: String?
    /// Zone multicast Ethernet address (if returned by `GetNetInfo` and multicast is enabled).
    public let multicastAddress: [UInt8]?
    /// True when `GetNetInfo` indicated only one zone exists on this cable (`OnlyOneZone` flag).
    public let onlyOneZone: Bool
    /// True when `GetNetInfo` indicated broadcast should be used instead of multicast (`UseBroadcast` flag).
    public let useBroadcast: Bool

    public init(
        address: AppleTalkAddress,
        networkRange: AppleTalkNetworkRange,
        isExtended: Bool = true,
        defaultZone: String? = nil,
        multicastAddress: [UInt8]? = nil,
        onlyOneZone: Bool = false,
        useBroadcast: Bool = false
    ) {
        self.address = AppleTalkAddress(network: address.network, node: address.node, socket: 0)
        self.networkRange = networkRange
        self.isExtended = isExtended
        self.defaultZone = defaultZone
        self.multicastAddress = multicastAddress
        self.onlyOneZone = onlyOneZone
        self.useBroadcast = useBroadcast
    }

    /// Resolve the zone name to place inside an NBP `BrRq` packet.
    /// Inside AppleTalk Ch. 7, p. 7-11: on extended networks, `*` or empty MUST be replaced
    /// with the node's actual learned zone (`ThisZone`) before sending `BrRq` to `A-ROUTER`.
    public func effectiveNBPZone(for requestedZone: String) -> String {
        if requestedZone == "*" || requestedZone.isEmpty {
            if isExtended, let defaultZone, !defaultZone.isEmpty {
                return defaultZone
            }
            return "*"
        }
        return requestedZone
    }
}

// MARK: - RTMP (Inside AppleTalk Ch. 5)

/// Socket, DDP types and function codes of the Routing Table Maintenance Protocol (*Inside AppleTalk, 2nd
/// Ed.*, Ch. 5).
public enum RTMPConstants {
    public static let socket: UInt8 = 1
    public static let dataProtocolType: UInt8 = 1
    public static let requestProtocolType: UInt8 = 5
    public static let requestFunction: UInt8 = 0x01
    public static let routeDataRequestSplitHorizon: UInt8 = 0x02
    public static let routeDataRequestNoSplitHorizon: UInt8 = 0x03
    public static let version: UInt8 = 0x82
    public static let maxDistance: UInt8 = 15
    public static let badDistance: UInt8 = 31
    public static let maxDDPPayload = 586
    /// Standard RTMP aging interval (~50s; routers broadcast every 10s).
    public static let agingTimeout: TimeInterval = 50.0
}

/// A single routing tuple inside an RTMP Data packet (extended 6-byte or non-extended 3-byte).
public struct RTMPRouteTuple: Equatable, Hashable, Sendable {
    public let networkRange: AppleTalkNetworkRange
    public let distance: UInt8
    public let isExtended: Bool

    public init(networkRange: AppleTalkNetworkRange, distance: UInt8, isExtended: Bool) {
        self.networkRange = networkRange
        self.distance = distance & 0x7F
        self.isExtended = isExtended
    }

    public var encodedSize: Int { isExtended ? 6 : 3 }

    public func encode() -> Data {
        var data = Data(capacity: encodedSize)
        data.append(UInt8((networkRange.start >> 8) & 0xFF))
        data.append(UInt8(networkRange.start & 0xFF))
        if isExtended {
            data.append(0x80 | (distance & 0x7F))
            data.append(UInt8((networkRange.end >> 8) & 0xFF))
            data.append(UInt8(networkRange.end & 0xFF))
            data.append(RTMPConstants.version)
        } else {
            data.append(distance & 0x7F)
        }
        return data
    }
}

/// Parsed RTMP Data packet header plus all routing tuples.
public struct RTMPDataPacket: Equatable, Sendable {
    public let header: RTMPDataHeader
    public let tuples: [RTMPRouteTuple]

    public init(header: RTMPDataHeader, tuples: [RTMPRouteTuple]) {
        self.header = header
        self.tuples = tuples
    }
}

/// Parsed header of an RTMP Data or RTMP Response packet (`DDP type = 1`).
public struct RTMPDataHeader: Equatable, Sendable {
    public let routerNet: UInt16
    public let routerNode: UInt8
    public let isExtended: Bool
    public let networkRange: AppleTalkNetworkRange

    public var routerAddress: AppleTalkAddress {
        AppleTalkAddress(network: routerNet, node: routerNode, socket: 0)
    }

    public init(routerNet: UInt16, routerNode: UInt8, isExtended: Bool, networkRange: AppleTalkNetworkRange) {
        self.routerNet = routerNet
        self.routerNode = routerNode
        self.isExtended = isExtended
        self.networkRange = networkRange
    }
}

/// Builds RTMP Request, Response, Data and Route Data Request packets (*Inside AppleTalk, 2nd Ed.*, Ch.
/// 5).
public enum RTMPBuilder {
    /// 1-byte RTMP Request (`0x01`), sent via DDP type 5 to `(0, 0xFF, socket 1)`
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 5 p. 5-16).
    public static func requestPacket() -> Data {
        Data([RTMPConstants.requestFunction])
    }

    /// 1-byte RTMP Route Data Request (`0x02` with split horizon or `0x03` without split
    /// horizon), sent via DDP type 5 to `(0, 0xFF, socket 1)`.
    ///
    /// Verified in `Apple Internet Router 3.0.1` (`CODE 2` `actChkNet` `0x1086..0x1112` &
    /// `SENDRDR` `0x3a46`), which broadcasts `[0x02]` during non-seed/soft-seed port startup
    /// so the router populates full remote routes immediately instead of waiting up to 10 s
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 5 pp. 5-16–5-17).
    public static func routeDataRequestPacket(splitHorizon: Bool = true) -> Data {
        Data([splitHorizon ? RTMPConstants.routeDataRequestSplitHorizon : RTMPConstants.routeDataRequestNoSplitHorizon])
    }

    /// Build an extended RTMP Response / Data header (10 bytes, `DDP type = 1`) — primarily for testing.
    public static func extendedResponsePacket(
        routerNet: UInt16,
        routerNode: UInt8,
        rangeStart: UInt16,
        rangeEnd: UInt16
    ) -> Data {
        var data = Data()
        data.append(UInt8((routerNet >> 8) & 0xFF))
        data.append(UInt8(routerNet & 0xFF))
        data.append(0x08) // 8-bit node ID
        data.append(routerNode)
        data.append(UInt8((rangeStart >> 8) & 0xFF))
        data.append(UInt8(rangeStart & 0xFF))
        data.append(0x80) // Extended range flag | distance 0
        data.append(UInt8((rangeEnd >> 8) & 0xFF))
        data.append(UInt8(rangeEnd & 0xFF))
        data.append(RTMPConstants.version)
        return data
    }
    /// Build a non-extended 4-byte RTMP Response (`DDP type = 1`).
    public static func nonExtendedResponsePacket(routerNet: UInt16, routerNode: UInt8) -> Data {
        Data([
            UInt8((routerNet >> 8) & 0xFF),
            UInt8(routerNet & 0xFF),
            0x08,
            routerNode,
        ])
    }

    /// Build one or more non-extended Phase 1 RTMP Data packets (`DDP type = 1`, each `<= 586` bytes),
    /// emitting strictly the 7-byte non-extended header (`[routerNet:2][0x08][routerNode:1][0x00][0x00][0x82]`)
    /// followed by 3-byte non-extended tuples (`[net:2][dist:1]`, bit 7 = `0`, never extended `0x80` ranges).
    ///
    /// Per *Inside AppleTalk, Second Edition*, Chapter 5 Fig. 5-5 (pp. 5-14–5-16) and AppleTalk
    /// Phase 1 ↔ Phase 2 Transition Router rules, any multi-network extended range (`start != end`)
    /// is suppressed and single-network routes (`start == end`) are projected to 3-byte non-extended tuples.
    public static func phase1DataPackets(
        routerNet: UInt16,
        routerNode: UInt8,
        tuples: [RTMPRouteTuple]
    ) -> [Data] {
        let nonExtendedTuples = tuples.compactMap { tuple -> RTMPRouteTuple? in
            // Phase 1 routers cannot represent multi-network extended ranges (`start != end`).
            guard tuple.networkRange.start == tuple.networkRange.end else { return nil }
            return RTMPRouteTuple(
                networkRange: tuple.networkRange,
                distance: tuple.distance,
                isExtended: false
            )
        }
        return dataPackets(
            routerNet: routerNet,
            routerNode: routerNode,
            portRange: AppleTalkNetworkRange(start: routerNet, end: routerNet),
            isExtended: false,
            tuples: nonExtendedTuples
        )
    }

    /// Build one or more RTMP Data packets (`DDP type = 1`, each <= 586 bytes),
    /// never splitting a tuple across packet boundaries (Inside AppleTalk Ch. 5).
    public static func dataPackets(
        routerNet: UInt16,
        routerNode: UInt8,
        portRange: AppleTalkNetworkRange,
        isExtended: Bool,
        tuples: [RTMPRouteTuple]
    ) -> [Data] {
        func makeHeader() -> Data {
            if isExtended {
                return extendedResponsePacket(
                    routerNet: routerNet,
                    routerNode: routerNode,
                    rangeStart: portRange.start,
                    rangeEnd: portRange.end
                )
            } else {
                var data = nonExtendedResponsePacket(routerNet: routerNet, routerNode: routerNode)
                data.append(contentsOf: [0x00, 0x00, RTMPConstants.version])
                return data
            }
        }

        if tuples.isEmpty {
            return [makeHeader()]
        }

        var packets: [Data] = []
        var current = makeHeader()
        for tuple in tuples {
            let encoded = tuple.encode()
            if current.count + encoded.count > RTMPConstants.maxDDPPayload {
                packets.append(current)
                current = makeHeader()
            }
            current.append(encoded)
        }
        packets.append(current)
        return packets
    }
}

/// Reads RTMP packets. Returns `nil` for a packet that is too short or malformed (*Inside AppleTalk, 2nd
/// Ed.*, Ch. 5).
public enum RTMPParser {
    /// Parse an RTMP Data packet (`DDP type = 1`), returning the header and all routing tuples.
    public static func parseDataPacket(_ data: Data) -> RTMPDataPacket? {
        guard let header = parseData(data) else { return nil }
        let base = data.startIndex
        var offset: Int
        if header.isExtended {
            // 4-byte router ID header + 6-byte port range tuple already parsed into `header`.
            offset = base + 10
        } else if data.count >= 7 && data[base + 4] == 0x00 && data[base + 5] == 0x00 && data[base + 6] == RTMPConstants.version {
            offset = base + 7
        } else {
            return RTMPDataPacket(header: header, tuples: [])
        }

        var tuples: [RTMPRouteTuple] = []
        while offset + 3 <= data.endIndex {
            let netStart = (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
            let flagsAndDist = data[offset + 2]
            let isExt = (flagsAndDist & 0x80) != 0
            let dist = flagsAndDist & 0x7F
            if isExt {
                guard offset + 6 <= data.endIndex else { break }
                let netEnd = (UInt16(data[offset + 3]) << 8) | UInt16(data[offset + 4])
                offset += 6
                if netStart != 0 && netEnd >= netStart {
                    tuples.append(RTMPRouteTuple(
                        networkRange: AppleTalkNetworkRange(start: netStart, end: netEnd),
                        distance: dist,
                        isExtended: true
                    ))
                }
            } else {
                offset += 3
                if netStart != 0 {
                    tuples.append(RTMPRouteTuple(
                        networkRange: AppleTalkNetworkRange(start: netStart, end: netStart),
                        distance: dist,
                        isExtended: false
                    ))
                }
            }
        }
        return RTMPDataPacket(header: header, tuples: tuples)
    }
    /// Parse an RTMP Data or RTMP Response packet (`DDP type = 1`).
    /// Supports both Phase 2 extended (first tuple at bytes 4..9 with range flag `0x80` and version `0x82`)
    /// and Phase 1 non-extended (bytes 4..6 == `0x00, 0x00, 0x82`, or 4-byte non-extended RTMP Response).
    public static func parseData(_ data: Data) -> RTMPDataHeader? {
        guard data.count >= 4 else { return nil }
        let base = data.startIndex
        let routerNet = (UInt16(data[base]) << 8) | UInt16(data[base + 1])
        let idLenBits = data[base + 2]
        guard idLenBits == 0x08 else { return nil } // AppleTalk 8-bit node IDs
        let routerNode = data[base + 3]
        guard routerNode != 0 && routerNode != 0xFF else { return nil }

        // Extended network RTMP Data / Response: 6-byte first tuple at bytes 4..9
        if data.count >= 10 {
            let firstNet = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
            let flagsAndDist = data[base + 6]
            let rangeEnd = (UInt16(data[base + 7]) << 8) | UInt16(data[base + 8])
            let version = data[base + 9]

            // Non-extended RTMP Data begins with 0x00, 0x00, 0x82 at offsets 4..6
            if firstNet == 0 && flagsAndDist == RTMPConstants.version {
                return RTMPDataHeader(
                    routerNet: routerNet,
                    routerNode: routerNode,
                    isExtended: false,
                    networkRange: AppleTalkNetworkRange(start: routerNet, end: routerNet)
                )
            }

            if (flagsAndDist & 0x80) != 0 && version == RTMPConstants.version && firstNet != 0 && rangeEnd >= firstNet {
                return RTMPDataHeader(
                    routerNet: routerNet,
                    routerNode: routerNode,
                    isExtended: true,
                    networkRange: AppleTalkNetworkRange(start: firstNet, end: rangeEnd)
                )
            }
        }

        // Non-extended RTMP Data (7 bytes minimum: header + 0x00 0x00 0x82)
        if data.count >= 7 && data[base + 4] == 0x00 && data[base + 5] == 0x00 && data[base + 6] == RTMPConstants.version {
            return RTMPDataHeader(
                routerNet: routerNet,
                routerNode: routerNode,
                isExtended: false,
                networkRange: AppleTalkNetworkRange(start: routerNet, end: routerNet)
            )
        }

        // Non-extended RTMP Response (exact 4 bytes: routerNet, 0x08, routerNode)
        if data.count == 4 && routerNet != 0 {
            return RTMPDataHeader(
                routerNet: routerNet,
                routerNode: routerNode,
                isExtended: false,
                networkRange: AppleTalkNetworkRange(start: routerNet, end: routerNet)
            )
        }

        return nil
    }
}

// MARK: - ZIP (Inside AppleTalk Ch. 8)

/// Socket, DDP type and function codes of the Zone Information Protocol, over DDP and over ATP (*Inside
/// AppleTalk, 2nd Ed.*, Ch. 8).
public enum ZIPConstants {
    public static let socket: UInt8 = 6
    public static let ddpProtocolType: UInt8 = 6

    // DDP-based ZIP functions (DDP type 6, socket 6)
    public static let query: UInt8 = 1
    public static let reply: UInt8 = 2
    public static let getNetInfoRequest: UInt8 = 5
    public static let getNetInfoReply: UInt8 = 6
    public static let notify: UInt8 = 7
    public static let extendedReply: UInt8 = 8
    public static let maxDDPPayload = 586
    public static let maxATPDataPayload = 578

    // ATP-based ZIP functions (DDP type 3, socket 6, userBytes[0])
    public static let atpGetMyZone: UInt8 = 7
    public static let atpGetZoneList: UInt8 = 8
    public static let atpGetLocalZones: UInt8 = 9

    // GetNetInfo Reply flags (byte 1)
    public static let flagZoneInvalid: UInt8 = 0x80
    public static let flagUseBroadcast: UInt8 = 0x40
    public static let flagOnlyOneZone: UInt8 = 0x20
}

/// Parsed ZIP `GetNetInfo` Reply (`DDP type = 6`, function `6`).
public struct ZIPGetNetInfoReply: Equatable, Sendable {
    public let flags: UInt8
    public let networkRange: AppleTalkNetworkRange
    public let requestedZoneName: String
    public let multicastAddress: [UInt8]
    public let defaultZoneName: String?

    public var zoneInvalid: Bool { (flags & ZIPConstants.flagZoneInvalid) != 0 }
    public var useBroadcast: Bool { (flags & ZIPConstants.flagUseBroadcast) != 0 }
    public var onlyOneZone: Bool { (flags & ZIPConstants.flagOnlyOneZone) != 0 }

    /// Effective local zone name: the requested zone if valid, otherwise the router's default zone.
    public var effectiveZone: String? {
        if !zoneInvalid && !requestedZoneName.isEmpty {
            return requestedZoneName
        }
        if let defaultZoneName, !defaultZoneName.isEmpty {
            return defaultZoneName
        }
        return nil
    }

    public init(
        flags: UInt8,
        networkRange: AppleTalkNetworkRange,
        requestedZoneName: String,
        multicastAddress: [UInt8],
        defaultZoneName: String?
    ) {
        self.flags = flags
        self.networkRange = networkRange
        self.requestedZoneName = requestedZoneName
        self.multicastAddress = multicastAddress
        self.defaultZoneName = defaultZoneName
    }
}

/// Parsed ATP response to ZIP `GetMyZone` (7), `GetZoneList` (8), or `GetLocalZones` (9).
public struct ZIPATPQueryResponse: Equatable, Sendable {
    public let transactionID: UInt16
    public let isLastPacket: Bool
    public let count: UInt16
    public let zones: [String]

    public init(transactionID: UInt16, isLastPacket: Bool, count: UInt16, zones: [String]) {
        self.transactionID = transactionID
        self.isLastPacket = isLastPacket
        self.count = count
        self.zones = zones
    }
}

/// Builds ZIP packets: Query, Reply, GetNetInfo, Notify and the zone list requests carried by ATP
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 8).
public enum ZIPBuilder {
    /// Build a ZIP `Query` packet (`DDP type = 6`, function `1`).
    public static func queryPacket(networks: [UInt16]) -> Data {
        let capped = Array(networks.prefix(255))
        var data = Data(capacity: 2 + capped.count * 2)
        data.append(ZIPConstants.query)
        data.append(UInt8(capped.count))
        for net in capped {
            data.append(UInt8((net >> 8) & 0xFF))
            data.append(UInt8(net & 0xFF))
        }
        return data
    }

    /// Build one or more ZIP `Reply` (`0x02`) or `ExtendedReply` (`0x08`) packets for the requested networks.
    ///
    /// Per *Inside AppleTalk, Second Edition*, Chapter 8 (pp. 8-11–8-12, Fig. 8-1):
    /// - If a network's entire zone list fits in one 586-byte DDP packet, emit `ZIP Reply (0x02)`
    ///   (packing multiple networks if they fit).
    /// - If a single network's zone list exceeds one DDP packet and `allowExtendedReply` is `true`,
    ///   emit one or more `ZIP Extended Reply (0x08)` packets where byte 1 is the total number of
    ///   zones in that network's list.
    /// - When `allowExtendedReply` is `false` (Phase 1 / non-extended ports), emit strictly
    ///   non-extended single-zone `ZIP Reply (0x02)` packets carrying at most one zone per network.
    public static func replyPackets(
        networkZones: [(network: UInt16, zones: [String])],
        allowExtendedReply: Bool = true
    ) -> [Data] {
        var packets: [Data] = []
        var current = Data([ZIPConstants.reply, 0])
        var currentNetworkCount: UInt8 = 0

        func flushRegular() {
            if currentNetworkCount > 0 {
                current[1] = currentNetworkCount
                packets.append(current)
                current = Data([ZIPConstants.reply, 0])
                currentNetworkCount = 0
            }
        }

        for (net, rawZones) in networkZones where !rawZones.isEmpty {
            // Non-extended / Phase 1 ZIP Reply carries exactly one zone per network (Ch. 8 p. 8-4).
            let zones = allowExtendedReply ? rawZones : [rawZones[0]]
            let encodedTuples: [Data] = zones.map { zone in
                let bytes = AppleTalkNameCodec.encode(zone)
                var t = Data(capacity: 3 + bytes.count)
                t.append(UInt8((net >> 8) & 0xFF))
                t.append(UInt8(net & 0xFF))
                t.append(UInt8(bytes.count))
                t.append(contentsOf: bytes)
                return t
            }
            let totalBytes = encodedTuples.reduce(0) { $0 + $1.count }

            if 2 + totalBytes <= ZIPConstants.maxDDPPayload {
                if currentNetworkCount == 255 || current.count + totalBytes > ZIPConstants.maxDDPPayload {
                    flushRegular()
                }
                for t in encodedTuples {
                    current.append(t)
                }
                currentNetworkCount &+= 1
            } else if allowExtendedReply {
                flushRegular()
                let totalZoneCount = UInt8(min(zones.count, 255))
                var ext = Data([ZIPConstants.extendedReply, totalZoneCount])
                for t in encodedTuples {
                    if ext.count + t.count > ZIPConstants.maxDDPPayload {
                        packets.append(ext)
                        ext = Data([ZIPConstants.extendedReply, totalZoneCount])
                    }
                    ext.append(t)
                }
                if ext.count > 2 {
                    packets.append(ext)
                }
            }
        }
        flushRegular()
        return packets
    }

    /// Build a ZIP `GetNetInfo` Request (`DDP type = 6`, `destSocket = 6`).
    /// Per Inside AppleTalk Ch. 8: byte 0 = 0x05, bytes 1..5 = five 0x00 bytes,
    /// byte 6 = zoneNameLen, bytes 7.. = zoneName.
    public static func getNetInfoRequest(zoneName: String = "") -> Data {
        var data = Data()
        data.append(ZIPConstants.getNetInfoRequest)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00]) // 5 reserved zero bytes
        let zoneBytes = AppleTalkNameCodec.encode(zoneName)
        data.append(UInt8(zoneBytes.count))
        data.append(contentsOf: zoneBytes)
        return data
    }

    /// Build a ZIP `GetNetInfo` Reply (`DDP type = 6`, function `6`) — primarily for testing.
    public static func getNetInfoReply(
        flags: UInt8,
        networkRange: AppleTalkNetworkRange,
        requestedZoneName: String = "",
        multicastAddress: [UInt8] = [],
        defaultZoneName: String? = nil
    ) -> Data {
        var data = Data()
        data.append(ZIPConstants.getNetInfoReply)
        data.append(flags)
        data.append(UInt8((networkRange.start >> 8) & 0xFF))
        data.append(UInt8(networkRange.start & 0xFF))
        data.append(UInt8((networkRange.end >> 8) & 0xFF))
        data.append(UInt8(networkRange.end & 0xFF))

        let reqBytes = AppleTalkNameCodec.encode(requestedZoneName)
        data.append(UInt8(reqBytes.count))
        data.append(contentsOf: reqBytes)

        data.append(UInt8(min(multicastAddress.count, 255)))
        data.append(contentsOf: multicastAddress.prefix(255))

        if (flags & ZIPConstants.flagZoneInvalid) != 0 {
            let defBytes = AppleTalkNameCodec.encode(defaultZoneName ?? "")
            data.append(UInt8(defBytes.count))
            data.append(contentsOf: defBytes)
        }
        return data
    }

    /// Build an 8-byte ATP At-Least-Once `TReq` packet for ZIP `GetMyZone` (7), `GetZoneList` (8),
    /// or `GetLocalZones` (9), sent via `DDP type = 3` (ATP) to `A-ROUTER` on socket `6` (ZIS).
    public static func atpQueryPacket(function: UInt8, transactionID: UInt16, startIndex: UInt16 = 0) -> Data {
        ATPPacketBuilder.requestPacket(
            transactionID: transactionID,
            userBytes: UInt32(function) << 24 | UInt32(startIndex),
            payload: Data(),
            exactlyOnce: false,
            bitmap: ATPPacketBuilder.bitmapSingle
        )
    }

    /// Build an ATP `TResp` packet for ZIP `GetMyZone` / `GetZoneList` — primarily for testing.
    public static func atpQueryReplyPacket(
        transactionID: UInt16,
        isLastPacket: Bool,
        zones: [String]
    ) -> Data {
        let count = UInt16(min(zones.count, Int(UInt16.max)))
        var data = Data()
        for zone in zones {
            let bytes = AppleTalkNameCodec.encode(zone)
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        return ATPPacketBuilder.responsePacket(
            transactionID: transactionID,
            sequenceNumber: 0,
            userBytes: UInt32(isLastPacket ? 1 : 0) << 24 | UInt32(count),
            payload: data
        )
    }
}

/// Reads ZIP packets. Returns `nil` for a packet that is too short or malformed (*Inside AppleTalk, 2nd
/// Ed.*, Ch. 8).
public enum ZIPParser {
    /// Parse a ZIP `GetNetInfo` Request (`DDP type = 6`, byte 0 == `0x05`). Returns requested zone name (may be empty).
    public static func parseGetNetInfoRequest(_ data: Data) -> String? {
        guard data.count >= 7 else { return nil }
        let base = data.startIndex
        guard data[base] == ZIPConstants.getNetInfoRequest else { return nil }
        let len = Int(data[base + 6])
        guard base + 7 + len <= data.endIndex else { return nil }
        return AppleTalkNameCodec.decode(data[(base + 7)..<(base + 7 + len)])
    }

    /// Parse a ZIP `Query` (`DDP type = 6`, byte 0 == `0x01`). Returns queried network start numbers.
    public static func parseQuery(_ data: Data) -> [UInt16]? {
        guard data.count >= 2 else { return nil }
        let base = data.startIndex
        guard data[base] == ZIPConstants.query else { return nil }
        let count = Int(data[base + 1])
        guard data.count >= 2 + count * 2 else { return nil }
        var nets: [UInt16] = []
        nets.reserveCapacity(count)
        for i in 0..<count {
            let off = base + 2 + i * 2
            nets.append((UInt16(data[off]) << 8) | UInt16(data[off + 1]))
        }
        return nets
    }

    /// Parse a ZIP `Reply` (`0x02`) or `ExtendedReply` (`0x08`).
    /// Reads all `(network, zoneName)` tuples until end of payload.
    public static func parseReply(_ data: Data) -> (isExtended: Bool, countField: UInt8, entries: [(network: UInt16, zone: String)])? {
        guard data.count >= 2 else { return nil }
        let base = data.startIndex
        let fn = data[base]
        guard fn == ZIPConstants.reply || fn == ZIPConstants.extendedReply else { return nil }
        let countField = data[base + 1]
        var offset = base + 2
        var entries: [(network: UInt16, zone: String)] = []
        while offset + 3 <= data.endIndex {
            let net = (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
            let len = Int(data[offset + 2])
            offset += 3
            guard offset + len <= data.endIndex else { break }
            let zone = AppleTalkNameCodec.decode(data[offset..<(offset + len)])
            offset += len
            if !zone.isEmpty {
                entries.append((net, zone))
            }
        }
        return (fn == ZIPConstants.extendedReply, countField, entries)
    }

    /// Parse an ATP `TReq` packet sent to a router's ZIS (socket 6) for
    /// `GetMyZone` (7), `GetZoneList` (8), or `GetLocalZones` (9).
    public static func parseATPQueryRequest(_ data: Data) -> (transactionID: UInt16, function: UInt8, startIndex: UInt16)? {
        guard let atp = ATPHeader(data: data), atp.isRequest else { return nil }
        let function = atp.userByte(0)
        guard function == ZIPConstants.atpGetMyZone || function == ZIPConstants.atpGetZoneList
            || function == ZIPConstants.atpGetLocalZones
        else { return nil }
        return (atp.transactionID, function, UInt16(truncatingIfNeeded: atp.userBytes))
    }

    /// Parse a ZIP `GetNetInfo` Reply (`DDP type = 6`, byte 0 == `0x06`).
    public static func parseGetNetInfoReply(_ data: Data) -> ZIPGetNetInfoReply? {
        guard data.count >= 8 else { return nil }
        let base = data.startIndex
        guard data[base] == ZIPConstants.getNetInfoReply else { return nil }

        let flags = data[base + 1]
        let rangeStart = (UInt16(data[base + 2]) << 8) | UInt16(data[base + 3])
        let rangeEnd = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
        guard rangeStart != 0, rangeEnd >= rangeStart else { return nil }

        var offset = base + 6
        guard offset < data.endIndex else { return nil }
        let reqZoneLen = Int(data[offset])
        offset += 1
        guard offset + reqZoneLen <= data.endIndex else { return nil }
        let requestedZone = AppleTalkNameCodec.decode(data[offset..<(offset + reqZoneLen)])
        offset += reqZoneLen

        guard offset < data.endIndex else { return nil }
        let mcastLen = Int(data[offset])
        offset += 1
        guard offset + mcastLen <= data.endIndex else { return nil }
        let mcastAddr = Array(data[offset..<(offset + mcastLen)])
        offset += mcastLen

        var defaultZone: String? = nil
        if (flags & ZIPConstants.flagZoneInvalid) != 0, offset < data.endIndex {
            let defLen = Int(data[offset])
            offset += 1
            if offset + defLen <= data.endIndex {
                defaultZone = AppleTalkNameCodec.decode(data[offset..<(offset + defLen)])
            }
        }

        return ZIPGetNetInfoReply(
            flags: flags,
            networkRange: AppleTalkNetworkRange(start: rangeStart, end: rangeEnd),
            requestedZoneName: requestedZone,
            multicastAddress: mcastAddr,
            defaultZoneName: defaultZone
        )
    }

    /// Parse an ATP `TResp` packet returned by a router's ZIS (socket 6) for
    /// `GetMyZone`, `GetZoneList`, or `GetLocalZones`.
    public static func parseATPQueryReply(_ data: Data) -> ZIPATPQueryResponse? {
        guard let atp = ATPHeader(data: data), atp.isResponse else { return nil }
        let count = UInt16(truncatingIfNeeded: atp.userBytes)

        var zones: [String] = []
        // Cap preallocation to maximum possible 1B-length + >=1B-name entries in remaining bytes.
        let maxPossibleZones = max(0, atp.payload.count / 2)
        zones.reserveCapacity(min(Int(count), maxPossibleZones))
        let data = atp.payload
        var offset = data.startIndex
        for _ in 0..<Int(count) {
            guard offset < data.endIndex else { break }
            let len = Int(data[offset])
            offset += 1
            guard offset + len <= data.endIndex else { break }
            let name = AppleTalkNameCodec.decode(data[offset..<(offset + len)])
            offset += len
            if !name.isEmpty {
                zones.append(name)
            }
        }

        return ZIPATPQueryResponse(
            transactionID: atp.transactionID,
            isLastPacket: atp.userByte(0) != 0,
            count: count,
            zones: zones
        )
    }
}

// MARK: - ELAP Zone Multicast Hashing (Inside AppleTalk Ch. 3 & Ch. 8)

/// Works out the Ethernet multicast address of a zone from the checksum of its name (*Inside AppleTalk,
/// 2nd Ed.*, Ch. 3 and 8).
public enum ZIPZoneMulticast {
    /// Compute the 16-bit DDP checksum over the Table D-2 uppercased MacRoman zone name bytes
    /// (excluding length byte), per *Inside AppleTalk* Ch. 3 p. 3-10 & Ch. 8 p. 8-18.
    public static func ddpChecksum(for zoneName: String) -> UInt16 {
        var cksum: UInt16 = 0
        for byte in AppleTalkNameCodec.normalizedBytes(zoneName) {
            let sum = UInt32(cksum) + UInt32(byte)
            let wrapped = UInt16(sum & 0xFFFF)
            cksum = (wrapped << 1) | (wrapped >> 15)
        }
        return cksum == 0 ? 0xFFFF : cksum
    }

    /// Compute the EtherTalk Phase 2 zone multicast Ethernet address (`09:00:07:00:00:00`..`09:00:07:00:00:FC`).
    public static func ethernetAddress(for zoneName: String) -> [UInt8] {
        let hash = UInt8(ddpChecksum(for: zoneName) % 253)
        return [0x09, 0x00, 0x07, 0x00, 0x00, hash]
    }
}

// MARK: - High-Level Router & Zone Discovery

/// The router and zones found on the local network. ``noRouter`` when nothing answered.
public struct AppleTalkZoneDiscoveryResult: Equatable, Sendable {
    public let router: AppleTalkRouterInfo?
    public let myZone: String?
    public let zones: [String]

    public static let noRouter = AppleTalkZoneDiscoveryResult(router: nil, myZone: nil, zones: [])

    public init(router: AppleTalkRouterInfo?, myZone: String?, zones: [String]) {
        self.router = router
        self.myZone = myZone
        self.zones = zones
    }
}

/// Finds the local router and its zones, as a node does when it starts (*Inside AppleTalk, 2nd Ed.*, Ch.
/// 5 and 8).
public enum AppleTalkZoneDiscovery {
    /// Probe the local network for an AppleTalk router via ZIP `GetNetInfo` and RTMP Request,
    /// then fetch `GetMyZone` (if needed) and paginated `GetZoneList` from `A-ROUTER`.
    /// Fast on zoneless networks (~450ms total timeout with 1 retry).
    public static func discoverRouterAndZones(
        io: any AppleTalkDatagramIO,
        replySocket: UInt8,
        probeTimeout: Duration = .milliseconds(450),
        queryTimeout: Duration = .milliseconds(1200)
    ) async -> AppleTalkZoneDiscoveryResult {
        guard let router = await probeRouter(io: io, replySocket: replySocket, timeout: probeTimeout) else {
            return .noRouter
        }
        return await fetchZones(from: router, io: io, replySocket: replySocket, timeout: queryTimeout)
    }

    /// Extended-network Phase 2 startup (*Inside AppleTalk* Ch. 3 p. 3-9, Ch. 8 p. 8-9):
    /// 1. Acquire a provisional startup address via AARP probes (unless `io` is self-addressing).
    /// 2. Probe for `A-ROUTER` via ZIP `GetNetInfo` (and RTMP Request fallback).
    /// 3. If a router responds with a cable network range that excludes our provisional network,
    ///    re-acquire a final node address inside `router.networkRange` via AARP probes.
    /// 4. Configure `router` on `LocalAppleTalkService` (when applicable) and optionally fetch zones.
    public static func acquireRoutedAddress(
        interface: String,
        io: any AppleTalkDatagramIO,
        replySocket: UInt8,
        preferredZone: String = "",
        fetchZoneList: Bool = true,
        localOnlyZones: Bool = false,
        probeTimeout: Duration = .milliseconds(400),
        queryTimeout: Duration = .milliseconds(1200),
        isAddressAvailable: (@Sendable (_ network: UInt16, _ node: UInt8) -> Bool)? = nil
    ) async throws -> (address: AppleTalkAddress, discovery: AppleTalkZoneDiscoveryResult) {
        try await acquireRoutedAddress(
            interface: interface,
            io: io,
            inbox: nil,
            replySocket: replySocket,
            preferredZone: preferredZone,
            fetchZoneList: fetchZoneList,
            localOnlyZones: localOnlyZones,
            probeTimeout: probeTimeout,
            queryTimeout: queryTimeout,
            isAddressAvailable: isAddressAvailable
        )
    }

    internal static func acquireRoutedAddress(
        interface: String,
        io: any AppleTalkDatagramIO,
        inbox: AppleTalkDatagramInbox?,
        replySocket: UInt8,
        preferredZone: String = "",
        fetchZoneList: Bool = true,
        localOnlyZones: Bool = false,
        probeTimeout: Duration = .milliseconds(400),
        queryTimeout: Duration = .milliseconds(1200),
        isAddressAvailable: (@Sendable (_ network: UInt16, _ node: UInt8) -> Bool)? = nil
    ) async throws -> (address: AppleTalkAddress, discovery: AppleTalkZoneDiscoveryResult) {
        var localAddress: AppleTalkAddress
        let isSelfAddressing: Bool
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            localAddress = acquired
            isSelfAddressing = true
        } else {
            localAddress = try await AppleTalkAddressAcquirer.acquire(
                interface: interface,
                io: io,
                isAddressAvailable: isAddressAvailable
            )
            try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
            isSelfAddressing = false
        }

        guard let router = await probeRouter(
            io: io,
            inbox: inbox,
            replySocket: replySocket,
            preferredZone: preferredZone,
            timeout: probeTimeout
        ) else {
            return (localAddress, .noRouter)
        }

        // Re-acquire inside THIS-NET-RANGE if our provisional address is outside the cable's range.
        if !isSelfAddressing,
           io is any AppleTalkFrameIO,
           !router.networkRange.contains(localAddress.network) {
            let cableRange = router.networkRange.start...router.networkRange.end
            localAddress = try await AppleTalkAddressAcquirer.acquire(
                interface: interface,
                io: io,
                networkRange: cableRange,
                isAddressAvailable: isAddressAvailable
            )
            try await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
        }

        if let routerConfigurable = io as? any AppleTalkRouterConfigurable {
            await routerConfigurable.setRouter(router)
        }

        // On non-extended LocalTalk (e.g. LToUDP), a self-addressing node starts
        // at network 0 and learns its network number once a router answers.
        if isSelfAddressing, localAddress.network == 0, router.networkRange.start != 0 {
            localAddress = AppleTalkAddress(
                network: router.networkRange.start,
                node: localAddress.node,
                socket: localAddress.socket
            )
            try? await io.setLocalAddress(network: localAddress.network, node: localAddress.node)
        }

        guard fetchZoneList else {
            let single = AppleTalkZoneDiscoveryResult(
                router: router,
                myZone: router.defaultZone,
                zones: router.defaultZone.map { [$0] } ?? []
            )
            return (localAddress, single)
        }

        let result = localOnlyZones
            ? await fetchLocalZones(from: router, io: io, inbox: inbox, replySocket: replySocket, timeout: queryTimeout)
            : await fetchZones(from: router, io: io, inbox: inbox, replySocket: replySocket, timeout: queryTimeout)
        if let finalRouter = result.router, let routerConfigurable = io as? any AppleTalkRouterConfigurable {
            await routerConfigurable.setRouter(finalRouter)
        }
        return (localAddress, result)
    }

    /// Perform an NBP lookup using `BrRq` unicast to `A-ROUTER` when a router is known,
    /// or broadcast `LkUp` on a zoneless link (*Inside AppleTalk* Ch. 7 pp. 7-9–7-11).
    public static func nbpLookup(
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?,
        object: String = "=",
        type: String = "AFPServer",
        zone: String = "*",
        timeout: Duration = .seconds(3),
        retryInterval: Duration = .seconds(1),
        stopsAtFirstMatch: Bool = false
    ) async throws -> [NBPTuple] {
        try await nbpLookup(
            io: io, localAddress: localAddress, replySocket: replySocket, router: router, object: object, types: [type],
            zone: zone, timeout: timeout, retryInterval: retryInterval, stopsAtFirstMatch: stopsAtFirstMatch
        )
    }

    /// Looks for a name of any of several types at once, in the time that one type takes.
    ///
    /// Each type has a packet of its own, and all have the same NBP ID, which the replies repeat
    /// (*Inside AppleTalk*, 2nd Ed., Ch. 7 p. 7-15).
    ///
    /// With `stopsAtFirstMatch`, an answer of the first type ends the lookup at once. After one of another type, the
    /// better ones still get `retryInterval` to arrive.
    public static func nbpLookup(
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?,
        object: String = "=",
        types: [String],
        zone: String = "*",
        timeout: Duration = .seconds(3),
        retryInterval: Duration = .seconds(1),
        stopsAtFirstMatch: Bool = false
    ) async throws -> [NBPTuple] {
        let normalizedZone = zone.isEmpty ? "*" : zone
        // On a zoneless network (no router), concrete non-"*" zones cannot exist (Ch. 7 p. 7-9).
        if router == nil && normalizedZone != "*" {
            return []
        }

        let nbpID = UInt8.random(in: 1...255)
        let replyAddr = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: replySocket)
        let effectiveZone = router?.effectiveNBPZone(for: normalizedZone) ?? "*"

        let packets: [Data]
        let destinations: [AppleTalkAddress]
        if let router {
            packets = types.map {
                NBPBuilder.broadcastRequestPacket(
                    object: object,
                    type: $0,
                    zone: effectiveZone,
                    id: nbpID,
                    address: replyAddr
                )
            }
            destinations = [
                AppleTalkAddress(network: router.address.network, node: router.address.node, socket: NBPConstants.nisSocket)
            ]
        } else {
            packets = types.map {
                NBPBuilder.lookupPacket(
                    object: object,
                    type: $0,
                    zone: "*",
                    id: nbpID,
                    address: replyAddr
                )
            }
            destinations = [
                AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                AppleTalkAddress(network: localAddress.network, node: 0xFF, socket: NBPConstants.nisSocket),
            ]
        }

        var deadline = ContinuousClock.now + timeout
        var lastSend = ContinuousClock.now - retryInterval
        var seen = Set<String>()
        var results: [NBPTuple] = []

        while !Task.isCancelled && ContinuousClock.now < deadline {
            if ContinuousClock.now - lastSend >= retryInterval {
                for packet in packets {
                    for dest in destinations {
                        try await io.sendDDP(
                            destination: dest,
                            sourceSocket: replySocket,
                            protocolType: DDPConstants.protocolNBP,
                            payload: packet
                        )
                    }
                }
                lastSend = ContinuousClock.now
            }

            let stepDeadline = min(deadline, lastSend + retryInterval)
            if let datagram = try await readDDP(from: io, until: stepDeadline) {
                // Inside AppleTalk, 2nd Ed., Ch. 7 pp. 7-15–7-16: filter LkUp-Reply to our reply
                // socket, read NBP ID via slice-safe `startIndex + 1`, verify returned tuples match
                // our query object/type (so colliding 8-bit NBP IDs on promiscuous links never leak
                // unrelated entities), and preserve `tuple.enumerator`.
                if datagram.destinationSocket != 0 && datagram.destinationSocket != replySocket {
                    continue
                }
                guard datagram.protocolType == DDPConstants.protocolNBP,
                      datagram.payload.count >= 2,
                      datagram.payload[datagram.payload.startIndex + 1] == nbpID else { continue }
                let tuples = NBPParser.parseLookupReply(datagram.payload)
                for tuple in tuples {
                    guard NBPNameMatcher.matches(object, tuple.object),
                          types.contains(where: { NBPNameMatcher.matches($0, tuple.type) }) else {
                        continue
                    }
                    let resolvedZone = (tuple.zone == "*" && effectiveZone != "*") ? effectiveZone : tuple.zone
                    let key = "\(tuple.network).\(tuple.node).\(tuple.socket).\(tuple.enumerator):\(tuple.object):\(tuple.type)"
                    if seen.insert(key).inserted {
                        results.append(NBPTuple(
                            network: tuple.network,
                            node: tuple.node,
                            socket: tuple.socket,
                            enumerator: tuple.enumerator,
                            object: tuple.object,
                            type: tuple.type,
                            zone: resolvedZone
                        ))
                    }
                }
                if stopsAtFirstMatch, let best = types.first, !results.isEmpty {
                    if results.contains(where: { NBPNameMatcher.matches(best, $0.type) }) { break }
                    deadline = min(deadline, ContinuousClock.now + retryInterval)
                }
            } else if ContinuousClock.now < stepDeadline {
                try await Task.sleep(for: .milliseconds(15))
            }
        }

        return results.sorted { $0.object.lowercased() < $1.object.lowercased() }
    }

    /// Probe for `A-ROUTER` using ZIP `GetNetInfo` (DDP type 6, socket 6) and RTMP Request (DDP type 5, socket 1).
    public static func probeRouter(
        io: any AppleTalkDatagramIO,
        replySocket: UInt8,
        preferredZone: String = "",
        timeout: Duration = .milliseconds(450)
    ) async -> AppleTalkRouterInfo? {
        await probeRouter(
            io: io,
            inbox: nil,
            replySocket: replySocket,
            preferredZone: preferredZone,
            timeout: timeout
        )
    }

    internal static func probeRouter(
        io: any AppleTalkDatagramIO,
        inbox: AppleTalkDatagramInbox?,
        replySocket: UInt8,
        preferredZone: String = "",
        timeout: Duration = .milliseconds(450)
    ) async -> AppleTalkRouterInfo? {
        let gniReq = ZIPBuilder.getNetInfoRequest(zoneName: preferredZone)
        let rtmpReq = RTMPBuilder.requestPacket()
        let zisBroadcast = AppleTalkAddress(network: 0, node: 0xFF, socket: ZIPConstants.socket)
        let rtmpBroadcast = AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket)

        let deadline = ContinuousClock.now + timeout
        let halfWay = ContinuousClock.now + (timeout / 2)
        var sentRetry = false
        var fallbackRTMP: RTMPDataHeader?

        func sendProbes() async {
            try? await io.sendDDP(
                destination: zisBroadcast,
                sourceSocket: replySocket,
                protocolType: ZIPConstants.ddpProtocolType,
                payload: gniReq
            )
            try? await io.sendDDP(
                destination: rtmpBroadcast,
                sourceSocket: replySocket,
                protocolType: RTMPConstants.requestProtocolType,
                payload: rtmpReq
            )
        }

        await sendProbes()

        while !Task.isCancelled && ContinuousClock.now < deadline {
            if !sentRetry && ContinuousClock.now >= halfWay {
                sentRetry = true
                await sendProbes()
            }

            let stepDeadline = sentRetry ? deadline : min(deadline, halfWay)
            if let datagram = try? await readDDP(from: io, inbox: inbox, until: stepDeadline) {
                if datagram.protocolType == ZIPConstants.ddpProtocolType,
                   let reply = ZIPParser.parseGetNetInfoReply(datagram.payload),
                   AppleTalkNameCodec.equalsCaseInsensitive(reply.requestedZoneName, preferredZone),
                   datagram.sourceNode != 0 && datagram.sourceNode != 0xFF {
                    return AppleTalkRouterInfo(
                        address: AppleTalkAddress(network: datagram.sourceNet, node: datagram.sourceNode, socket: 0),
                        networkRange: reply.networkRange,
                        isExtended: true,
                        defaultZone: reply.effectiveZone,
                        multicastAddress: reply.multicastAddress.isEmpty ? nil : reply.multicastAddress,
                        onlyOneZone: reply.onlyOneZone,
                        useBroadcast: reply.useBroadcast
                    )
                }

                if datagram.protocolType == RTMPConstants.dataProtocolType,
                   let rtmp = RTMPParser.parseData(datagram.payload) {
                    fallbackRTMP = rtmp
                }
            } else if ContinuousClock.now < stepDeadline {
                try? await Task.sleep(for: .milliseconds(15))
            }
        }

        if let rtmp = fallbackRTMP {
            return AppleTalkRouterInfo(
                address: rtmp.routerAddress,
                networkRange: rtmp.networkRange,
                isExtended: rtmp.isExtended
            )
        }
        return nil
    }

    /// Given a known `A-ROUTER`, query `GetMyZone` (if `defaultZone` wasn't learned from `GetNetInfo`)
    /// and paginate `GetZoneList` (starting at `startIndex = 1`) from that exact router.
    public static func fetchZones(
        from router: AppleTalkRouterInfo,
        io: any AppleTalkDatagramIO,
        replySocket: UInt8,
        timeout: Duration = .milliseconds(1200)
    ) async -> AppleTalkZoneDiscoveryResult {
        await fetchZones(from: router, io: io, inbox: nil, replySocket: replySocket, timeout: timeout)
    }

    internal static func fetchZones(
        from router: AppleTalkRouterInfo,
        io: any AppleTalkDatagramIO,
        inbox: AppleTalkDatagramInbox?,
        replySocket: UInt8,
        timeout: Duration = .milliseconds(1200)
    ) async -> AppleTalkZoneDiscoveryResult {
        await fetchZoneList(
            function: ZIPConstants.atpGetZoneList,
            from: router,
            io: io,
            inbox: inbox,
            replySocket: replySocket,
            timeout: timeout
        )
    }

    /// Given a known `A-ROUTER`, query `GetLocalZones` (ATP function 9, zones on the local cable).
    /// Honors the `OnlyOneZone` optimization from `GetNetInfo` (Inside AppleTalk Ch. 8 p. 8-17).
    public static func fetchLocalZones(
        from router: AppleTalkRouterInfo,
        io: any AppleTalkDatagramIO,
        replySocket: UInt8,
        timeout: Duration = .milliseconds(1200)
    ) async -> AppleTalkZoneDiscoveryResult {
        await fetchLocalZones(from: router, io: io, inbox: nil, replySocket: replySocket, timeout: timeout)
    }

    internal static func fetchLocalZones(
        from router: AppleTalkRouterInfo,
        io: any AppleTalkDatagramIO,
        inbox: AppleTalkDatagramInbox?,
        replySocket: UInt8,
        timeout: Duration = .milliseconds(1200)
    ) async -> AppleTalkZoneDiscoveryResult {
        if router.onlyOneZone, let myZone = router.defaultZone, !myZone.isEmpty {
            return AppleTalkZoneDiscoveryResult(router: router, myZone: myZone, zones: [myZone])
        }
        return await fetchZoneList(
            function: ZIPConstants.atpGetLocalZones,
            from: router,
            io: io,
            inbox: inbox,
            replySocket: replySocket,
            timeout: timeout
        )
    }

    private static func fetchZoneList(
        function: UInt8,
        from router: AppleTalkRouterInfo,
        io: any AppleTalkDatagramIO,
        inbox: AppleTalkDatagramInbox?,
        replySocket: UInt8,
        timeout: Duration
    ) async -> AppleTalkZoneDiscoveryResult {
        var myZone = router.defaultZone

        // Fallback to ATP GetMyZone (function 7) if we only learned router via RTMP
        if myZone == nil {
            if let resp = await sendZIPATPQuery(
                function: ZIPConstants.atpGetMyZone,
                startIndex: 0,
                router: router.address,
                io: io,
                inbox: inbox,
                replySocket: replySocket,
                timeout: timeout / 2
            ), let first = resp.zones.first {
                myZone = first
            }
        }

        // Paginate ATP GetZoneList (8) / GetLocalZones (9) starting at 1-based index 1
        var seenNormalized = Set<[UInt8]>()
        var allZones: [String] = []
        var startIndex: UInt16 = 1
        let maxPages = 64

        for _ in 0..<maxPages {
            guard !Task.isCancelled else { break }
            guard let resp = await sendZIPATPQuery(
                function: function,
                startIndex: startIndex,
                router: router.address,
                io: io,
                inbox: inbox,
                replySocket: replySocket,
                timeout: timeout / 2
            ) else {
                break
            }

            for z in resp.zones {
                let key = AppleTalkNameCodec.normalizedBytes(z)
                if seenNormalized.insert(key).inserted {
                    allZones.append(z)
                }
            }

            if resp.isLastPacket || resp.count == 0 {
                break
            }
            let next = UInt32(startIndex) + UInt32(resp.count)
            guard next <= UInt32(UInt16.max) else { break }
            startIndex = UInt16(next)
        }

        // Ensure myZone is present even if GetZoneList timed out on a single-zone router
        if let myZone, !myZone.isEmpty, seenNormalized.insert(AppleTalkNameCodec.normalizedBytes(myZone)).inserted {
            allZones.append(myZone)
        }

        allZones.sort { $0.lowercased() < $1.lowercased() }

        let updatedRouter = AppleTalkRouterInfo(
            address: router.address,
            networkRange: router.networkRange,
            isExtended: router.isExtended,
            defaultZone: myZone,
            multicastAddress: router.multicastAddress,
            onlyOneZone: router.onlyOneZone,
            useBroadcast: router.useBroadcast
        )
        return AppleTalkZoneDiscoveryResult(router: updatedRouter, myZone: myZone, zones: allZones)
    }

    private static func sendZIPATPQuery(
        function: UInt8,
        startIndex: UInt16,
        router: AppleTalkAddress,
        io: any AppleTalkDatagramIO,
        inbox: AppleTalkDatagramInbox?,
        replySocket: UInt8,
        timeout: Duration
    ) async -> ZIPATPQueryResponse? {
        let tid = UInt16.random(in: 1...UInt16.max)
        let req = ZIPBuilder.atpQueryPacket(function: function, transactionID: tid, startIndex: startIndex)
        let zisDest = AppleTalkAddress(network: router.network, node: router.node, socket: ZIPConstants.socket)

        let deadline = ContinuousClock.now + timeout
        let retryAt = ContinuousClock.now + (timeout / 2)
        var retried = false

        try? await io.sendDDP(
            destination: zisDest,
            sourceSocket: replySocket,
            protocolType: DDPConstants.protocolATP,
            payload: req
        )

        while !Task.isCancelled && ContinuousClock.now < deadline {
            if !retried && ContinuousClock.now >= retryAt {
                retried = true
                try? await io.sendDDP(
                    destination: zisDest,
                    sourceSocket: replySocket,
                    protocolType: DDPConstants.protocolATP,
                    payload: req
                )
            }

            let stepDeadline = retried ? deadline : min(deadline, retryAt)
            if let datagram = try? await readDDP(from: io, inbox: inbox, until: stepDeadline) {
                let matchesSocket = (datagram.destinationSocket == 0 || datagram.destinationSocket == replySocket)
                let matchesRouter = (datagram.sourceNode == router.node || datagram.sourceNode == 0 || router.node == 0)
                    && (datagram.sourceNet == router.network || datagram.sourceNet == 0 || router.network == 0)
                if matchesSocket, matchesRouter,
                   datagram.protocolType == DDPConstants.protocolATP,
                   datagram.sourceSocket == ZIPConstants.socket,
                   let parsed = ZIPParser.parseATPQueryReply(datagram.payload),
                   parsed.transactionID == tid {
                    return parsed
                }
            } else if ContinuousClock.now < stepDeadline {
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        return nil
    }

    /// Read one datagram from `io`, respecting `deadline` even on parking devices (`QueuedFrameDevice` / `AppleTalkSocket` / `XPCDDPDatagramIO`).
    private static func readDDP(
        from io: any AppleTalkDatagramIO,
        inbox: AppleTalkDatagramInbox? = nil,
        until deadline: ContinuousClock.Instant
    ) async throws -> AppleTalkDatagram? {
        if let inbox, !(io is LocalAppleTalkService) {
            return await inbox.next(until: deadline)
        }
        return try await io.nextDatagram(before: deadline)
    }
}
