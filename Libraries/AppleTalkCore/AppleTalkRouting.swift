// AppleTalkRouting.swift
// AppleTalkCore
//
// AppleTalk Phase 2 Router & Zone Discovery:
// - RTMP (Inside AppleTalk 2nd Ed., Ch. 5): RTMP Request/Data/Response parsing & building
// - ZIP  (Inside AppleTalk 2nd Ed., Ch. 8): Extended GetNetInfo + ATP GetMyZone / GetZoneList / GetLocalZones
// - ELAP zone multicast address hashing (Inside AppleTalk 2nd Ed., Ch. 3 & Ch. 8)
// - High-level router & zone list discovery over any AppleTalkDatagramIO

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Network Range & Router State

/// An AppleTalk extended network number range (`start...end`).
/// On non-extended Phase 1 networks, `start == end == routerNet`.
public struct AppleTalkNetworkRange: Equatable, Hashable, Sendable {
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

public enum RTMPConstants {
    public static let socket: UInt8 = 1
    public static let dataProtocolType: UInt8 = 1
    public static let requestProtocolType: UInt8 = 5
    public static let requestFunction: UInt8 = 0x01
    public static let routeDataRequestSplitHorizon: UInt8 = 0x02
    public static let routeDataRequestNoSplitHorizon: UInt8 = 0x03
    public static let version: UInt8 = 0x82
    /// Standard RTMP aging interval (~50s; routers broadcast every 10s).
    public static let agingTimeout: TimeInterval = 50.0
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

public enum RTMPBuilder {
    /// 1-byte RTMP Request (`0x01`), sent via DDP type 5 to `(0, 0xFF, socket 1)`.
    public static func requestPacket() -> Data {
        Data([RTMPConstants.requestFunction])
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
}

public enum RTMPParser {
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

public enum ZIPConstants {
    public static let socket: UInt8 = 6
    public static let ddpProtocolType: UInt8 = 6

    // DDP-based ZIP functions (DDP type 6, socket 6)
    public static let getNetInfoRequest: UInt8 = 5
    public static let getNetInfoReply: UInt8 = 6

    // ATP-based ZIP functions (DDP type 3, socket 6, userBytes[0])
    public static let atpGetMyZone: UInt8 = 7
    public static let atpGetZoneList: UInt8 = 8
    public static let atpGetLocalZones: UInt8 = 9

    // GetNetInfo Reply flags (byte 1)
    public static let flagZoneInvalid: UInt8 = 0x80
    public static let flagUseBroadcast: UInt8 = 0x40
    public static let flagOnlyOneZone: UInt8 = 0x20

    // ATP control bits
    static let atpControlTReqALO: UInt8 = 0x40 // TReq, XO=0 (At-Least-Once)
    static let atpControlTypeMask: UInt8 = 0xC0
    static let atpControlTResp: UInt8 = 0x80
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

public enum ZIPBuilder {
    /// Build a ZIP `GetNetInfo` Request (`DDP type = 6`, `destSocket = 6`).
    /// Per Inside AppleTalk Ch. 8: byte 0 = 0x05, bytes 1..5 = five 0x00 bytes,
    /// byte 6 = zoneNameLen, bytes 7.. = zoneName.
    public static func getNetInfoRequest(zoneName: String = "") -> Data {
        var data = Data()
        data.append(ZIPConstants.getNetInfoRequest)
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00]) // 5 reserved zero bytes
        let zoneBytes = Array(zoneName.utf8.prefix(NBPConstants.maxNameLength))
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

        let reqBytes = Array(requestedZoneName.utf8.prefix(NBPConstants.maxNameLength))
        data.append(UInt8(reqBytes.count))
        data.append(contentsOf: reqBytes)

        data.append(UInt8(min(multicastAddress.count, 255)))
        data.append(contentsOf: multicastAddress.prefix(255))

        if (flags & ZIPConstants.flagZoneInvalid) != 0 {
            let defBytes = Array((defaultZoneName ?? "").utf8.prefix(NBPConstants.maxNameLength))
            data.append(UInt8(defBytes.count))
            data.append(contentsOf: defBytes)
        }
        return data
    }

    /// Build an 8-byte ATP At-Least-Once `TReq` packet for ZIP `GetMyZone` (7), `GetZoneList` (8),
    /// or `GetLocalZones` (9), sent via `DDP type = 3` (ATP) to `A-ROUTER` on socket `6` (ZIS).
    public static func atpQueryPacket(function: UInt8, transactionID: UInt16, startIndex: UInt16 = 0) -> Data {
        var data = Data(capacity: 8)
        data.append(ZIPConstants.atpControlTReqALO) // 0x40: TReq, XO=0 (ALO)
        data.append(0x01) // bitmap: expect 1 response packet
        data.append(UInt8((transactionID >> 8) & 0xFF))
        data.append(UInt8(transactionID & 0xFF))
        data.append(function)
        data.append(0x00)
        data.append(UInt8((startIndex >> 8) & 0xFF))
        data.append(UInt8(startIndex & 0xFF))
        return data
    }

    /// Build an ATP `TResp` packet for ZIP `GetMyZone` / `GetZoneList` — primarily for testing.
    public static func atpQueryReplyPacket(
        transactionID: UInt16,
        isLastPacket: Bool,
        zones: [String]
    ) -> Data {
        var data = Data()
        data.append(0x90) // TResp + EOM
        data.append(0x00) // seqNum 0
        data.append(UInt8((transactionID >> 8) & 0xFF))
        data.append(UInt8(transactionID & 0xFF))
        data.append(isLastPacket ? 0x01 : 0x00)
        data.append(0x00)
        let count = UInt16(min(zones.count, Int(UInt16.max)))
        data.append(UInt8((count >> 8) & 0xFF))
        data.append(UInt8(count & 0xFF))
        for zone in zones {
            let bytes = Array(zone.utf8.prefix(NBPConstants.maxNameLength))
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        return data
    }
}

public enum ZIPParser {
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
        let requestedZone = String(decoding: data[offset..<(offset + reqZoneLen)], as: UTF8.self)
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
                defaultZone = String(decoding: data[offset..<(offset + defLen)], as: UTF8.self)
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
        guard data.count >= 8 else { return nil }
        let base = data.startIndex
        guard (data[base] & ZIPConstants.atpControlTypeMask) == ZIPConstants.atpControlTResp else {
            return nil
        }

        let tid = (UInt16(data[base + 2]) << 8) | UInt16(data[base + 3])
        let lastFlag = data[base + 4] != 0
        let count = (UInt16(data[base + 6]) << 8) | UInt16(data[base + 7])

        var zones: [String] = []
        zones.reserveCapacity(Int(count))
        var offset = base + 8
        for _ in 0..<Int(count) {
            guard offset < data.endIndex else { break }
            let len = Int(data[offset])
            offset += 1
            guard offset + len <= data.endIndex else { break }
            let name = String(decoding: data[offset..<(offset + len)], as: UTF8.self)
            offset += len
            if !name.isEmpty {
                zones.append(name)
            }
        }

        return ZIPATPQueryResponse(
            transactionID: tid,
            isLastPacket: lastFlag,
            count: count,
            zones: zones
        )
    }
}

// MARK: - ELAP Zone Multicast Hashing (Inside AppleTalk Ch. 3 & Ch. 8)

public enum ZIPZoneMulticast {
    /// Compute the 16-bit DDP checksum over the uppercased zone name bytes (excluding length byte).
    public static func ddpChecksum(for zoneName: String) -> UInt16 {
        var cksum: UInt16 = 0
        for byte in zoneName.uppercased().utf8 {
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

public enum AppleTalkZoneDiscovery {
    /// Probe the local network for an AppleTalk router via ZIP `GetNetInfo` and RTMP Request,
    /// then fetch `GetMyZone` (if needed) and paginated `GetZoneList` from `A-ROUTER`.
    /// Fast on zoneless networks (~450ms total timeout with 1 retry).
    public static func discoverRouterAndZones(
        io: AppleTalkDatagramIO,
        replySocket: UInt8,
        probeTimeout: Duration = .milliseconds(450),
        queryTimeout: Duration = .milliseconds(1200)
    ) async -> AppleTalkZoneDiscoveryResult {
        guard let router = await probeRouter(io: io, replySocket: replySocket, timeout: probeTimeout) else {
            return .noRouter
        }
        return await fetchZones(from: router, io: io, replySocket: replySocket, timeout: queryTimeout)
    }

    /// Probe for `A-ROUTER` using ZIP `GetNetInfo` (DDP type 6, socket 6) and RTMP Request (DDP type 5, socket 1).
    public static func probeRouter(
        io: AppleTalkDatagramIO,
        replySocket: UInt8,
        timeout: Duration = .milliseconds(450)
    ) async -> AppleTalkRouterInfo? {
        let gniReq = ZIPBuilder.getNetInfoRequest(zoneName: "")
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

            if let datagram = try? await io.readDDP() {
                if datagram.protocolType == ZIPConstants.ddpProtocolType,
                   let reply = ZIPParser.parseGetNetInfoReply(datagram.payload),
                   reply.requestedZoneName.isEmpty,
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
            } else {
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
        io: AppleTalkDatagramIO,
        replySocket: UInt8,
        timeout: Duration = .milliseconds(1200)
    ) async -> AppleTalkZoneDiscoveryResult {
        var myZone = router.defaultZone

        // Fallback to ATP GetMyZone (function 7) if we only learned router via RTMP
        if myZone == nil {
            if let resp = await sendZIPATPQuery(
                function: ZIPConstants.atpGetMyZone,
                startIndex: 0,
                router: router.address,
                io: io,
                replySocket: replySocket,
                timeout: timeout / 2
            ), let first = resp.zones.first {
                myZone = first
            }
        }

        // Paginate ATP GetZoneList (function 8) starting at 1-based index 1
        var seenLower = Set<String>()
        var allZones: [String] = []
        var startIndex: UInt16 = 1
        let maxPages = 64

        for _ in 0..<maxPages {
            guard !Task.isCancelled else { break }
            guard let resp = await sendZIPATPQuery(
                function: ZIPConstants.atpGetZoneList,
                startIndex: startIndex,
                router: router.address,
                io: io,
                replySocket: replySocket,
                timeout: timeout / 2
            ) else {
                break
            }

            for z in resp.zones {
                let key = z.lowercased()
                if seenLower.insert(key).inserted {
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
        if let myZone, !myZone.isEmpty, seenLower.insert(myZone.lowercased()).inserted {
            allZones.append(myZone)
        }

        allZones.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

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
        io: AppleTalkDatagramIO,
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

            if let datagram = try? await io.readDDP() {
                if datagram.protocolType == DDPConstants.protocolATP,
                   datagram.sourceSocket == ZIPConstants.socket,
                   let parsed = ZIPParser.parseATPQueryReply(datagram.payload),
                   parsed.transactionID == tid {
                    return parsed
                }
            } else {
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
        return nil
    }
}
