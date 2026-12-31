// AURPProtocol.swift
// AppleTalkCore
//
// Pure-Swift, WASI-safe wire codecs for RFC 1504:
// AppleTalk Update-Based Routing Protocol (AURP, UDP port 387).
//
// Wire layout verified against RFC 1504 (August 1993) and live AIR 3.0 /
// GlobalTalk / jrouter captures:
//   - IP Domain Header: 22 bytes (dstDI[8], srcDI[8], ver=0x0001[2], rsv=0x0000[2], type[2])
//   - Packet Type 0x0002: Encapsulated 13-byte Long DDP Header + payload
//   - Packet Type 0x0003: 8-byte AURP-Tr/AURP header (connID[2], seq[2], cmd[2], flags[2]) + body

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Constants & Spec Parsing

/// Fixed values of AURP, the AppleTalk Update-Based Routing Protocol (RFC 1504): UDP port, domain header
/// fields and DDP packet types.
public enum AURPConstants {
    /// Well-known UDP port for AURP (RFC 1504, Section 2.5).
    public static let defaultPort: UInt16 = 387
    /// Domain Header version number (RFC 1504, p. 14).
    public static let domainHeaderVersion: UInt16 = 0x0001
    /// Encapsulated AppleTalk DDP packet type (RFC 1504, p. 14).
    public static let packetTypeAppleTalkDDP: UInt16 = 0x0002
    /// AURP routing/control data packet type (RFC 1504, p. 14).
    public static let packetTypeAURP: UInt16 = 0x0003
    /// AURP protocol version carried in Open-Req (RFC 1504, p. 48).
    public static let aurpVersion: UInt16 = 0x0001
    /// Default max AURP packet / buffer size (`AIR 3.0.1` `Router` `'UCns':0` `+0x12 = 1024`).
    public static let maxPacketSize: Int = 1024
    /// Default `LastHeard` / `Tickle` dead-peer timeout (`AIR 3.0.1` `'UCns':0` `+0x06 = 90 s`).
    public static let defaultLastHeardTimeoutSeconds: Int = 90
    /// Default `RI-Req` / `RI-Rsp` / `RI-Upd` / `Router-Down` max retries (`AIR 3.0.1` `'UCns':0` `+0x0e = 3`).
    public static let defaultMaxRetries: Int = 3
    /// Default AURP retransmit interval (`AIR 3.0.1` `'UCns':0` `+0x14 = 2 s`).
    public static let defaultRetryIntervalSeconds: Int = 2
    /// Maximum AppleTalk zone name length in bytes (`Inside AppleTalk` Ch. 8; `AIR 3.0.1`
    /// `CODE:1` `RTMPOSTZONEFUNC` `0x6ce8` rejects zone lengths `> 32` with `-1200`).
    public static let maxZoneNameLength: Int = 32
    /// Maximum valid received AppleTalk hop distance (`0...14`; distances `>= 15` are unreachable
    /// per RFC 1504 & `AIR 3.0.1` `CODE:1` `RTMPOSTNETFUNC` `0x6004..0x60ba` / `RTMPOSTUPDATEFUNC` `0x6270`).
    public static let maxValidHopCount: UInt8 = 14
    /// Default virtual local AppleTalk network for an AURP endpoint peer.
    public static let defaultLocalNetwork: UInt16 = 0xFE01
    /// Default local AppleTalk node ID.
    public static let defaultLocalNode: UInt8 = 1
    /// Virtual local router node ID used to answer ZIP/RTMP/NBP locally.
    public static let virtualRouterNode: UInt8 = 254

    /// Interface URI scheme prefix used by Chooser / CLI / GUI.
    public static let interfacePrefix = "aurp://"

    /// Canonical interface string for an AURP peer.
    public static func interfaceString(
        peerHost: String,
        peerPort: UInt16 = defaultPort,
        localPort: UInt16 = defaultPort
    ) -> String {
        if localPort == defaultPort {
            return "\(interfacePrefix)\(peerHost):\(peerPort)"
        }
        return "\(interfacePrefix)\(peerHost):\(peerPort)?localPort=\(localPort)"
    }

    /// Parse `"aurp://host[:port][?localPort=N]"` or `"host[:port]"` into peer parameters.
    public static func parseSpec(_ spec: String) -> (peerHost: String, peerPort: UInt16, localPort: UInt16)? {
        let trimmed = trimWhitespace(spec)
        guard !trimmed.isEmpty else { return nil }

        var body = trimmed
        if body.lowercased().hasPrefix(interfacePrefix) {
            body = String(body.dropFirst(interfacePrefix.count))
        }

        var localPort = defaultPort
        if let qIdx = body.firstIndex(of: "?") {
            let query = String(body[body.index(after: qIdx)...])
            body = String(body[..<qIdx])
            for pair in query.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2,
                   kv[0].lowercased() == "localport",
                   let parsed = UInt16(kv[1]) {
                    localPort = parsed
                }
            }
        }

        guard !body.isEmpty else { return nil }
        let parts = body.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = trimWhitespace(String(parts[0]))
        guard !host.isEmpty else { return nil }

        if parts.count == 2 {
            guard let p = UInt16(parts[1]), p > 0 else { return nil }
            return (host, p, localPort)
        }
        return (host, defaultPort, localPort)
    }

    /// Whether `host` means "wait for any peer to contact us" (empty, `*`, `0.0.0.0` or
    /// `listen`) rather than naming one.
    public static func isWildcardPeer(_ host: String) -> Bool {
        let name = trimWhitespace(host).lowercased()
        return name.isEmpty || name == "*" || name == "0.0.0.0" || name == "listen"
    }

    static func trimWhitespace(_ s: String) -> String {
        var slice = s[...]
        while let first = slice.first, first.isWhitespace {
            slice = slice.dropFirst()
        }
        while let last = slice.last, last.isWhitespace {
            slice = slice.dropLast()
        }
        return String(slice)
    }
}

// MARK: - Domain Identifier & Domain Header (RFC 1504 Section 2.3 & 2.5)

/// Names one end of an AURP tunnel: a length byte, an authority byte and an identifier (RFC 1504, Section
/// 2.3).
public enum AURPDomainIdentifier: Equatable, Hashable, Sendable {
    /// Null DI (`[0x01, 0x00]`, 2 bytes total).
    case null
    /// IPv4 Domain Identifier (`[0x07, 0x01, distHi, distLo, a, b, c, d]`, 8 bytes total).
    case ipv4(UInt8, UInt8, UInt8, UInt8, distinguisher: UInt16 = 0)
    /// Unrecognized authority DI preserved verbatim.
    case raw(authority: UInt8, body: Data)

    /// Create an IPv4 DI from a dotted-quad string (e.g. `"192.168.1.10"`).
    public init?(ipv4String: String, distinguisher: UInt16 = 0) {
        let parts = AURPConstants.trimWhitespace(ipv4String)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4,
              let a = UInt8(parts[0]),
              let b = UInt8(parts[1]),
              let c = UInt8(parts[2]),
              let d = UInt8(parts[3]) else {
            return nil
        }
        self = .ipv4(a, b, c, d, distinguisher: distinguisher)
    }

    public func encode() -> Data {
        switch self {
        case .null:
            return Data([0x01, 0x00])
        case .ipv4(let a, let b, let c, let d, let dist):
            return Data([
                0x07,
                0x01,
                UInt8((dist >> 8) & 0xFF),
                UInt8(dist & 0xFF),
                a, b, c, d
            ])
        case .raw(let authority, let body):
            var data = Data(capacity: 2 + body.count)
            data.append(UInt8(min(255, 1 + body.count)))
            data.append(authority)
            data.append(body)
            return data
        }
    }

    public static func decode(from data: Data, at offset: Int) -> (di: AURPDomainIdentifier, nextOffset: Int)? {
        let base = data.startIndex
        guard offset + 2 <= data.count else { return nil }
        let length = Int(data[base + offset])
        let totalSize = 1 + length
        guard length >= 1, offset + totalSize <= data.count else { return nil }
        let authority = data[base + offset + 1]

        if authority == 0x00 && length == 1 {
            return (.null, offset + 2)
        }
        if authority == 0x01 && length == 7 {
            let dist = (UInt16(data[base + offset + 2]) << 8) | UInt16(data[base + offset + 3])
            let a = data[base + offset + 4]
            let b = data[base + offset + 5]
            let c = data[base + offset + 6]
            let d = data[base + offset + 7]
            return (.ipv4(a, b, c, d, distinguisher: dist), offset + 8)
        }
        let bodyStart = base + offset + 2
        let bodyEnd = base + offset + totalSize
        return (.raw(authority: authority, body: Data(data[bodyStart..<bodyEnd])), offset + totalSize)
    }
}

/// Header in front of every packet in a tunnel: destination and source domain identifiers, version and
/// packet type (RFC 1504, Section 2.5).
public struct AURPDomainHeader: Equatable, Sendable {
    public let destinationDI: AURPDomainIdentifier
    public let sourceDI: AURPDomainIdentifier
    public let version: UInt16
    public let reserved: UInt16
    public let packetType: UInt16

    public init(
        destinationDI: AURPDomainIdentifier,
        sourceDI: AURPDomainIdentifier,
        version: UInt16 = AURPConstants.domainHeaderVersion,
        reserved: UInt16 = 0x0000,
        packetType: UInt16
    ) {
        self.destinationDI = destinationDI
        self.sourceDI = sourceDI
        self.version = version
        self.reserved = reserved
        self.packetType = packetType
    }

    public func encode() -> Data {
        var data = Data(capacity: 22)
        data.append(destinationDI.encode())
        data.append(sourceDI.encode())
        data.appendUInt16BE(version)
        data.appendUInt16BE(reserved)
        data.appendUInt16BE(packetType)
        return data
    }

    public static func decode(_ data: Data) -> (header: AURPDomainHeader, payloadOffset: Int)? {
        guard let (dstDI, afterDst) = AURPDomainIdentifier.decode(from: data, at: 0),
              let (srcDI, afterSrc) = AURPDomainIdentifier.decode(from: data, at: afterDst),
              afterSrc + 6 <= data.count else {
            return nil
        }
        let base = data.startIndex + afterSrc
        let version = (UInt16(data[base]) << 8) | UInt16(data[base + 1])
        let reserved = (UInt16(data[base + 2]) << 8) | UInt16(data[base + 3])
        let packetType = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
        return (
            AURPDomainHeader(
                destinationDI: dstDI,
                sourceDI: srcDI,
                version: version,
                reserved: reserved,
                packetType: packetType
            ),
            afterSrc + 6
        )
    }
}

// MARK: - AURP-Tr / AURP Header, Command Codes, Flags & Error Codes

/// Command code in the AURP header, which says what the packet asks for or answers (RFC 1504).
public enum AURPCommandCode: UInt16, Sendable, Equatable {
    case riReq = 1
    case riRsp = 2
    case riAck = 3
    case riUpd = 4
    case routerDown = 5
    case zoneReq = 6
    case zoneRsp = 7
    case openReq = 8
    case openRsp = 9
    case tickle = 14
    case tickleAck = 15
}

/// Subcode of the Zone Information and Get Zones packets, which says how the zone data is laid out (RFC
/// 1504).
public enum AURPZoneSubcode: UInt16, Sendable, Equatable {
    case zoneInfoNonExtended = 1
    case zoneInfoExtended = 2
    case getZonesNet = 3
    case getDomainZoneList = 4
}

/// Flag bits of the AURP header. Their meaning depends on the command (RFC 1504).
public struct AURPFlags: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    /// Last packet flag (`RI-Rsp`, `GDZL-Rsp`) — bit 15 (`0x8000`).
    public static let last = AURPFlags(rawValue: 0x8000)
    /// Send Update Info: Network Added (`Open-Req`, `RI-Req`) — bit 14 (`0x4000`).
    public static let suiNA = AURPFlags(rawValue: 0x4000)
    /// Remapping Active (`Open-Rsp`) — bit 14 (`0x4000`).
    public static let remappingActive = AURPFlags(rawValue: 0x4000)
    /// Send Zone Information (`RI-Ack`) — bit 14 (`0x4000`).
    public static let sendZoneInfo = AURPFlags(rawValue: 0x4000)
    /// Send Update Info: Network Deleted & Route Change (`Open-Req`, `RI-Req`) — bit 13 (`0x2000`).
    public static let suiNDAndNRC = AURPFlags(rawValue: 0x2000)
    /// Hop-Count Reduction Active (`Open-Rsp`) — bit 13 (`0x2000`).
    public static let hopCountReduction = AURPFlags(rawValue: 0x2000)
    /// Send Update Info: Network Distance Change (`Open-Req`, `RI-Req`) — bit 12 (`0x1000`).
    public static let suiNDC = AURPFlags(rawValue: 0x1000)
    /// Send Update Info: Zone Change (`Open-Req`, `RI-Req`) — bit 11 (`0x0800`).
    public static let suiZC = AURPFlags(rawValue: 0x0800)

    /// Standard combination of all SUI flags (`0x7800`).
    public static let allSUI: AURPFlags = [.suiNA, .suiNDAndNRC, .suiNDC, .suiZC]
}

/// Reason an exterior router gives when it refuses or closes a connection (RFC 1504).
public enum AURPErrorCode: Int16, Sendable, Equatable {
    case normalClose = -1
    case routingLoop = -2
    case outOfSync = -3
    case optionNegotiationError = -4
    case invalidVersion = -5
    case insufficientResources = -6
    case authenticationError = -7
}

/// 8-byte AURP-Tr + AURP header following the Domain Header when `packetType == 0x0003`.
public struct AURPHeader: Equatable, Sendable {
    public static let size = 8

    public let connectionID: UInt16
    public let sequenceNumber: UInt16
    public let commandCode: AURPCommandCode
    public let flags: AURPFlags

    public init(
        connectionID: UInt16,
        sequenceNumber: UInt16,
        commandCode: AURPCommandCode,
        flags: AURPFlags = []
    ) {
        self.connectionID = connectionID
        self.sequenceNumber = sequenceNumber
        self.commandCode = commandCode
        self.flags = flags
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.size)
        data.appendUInt16BE(connectionID)
        data.appendUInt16BE(sequenceNumber)
        data.appendUInt16BE(commandCode.rawValue)
        data.appendUInt16BE(flags.rawValue)
        return data
    }

    public static func decode(from data: Data, at offset: Int) -> AURPHeader? {
        guard offset + Self.size <= data.count else { return nil }
        let base = data.startIndex + offset
        let connID = (UInt16(data[base]) << 8) | UInt16(data[base + 1])
        let seq = (UInt16(data[base + 2]) << 8) | UInt16(data[base + 3])
        let rawCmd = (UInt16(data[base + 4]) << 8) | UInt16(data[base + 5])
        let rawFlags = (UInt16(data[base + 6]) << 8) | UInt16(data[base + 7])
        guard let cmd = AURPCommandCode(rawValue: rawCmd) else { return nil }
        return AURPHeader(
            connectionID: connID,
            sequenceNumber: seq,
            commandCode: cmd,
            flags: AURPFlags(rawValue: rawFlags)
        )
    }

    /// Next AURP sequence number (1...65535 wrapping 65535 -> 1; 0 is unsequenced).
    public static func nextSequence(_ current: UInt16) -> UInt16 {
        current == UInt16.max ? 1 : current + 1
    }

    /// Previous AURP sequence number in 1...65535 ring.
    public static func prevSequence(_ current: UInt16) -> UInt16 {
        current <= 1 ? UInt16.max : current - 1
    }
}

// MARK: - Route & Event Tuples (RI-Rsp, GZN-Rsp, RI-Upd)

/// A network route tuple in `RI-Rsp` / `GZN-Rsp` (and embedded in `RI-Upd` events).
public struct AURPRouteTuple: Equatable, Hashable, Sendable {
    public let rangeStart: UInt16
    public let rangeEnd: UInt16
    public let isExtended: Bool
    public let distance: UInt8

    public init(rangeStart: UInt16, rangeEnd: UInt16, isExtended: Bool = true, distance: UInt8 = 1) {
        self.rangeStart = rangeStart
        self.rangeEnd = isExtended ? max(rangeStart, rangeEnd) : rangeStart
        self.isExtended = isExtended
        self.distance = distance & 0x7F
    }

    public init(nonExtendedNetwork: UInt16, distance: UInt8 = 1) {
        self.rangeStart = nonExtendedNetwork
        self.rangeEnd = nonExtendedNetwork
        self.isExtended = false
        self.distance = distance & 0x7F
    }

    public var networkRange: AppleTalkNetworkRange {
        AppleTalkNetworkRange(start: rangeStart, end: rangeEnd)
    }

    /// Encode as an `RI-Rsp` / `GZN-Rsp` tuple:
    /// - Nonextended (3 bytes): `[net:2][dist:1]`
    /// - Extended (6 bytes):    `[start:2][0x80|dist:1][end:2][0x00:1]`
    public func encodeResponseTuple() -> Data {
        var data = Data(capacity: isExtended ? 6 : 3)
        data.appendUInt16BE(rangeStart)
        if isExtended {
            data.append(0x80 | (distance & 0x7F))
            data.appendUInt16BE(rangeEnd)
            data.append(0x00)
        } else {
            data.append(distance & 0x7F)
        }
        return data
    }

    /// Decode all route tuples in an `RI-Rsp` or `GZN-Rsp` body, returning `nil` if the body
    /// violates RFC 1504 / `AIR 3.0.1` framing (`data.count % 3 != 0` or truncated extended tuple).
    ///
    /// Verified in `Apple Internet Router 3.0.1` `Router` `CODE:1` `RTMPOSTNETFUNC` (`0x5f78..0x5f9c`),
    /// which aborts with error `-1100` whenever `dataLen % 3 != 0`.
    public static func decodeResponseTuplesStrict(_ data: Data) -> [AURPRouteTuple]? {
        guard data.count % 3 == 0 else { return nil }
        var tuples: [AURPRouteTuple] = []
        let base = data.startIndex
        var offset = 0
        while offset < data.count {
            guard offset + 3 <= data.count else { return nil }
            let start = (UInt16(data[base + offset]) << 8) | UInt16(data[base + offset + 1])
            let distByte = data[base + offset + 2]
            let isRange = (distByte & 0x80) != 0
            let dist = distByte & 0x7F
            if isRange {
                guard offset + 6 <= data.count else { return nil }
                let end = (UInt16(data[base + offset + 3]) << 8) | UInt16(data[base + offset + 4])
                // Byte offset+5 is the trailing range byte in RI-Rsp (AIR CODE:1 0x6090 skips it).
                tuples.append(AURPRouteTuple(rangeStart: start, rangeEnd: end, isExtended: true, distance: dist))
                offset += 6
            } else {
                tuples.append(AURPRouteTuple(nonExtendedNetwork: start, distance: dist))
                offset += 3
            }
        }
        return tuples
    }

    /// Decode all route tuples in an `RI-Rsp` or `GZN-Rsp` body (returns `[]` on invalid `len % 3 != 0`).
    public static func decodeResponseTuples(_ data: Data) -> [AURPRouteTuple] {
        decodeResponseTuplesStrict(data) ?? []
    }
}

/// Kind of change reported by one event tuple of a Routing Information Update (RFC 1504).
public enum AURPEventCode: UInt8, Sendable, Equatable {
    case null = 0
    case netAdded = 1
    case netDeleted = 2
    case netRouteChange = 3
    case netDistChange = 4
    case netZoneChange = 5
}

/// An event tuple in an `RI-Upd` packet (RFC 1504 pp. 50–51).
public struct AURPEventTuple: Equatable, Sendable {
    public let eventCode: AURPEventCode
    public let route: AURPRouteTuple?

    public init(eventCode: AURPEventCode, route: AURPRouteTuple? = nil) {
        self.eventCode = eventCode
        self.route = route
    }

    public static let nullEvent = AURPEventTuple(eventCode: .null, route: nil)

    /// Encode as an `RI-Upd` event tuple:
    /// - Null (1 byte):         `[0x00]`
    /// - Nonextended (4 bytes): `[ev:1][net:2][dist:1]`
    /// - Extended (6 bytes):    `[ev:1][start:2][0x80|dist:1][end:2]`
    public func encode() -> Data {
        if eventCode == .null || route == nil {
            return Data([AURPEventCode.null.rawValue])
        }
        let r = route!
        var data = Data(capacity: r.isExtended ? 6 : 4)
        data.append(eventCode.rawValue)
        data.appendUInt16BE(r.rangeStart)
        if r.isExtended {
            data.append(0x80 | (r.distance & 0x7F))
            data.appendUInt16BE(r.rangeEnd)
        } else {
            data.append(r.distance & 0x7F)
        }
        return data
    }

    public static func decodeAll(_ data: Data) -> [AURPEventTuple] {
        var result: [AURPEventTuple] = []
        let base = data.startIndex
        var offset = 0
        while offset < data.count {
            guard let ev = AURPEventCode(rawValue: data[base + offset]) else { break }
            if ev == .null {
                result.append(.nullEvent)
                offset += 1
                continue
            }
            guard offset + 4 <= data.count else { break }
            let start = (UInt16(data[base + offset + 1]) << 8) | UInt16(data[base + offset + 2])
            let distByte = data[base + offset + 3]
            let isRange = (distByte & 0x80) != 0
            let dist = distByte & 0x7F
            if isRange {
                guard offset + 6 <= data.count else { break }
                let end = (UInt16(data[base + offset + 4]) << 8) | UInt16(data[base + offset + 5])
                result.append(AURPEventTuple(
                    eventCode: ev,
                    route: AURPRouteTuple(rangeStart: start, rangeEnd: end, isExtended: true, distance: dist)
                ))
                offset += 6
            } else {
                result.append(AURPEventTuple(
                    eventCode: ev,
                    route: AURPRouteTuple(nonExtendedNetwork: start, distance: dist)
                ))
                offset += 4
            }
        }
        return result
    }
}

// MARK: - Zone Tuples & Zone Payloads (ZI-Req, ZI-Rsp, GZN, GDZL)

/// One network number and the name of a zone on it, as carried in Zone Information packets (RFC 1504).
public struct AURPZoneTuple: Equatable, Hashable, Sendable {
    public let network: UInt16
    public let zoneName: String

    public init(network: UInt16, zoneName: String) {
        self.network = network
        self.zoneName = zoneName
    }
}

/// Decoded AURP command body (follows the 8-byte `AURPHeader`).
public enum AURPCommand: Equatable, Sendable {
    case openReq(version: UInt16, options: [Data])
    case openRsp(updateRateOrError: Int16, options: [Data])
    case riReq
    case riRsp(routes: [AURPRouteTuple])
    case riAck
    case riUpd(events: [AURPEventTuple])
    case routerDown(errorCode: Int16)
    case ziReq(networks: [UInt16])
    case ziRsp(isExtended: Bool, declaredCount: UInt16, tuples: [AURPZoneTuple])
    case gznReq(zoneName: String)
    case gznRsp(zoneName: String, totalTupleCount: Int16, routes: [AURPRouteTuple])
    case gdzlReq(startIndex: UInt16)
    case gdzlRsp(startIndex: Int16, zones: [String])
    case tickle
    case tickleAck

    public var commandCode: AURPCommandCode {
        switch self {
        case .openReq: return .openReq
        case .openRsp: return .openRsp
        case .riReq: return .riReq
        case .riRsp: return .riRsp
        case .riAck: return .riAck
        case .riUpd: return .riUpd
        case .routerDown: return .routerDown
        case .ziReq, .gznReq, .gdzlReq: return .zoneReq
        case .ziRsp, .gznRsp, .gdzlRsp: return .zoneRsp
        case .tickle: return .tickle
        case .tickleAck: return .tickleAck
        }
    }

    public func encodeBody() -> Data {
        switch self {
        case .openReq(let version, let options):
            var data = Data()
            data.appendUInt16BE(version)
            data.append(UInt8(min(255, options.count)))
            for opt in options.prefix(255) {
                data.append(UInt8(min(255, opt.count)))
                data.append(opt.prefix(255))
            }
            return data

        case .openRsp(let updateRateOrError, let options):
            var data = Data()
            data.appendUInt16BE(UInt16(bitPattern: updateRateOrError))
            data.append(UInt8(min(255, options.count)))
            for opt in options.prefix(255) {
                data.append(UInt8(min(255, opt.count)))
                data.append(opt.prefix(255))
            }
            return data

        case .riReq, .riAck, .tickle, .tickleAck:
            return Data()

        case .riRsp(let routes):
            var data = Data()
            for r in routes {
                data.append(r.encodeResponseTuple())
            }
            return data

        case .riUpd(let events):
            var data = Data()
            for e in events {
                data.append(e.encode())
            }
            return data

        case .routerDown(let errorCode):
            var data = Data(capacity: 2)
            data.appendUInt16BE(UInt16(bitPattern: errorCode))
            return data

        case .ziReq(let networks):
            var data = Data(capacity: 2 + networks.count * 2)
            data.appendUInt16BE(AURPZoneSubcode.zoneInfoNonExtended.rawValue)
            for net in networks {
                data.appendUInt16BE(net)
            }
            return data

        case .ziRsp(let isExtended, let declaredCount, let tuples):
            var data = Data()
            let subcode: AURPZoneSubcode = isExtended ? .zoneInfoExtended : .zoneInfoNonExtended
            data.appendUInt16BE(subcode.rawValue)
            data.appendUInt16BE(declaredCount)
            for t in tuples {
                let bytes = AppleTalkNameCodec.encode(t.zoneName)
                data.appendUInt16BE(t.network)
                data.append(UInt8(bytes.count & 0x7F))
                data.append(contentsOf: bytes)
            }
            return data

        case .gznReq(let zoneName):
            var data = Data()
            data.appendUInt16BE(AURPZoneSubcode.getZonesNet.rawValue)
            let bytes = AppleTalkNameCodec.encode(zoneName)
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
            return data

        case .gznRsp(let zoneName, let totalTupleCount, let routes):
            var data = Data()
            data.appendUInt16BE(AURPZoneSubcode.getZonesNet.rawValue)
            let bytes = AppleTalkNameCodec.encode(zoneName)
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
            data.appendUInt16BE(UInt16(bitPattern: totalTupleCount))
            for r in routes {
                data.append(r.encodeResponseTuple())
            }
            return data

        case .gdzlReq(let startIndex):
            var data = Data(capacity: 4)
            data.appendUInt16BE(AURPZoneSubcode.getDomainZoneList.rawValue)
            data.appendUInt16BE(startIndex)
            return data

        case .gdzlRsp(let startIndex, let zones):
            var data = Data()
            data.appendUInt16BE(AURPZoneSubcode.getDomainZoneList.rawValue)
            data.appendUInt16BE(UInt16(bitPattern: startIndex))
            for z in zones {
                let bytes = AppleTalkNameCodec.encode(z)
                data.append(UInt8(bytes.count))
                data.append(contentsOf: bytes)
            }
            return data
        }
    }

    public static func decode(commandCode: AURPCommandCode, body: Data) -> AURPCommand? {
        let base = body.startIndex
        switch commandCode {
        case .openReq:
            guard body.count >= 3 else { return nil }
            let version = (UInt16(body[base]) << 8) | UInt16(body[base + 1])
            let optCount = Int(body[base + 2])
            let options = decodeOptions(from: body, start: 3, count: optCount)
            return .openReq(version: version, options: options)

        case .openRsp:
            guard body.count >= 3 else { return nil }
            let rawRate = (UInt16(body[base]) << 8) | UInt16(body[base + 1])
            let optCount = Int(body[base + 2])
            let options = decodeOptions(from: body, start: 3, count: optCount)
            return .openRsp(updateRateOrError: Int16(bitPattern: rawRate), options: options)

        case .riReq:
            return .riReq

        case .riRsp:
            // AIR 3.0.1 CODE:1 RTMPOSTNETFUNC (0x5f78..0x5f9c): reject bodies where len % 3 != 0.
            guard let routes = AURPRouteTuple.decodeResponseTuplesStrict(body) else { return nil }
            return .riRsp(routes: routes)

        case .riAck:
            return .riAck

        case .riUpd:
            return .riUpd(events: AURPEventTuple.decodeAll(body))

        case .routerDown:
            guard body.count >= 2 else { return nil }
            let raw = (UInt16(body[base]) << 8) | UInt16(body[base + 1])
            return .routerDown(errorCode: Int16(bitPattern: raw))

        case .zoneReq:
            guard body.count >= 2 else { return nil }
            let rawSub = (UInt16(body[base]) << 8) | UInt16(body[base + 1])
            guard let sub = AURPZoneSubcode(rawValue: rawSub) else { return nil }
            switch sub {
            case .zoneInfoNonExtended, .zoneInfoExtended:
                // AIR 3.0.1 CODE:3 RouteReceive (0x51a4..0x51ca): subcodes 1 and 2 are both
                // accepted identically on Zone-Req and carry a list of 2-byte network numbers.
                var nets: [UInt16] = []
                var offset = 2
                while offset + 2 <= body.count {
                    let net = (UInt16(body[base + offset]) << 8) | UInt16(body[base + offset + 1])
                    nets.append(net)
                    offset += 2
                }
                return .ziReq(networks: nets)
            case .getZonesNet:
                guard body.count >= 3 else { return nil }
                let len = Int(body[base + 2])
                guard len <= AURPConstants.maxZoneNameLength, 3 + len <= body.count else { return nil }
                let name = AppleTalkNameCodec.decode(body[(base + 3)..<(base + 3 + len)])
                return .gznReq(zoneName: name)
            case .getDomainZoneList:
                guard body.count >= 4 else { return nil }
                let startIndex = (UInt16(body[base + 2]) << 8) | UInt16(body[base + 3])
                return .gdzlReq(startIndex: startIndex)
            }

        case .zoneRsp:
            guard body.count >= 2 else { return nil }
            let rawSub = (UInt16(body[base]) << 8) | UInt16(body[base + 1])
            guard let sub = AURPZoneSubcode(rawValue: rawSub) else { return nil }
            switch sub {
            case .zoneInfoNonExtended, .zoneInfoExtended:
                guard body.count >= 4 else { return nil }
                let count = (UInt16(body[base + 2]) << 8) | UInt16(body[base + 3])
                let isExtended = (sub == .zoneInfoExtended)
                guard let tuples = decodeZoneTuples(
                    from: body,
                    start: 4,
                    isExtended: isExtended,
                    declaredCount: count
                ) else { return nil }
                return .ziRsp(
                    isExtended: isExtended,
                    declaredCount: count,
                    tuples: tuples
                )
            case .getZonesNet:
                guard body.count >= 3 else { return nil }
                let len = Int(body[base + 2])
                guard len <= AURPConstants.maxZoneNameLength, 3 + len + 2 <= body.count else { return nil }
                let name = AppleTalkNameCodec.decode(body[(base + 3)..<(base + 3 + len)])
                let countOff = base + 3 + len
                let rawCount = (UInt16(body[countOff]) << 8) | UInt16(body[countOff + 1])
                let tupleSlice = Data(body[(countOff + 2)..<body.endIndex])
                guard let routes = AURPRouteTuple.decodeResponseTuplesStrict(tupleSlice) else { return nil }
                return .gznRsp(zoneName: name, totalTupleCount: Int16(bitPattern: rawCount), routes: routes)
            case .getDomainZoneList:
                guard body.count >= 4 else { return nil }
                let rawStart = (UInt16(body[base + 2]) << 8) | UInt16(body[base + 3])
                let startIndex = Int16(bitPattern: rawStart)
                var zones: [String] = []
                if startIndex >= 0 {
                    var offset = 4
                    while offset < body.count {
                        let len = Int(body[base + offset])
                        offset += 1
                        guard len > 0, len <= AURPConstants.maxZoneNameLength, offset + len <= body.count else { break }
                        let name = AppleTalkNameCodec.decode(body[(base + offset)..<(base + offset + len)])
                        zones.append(name)
                        offset += len
                    }
                }
                return .gdzlRsp(startIndex: startIndex, zones: zones)
            }

        case .tickle:
            return .tickle

        case .tickleAck:
            return .tickleAck
        }
    }

    private static func decodeOptions(from body: Data, start: Int, count: Int) -> [Data] {
        var opts: [Data] = []
        let base = body.startIndex
        var offset = start
        for _ in 0..<count {
            guard offset < body.count else { break }
            let len = Int(body[base + offset])
            offset += 1
            guard offset + len <= body.count else { break }
            opts.append(Data(body[(base + offset)..<(base + offset + len)]))
            offset += len
        }
        return opts
    }

    /// Decode `ZI-Rsp` tuples supporting both long tuples (`[net:2][len:1][name]`) and
    /// RFC 1504 p. 53 optimized offset tuples (`[net:2][0x8000 | offset:2]`, where `offset`
    /// is relative to byte 6 of the ZI-Rsp body — the length byte of the first zone name).
    ///
    /// Verified against `AIR 3.0.1` `CODE:1` `RTMPOSTZONEFUNC` (`0x6ce8`), `RTMPOSTEXTZONEFUNC`
    /// (`0x6f72`), and `ZMPROCZITUPLESFUNC` (`0x77ee`):
    /// - Subcode `1` (`isExtended == false`): `declaredCount` is the exact per-packet tuple count;
    ///   early-exits when `declaredCount == 0` and stops after `declaredCount` tuples.
    /// - Subcode `2` (`isExtended == true`): `declaredCount` is the **total** zone count for that
    ///   network across all packets, so all tuples present in this packet are decoded.
    /// - Rejects any zone name whose length exceeds 32 bytes (`-1200` in `RTMPOSTZONEFUNC`).
    private static func decodeZoneTuples(
        from body: Data,
        start: Int,
        isExtended: Bool,
        declaredCount: UInt16
    ) -> [AURPZoneTuple]? {
        if !isExtended && declaredCount == 0 {
            return []
        }
        var tuples: [AURPZoneTuple] = []
        let base = body.startIndex
        let firstZoneLengthByteOffset = start + 2 // 2B subcode + 2B count + 2B first network number = 6
        var offset = start

        while offset + 3 <= body.count {
            if !isExtended && tuples.count >= Int(declaredCount) {
                break
            }
            let net = (UInt16(body[base + offset]) << 8) | UInt16(body[base + offset + 1])
            let flagOrLen = body[base + offset + 2]
            if (flagOrLen & 0x80) == 0 {
                let len = Int(flagOrLen)
                // AIR 3.0.1 CODE:1 RTMPOSTZONEFUNC (0x6ce8): reject zone string lengths > 32 (-1200).
                guard len <= AURPConstants.maxZoneNameLength else { return nil }
                guard offset + 3 + len <= body.count else { break }
                let name = AppleTalkNameCodec.decode(body[(base + offset + 3)..<(base + offset + 3 + len)])
                if !name.isEmpty {
                    tuples.append(AURPZoneTuple(network: net, zoneName: name))
                }
                offset += 3 + len
            } else {
                // Optimized tuple: 15-bit offset from length byte of first zone name
                guard offset + 4 <= body.count else { break }
                let relOffset = Int(((UInt16(flagOrLen) << 8) | UInt16(body[base + offset + 3])) & 0x7FFF)
                let targetLenPos = firstZoneLengthByteOffset + relOffset
                if targetLenPos < body.count {
                    let targetLen = Int(body[base + targetLenPos] & 0x7F)
                    guard targetLen <= AURPConstants.maxZoneNameLength else { return nil }
                    if targetLenPos + 1 + targetLen <= body.count {
                        let name = AppleTalkNameCodec.decode(
                            body[(base + targetLenPos + 1)..<(base + targetLenPos + 1 + targetLen)]
                        )
                        if !name.isEmpty {
                            tuples.append(AURPZoneTuple(network: net, zoneName: name))
                        }
                    }
                }
                offset += 4
            }
        }
        return tuples
    }
}

// MARK: - Complete AURP Wire Packet

/// A whole AURP datagram: the domain header, then either a tunnelled DDP packet or an AURP command (RFC
/// 1504).
public struct AURPPacket: Equatable, Sendable {
    public enum Body: Equatable, Sendable {
        case appleTalkDDP(Data)
        case routing(AURPHeader, AURPCommand)
    }

    public let domainHeader: AURPDomainHeader
    public let body: Body

    public init(domainHeader: AURPDomainHeader, body: Body) {
        self.domainHeader = domainHeader
        self.body = body
    }

    public static func appleTalkDDP(
        destinationDI: AURPDomainIdentifier,
        sourceDI: AURPDomainIdentifier,
        ddpBytes: Data
    ) -> AURPPacket {
        AURPPacket(
            domainHeader: AURPDomainHeader(
                destinationDI: destinationDI,
                sourceDI: sourceDI,
                packetType: AURPConstants.packetTypeAppleTalkDDP
            ),
            body: .appleTalkDDP(ddpBytes)
        )
    }

    public static func routing(
        destinationDI: AURPDomainIdentifier,
        sourceDI: AURPDomainIdentifier,
        connectionID: UInt16,
        sequenceNumber: UInt16,
        flags: AURPFlags = [],
        command: AURPCommand
    ) -> AURPPacket {
        let hdr = AURPHeader(
            connectionID: connectionID,
            sequenceNumber: sequenceNumber,
            commandCode: command.commandCode,
            flags: flags
        )
        return AURPPacket(
            domainHeader: AURPDomainHeader(
                destinationDI: destinationDI,
                sourceDI: sourceDI,
                packetType: AURPConstants.packetTypeAURP
            ),
            body: .routing(hdr, command)
        )
    }

    public func encode() -> Data {
        var data = domainHeader.encode()
        switch body {
        case .appleTalkDDP(let ddpBytes):
            data.append(ddpBytes)
        case .routing(let header, let command):
            data.append(header.encode())
            data.append(command.encodeBody())
        }
        return data
    }

    public static func decode(_ data: Data) -> AURPPacket? {
        guard let (domHdr, payloadOffset) = AURPDomainHeader.decode(data),
              domHdr.version == AURPConstants.domainHeaderVersion else {
            return nil
        }
        let base = data.startIndex
        switch domHdr.packetType {
        case AURPConstants.packetTypeAppleTalkDDP:
            let ddpBytes = Data(data[(base + payloadOffset)..<data.endIndex])
            return AURPPacket(domainHeader: domHdr, body: .appleTalkDDP(ddpBytes))

        case AURPConstants.packetTypeAURP:
            guard let aurpHdr = AURPHeader.decode(from: data, at: payloadOffset) else { return nil }
            let cmdBody = Data(data[(base + payloadOffset + AURPHeader.size)..<data.endIndex])
            guard let cmd = AURPCommand.decode(commandCode: aurpHdr.commandCode, body: cmdBody) else {
                return nil
            }
            return AURPPacket(domainHeader: domHdr, body: .routing(aurpHdr, cmd))

        default:
            return nil
        }
    }
}

// MARK: - Private Data Helper

private extension Data {
    mutating func appendUInt16BE(_ value: UInt16) {
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }
}
