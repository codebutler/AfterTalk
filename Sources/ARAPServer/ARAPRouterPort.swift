// ARAPRouterPort.swift
// ARAPServer
//
// Pure-Swift, WASI-safe `RouterPort` implementation and authentic Apple
// `OTLib$ServerFwd` DDP/RTMP/NBP packet forwarder bridging ARAP dial-in
// sessions into AfterTalk's Phase 2 `AppleTalkRouter`.
//
// Each authenticated dial-in Macintosh receives a unique virtual AppleTalk node
// ID (`2...254`) on the configured ARAP virtual network (e.g. network `500`,
// zone `"Dial-In"`). Outbound and inbound packets pass through `ARAPServerForwarder`
// enforcing `OTLib_ServerFwd.pef` rules:
// - Drop outbound RTMP broadcasts (`destNode == 0xFF && ddpType == 1`)
// - Suppress echoes back to the originating dial-in client (DDP & NBP tuple)
// - Rewrite outbound NBP `BrRq (1)` -> `LkUp (2)` and zone -> `"*"` (filtering
//   by allowed zone table)
// - Rewrite inbound NBP `BrRq`/`LkUp` broadcasts to `BrRq (1)` addressed to the
//   router and replace empty/`"*"` zone with the server's local zone.
//
// Authoritative Specifications & Verified Binary Citations:
// - Apple Open Transport Remote Access 3.1.3 (`OpenTpt Remote Access`, resource
//   `cd21` #21 `OTLib$ServerFwd`, `OTLib_ServerFwd.pef`, PowerPC PEF,
//   SHA-256 `f24030e7...`):
//   - Outbound Network -> Client filter: `FUN_10003e28` (RTMP broadcast drop),
//     `FUN_10004f90` (echo suppression), `FUN_10003fe4` (NBP `BrRq` -> `LkUp`
//     & zone -> `"*"`), `FUN_10004350`, `FUN_100043bc`, `FUN_100049b8`.
//   - Inbound Client -> Network filter: `FUN_10003bf4`, `FUN_10004604`
//     (NBP `BrRq`/`LkUp` -> router `BrRq`, empty/`"*"` zone -> server `localZone`).
// - Apple Computer, "Inside AppleTalk, Second Edition" (1990), Ch. 4 (DDP),
//   Ch. 5 (RTMP), Ch. 7 (NBP), Ch. 8 (ZIP).

import Foundation
import Logging
public import AppleTalkCore
public import AppleTalkRouter
import Utilities

private let arapPortLogger = Logger(label: "com.codebutler.aftertalk.arap.port")

// MARK: - Authentic `OTLib$ServerFwd` Packet Filter & NBP Rewriter (`OTLib_ServerFwd.pef`)

/// Pure-Swift, deterministic DDP/RTMP/NBP packet filter and NBP rewriter implementing
/// Apple's `OTLib_ServerFwd.pef` (`FUN_10003bf4`, `FUN_10003e28`, `FUN_10003fe4`,
/// `FUN_10004604`, `FUN_100049b8`, `FUN_10004f90`).
///
/// Operates directly on `DDPDatagram` values without regular expressions (strict binary
/// bounds-checked NBP tuple parsing per *Inside AppleTalk, 2nd Ed.* Ch. 7).
public enum ARAPServerForwarder {
    /// Maximum DDP payload length (`586` bytes = `599` max Long DDP - `13` header bytes,
    /// `OTLib_ServerFwd.pef` `FUN_100049b8` drops rewritten packets `>= 600` bytes).
    public static let maxDDPPayloadLength: Int = 586

    /// Parsed wire boundaries of the first NBP tuple inside a DDP type 2 (`NBP`) payload
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 7, Fig. 7-4).
    private struct ParsedNBPPacket {
        let function: UInt8
        let tupleCount: UInt8
        let nbpID: UInt8
        let tupleNetwork: UInt16
        let tupleNode: UInt8
        let zoneLengthOffset: Int
        let zoneEndOffset: Int
        let zone: String
    }

    /// Filter and optionally rewrite an **outbound** (Network → Dial-In Client) DDP datagram
    /// per `OTLib_ServerFwd.pef` `FUN_10003e28`, `FUN_10003fe4`, `FUN_10004f90`, `FUN_100049b8`.
    ///
    /// - Parameters:
    ///   - datagram: Outbound DDP datagram from `AppleTalkRouter`.
    ///   - clientNetwork: Dial-in client's assigned AppleTalk network (`appearNet`).
    ///   - clientNode: Dial-in client's assigned AppleTalk node (`appearNode`).
    ///   - localZone: Server port's default AppleTalk zone.
    ///   - allowedZones: Known internetwork zones permitted for this dial-in client (if empty, `localZone` is used).
    /// - Returns: The forwarded (possibly rewritten) `DDPDatagram`, or `nil` if the packet MUST be dropped.
    public static func filterAndRewriteOutbound(
        _ datagram: DDPDatagram,
        clientNetwork: UInt16,
        clientNode: UInt8,
        localZone: String,
        allowedZones: [String] = []
    ) -> DDPDatagram? {
        // 1. OTLib_ServerFwd.pef FUN_10003e28: MUST drop RTMP broadcasts
        //    (destNode == 0xFF && ddpType == 1) so 10-second RTMP routing tables
        //    never flood the slow async serial link.
        if datagram.destination.node == 0xFF && datagram.protocolType == DDPConstants.protocolRTMPData {
            return nil
        }

        // 2. OTLib_ServerFwd.pef FUN_10004f90: Echo suppression — never reflect a packet
        //    whose DDP source matches the dial-in client's own assigned address.
        if matchesClientAddress(
            network: datagram.source.network,
            node: datagram.source.node,
            clientNetwork: clientNetwork,
            clientNode: clientNode
        ) {
            return nil
        }

        // 3. OTLib_ServerFwd.pef FUN_10003fe4: NBP (ddpType == 2) BrRq/LkUp filtering & rewrite.
        if datagram.protocolType == DDPConstants.protocolNBP {
            guard let parsed = parseNBPFirstTuple(datagram.payload) else {
                // Drop malformed NBP BrRq/LkUp packets (`FUN_100043bc`); pass non-BrRq/LkUp
                // (e.g. LkUp-Reply) if header is at least 2 bytes.
                if let firstByte = datagram.payload.first {
                    let fn = firstByte >> 4
                    if fn == NBPConstants.brRq || fn == NBPConstants.lookup {
                        return nil
                    }
                    return datagram
                }
                return nil
            }

            // LkUp-Reply (3) and FwdReq (4) pass through untouched (`FUN_10003fe4`).
            guard parsed.function == NBPConstants.brRq || parsed.function == NBPConstants.lookup else {
                return datagram
            }

            // Tuple echo suppression (`FUN_10004f90`): drop if NBP requester address is this client.
            if matchesClientAddress(
                network: parsed.tupleNetwork,
                node: parsed.tupleNode,
                clientNetwork: clientNetwork,
                clientNode: clientNode
            ) {
                return nil
            }

            // Zone filter (`FUN_10003fe4`): allow empty/"*" zone or any zone matching localZone
            // or the client's allowed zone table (case-insensitive per AppleTalk Table D-2).
            if !parsed.zone.isEmpty && parsed.zone != "*" && !localZone.isEmpty {
                let candidates = allowedZones.isEmpty ? [localZone] : allowedZones
                let zoneAllowed = AppleTalkNameCodec.equalsCaseInsensitive(parsed.zone, localZone)
                    || candidates.contains { AppleTalkNameCodec.equalsCaseInsensitive($0, parsed.zone) }
                guard zoneAllowed else {
                    return nil
                }
            }

            // Rewrite BrRq (1) -> LkUp (2) (`FUN_10004350`) and rewrite zone -> "*" (`FUN_100049b8`).
            guard let rewrittenPayload = rewriteNBPPayload(
                datagram.payload,
                parsed: parsed,
                newFunction: NBPConstants.lookup,
                newZone: "*"
            ) else {
                return nil
            }

            return DDPDatagram(
                source: datagram.source,
                destination: datagram.destination,
                protocolType: datagram.protocolType,
                payload: rewrittenPayload,
                hopCount: datagram.hopCount,
                checksum: 0,
                isShortHeader: false
            )
        }

        return datagram
    }

    /// Filter and optionally rewrite an **inbound** (Dial-In Client → Network) DDP datagram
    /// per `OTLib_ServerFwd.pef` `FUN_10003bf4`, `FUN_10004604`, `FUN_100049b8`.
    ///
    /// - Parameters:
    ///   - datagram: Normalized inbound DDP datagram from the dial-in client.
    ///   - routerAddress: Server / router port's AppleTalk address (`serverNet.serverNode`).
    ///   - localZone: Server port's local AppleTalk zone (replaces empty/`"*"` NBP zones).
    /// - Returns: The forwarded (possibly rewritten) `DDPDatagram`, or `nil` if malformed and dropped.
    public static func filterAndRewriteInbound(
        _ datagram: DDPDatagram,
        routerAddress: AppleTalkAddress,
        localZone: String
    ) -> DDPDatagram? {
        guard datagram.protocolType == DDPConstants.protocolNBP else {
            return datagram
        }

        guard let parsed = parseNBPFirstTuple(datagram.payload) else {
            if let firstByte = datagram.payload.first {
                let fn = firstByte >> 4
                if fn == NBPConstants.brRq || fn == NBPConstants.lookup {
                    return nil
                }
                return datagram
            }
            return nil
        }

        // Only BrRq (1) and LkUp (2) are rewritten (`FUN_10004604`); LkUp-Reply (3) passes untouched.
        guard parsed.function == NBPConstants.brRq || parsed.function == NBPConstants.lookup else {
            return datagram
        }

        // Full-network router mode (`FUN_10004604`): when BrRq or broadcast (dstNode == 0xFF),
        // direct as BrRq (1) to the local AppleTalk router and substitute server's localZone
        // if the client's NBP tuple zone is empty or "*".
        if parsed.function == NBPConstants.brRq || datagram.destination.node == 0xFF {
            let needsZoneReplace = (parsed.zone.isEmpty || parsed.zone == "*") && !localZone.isEmpty
            let targetZone = needsZoneReplace ? localZone : parsed.zone
            guard let rewrittenPayload = rewriteNBPPayload(
                datagram.payload,
                parsed: parsed,
                newFunction: NBPConstants.brRq,
                newZone: targetZone
            ) else {
                return nil
            }

            let targetDest = AppleTalkAddress(
                network: routerAddress.network,
                node: routerAddress.node,
                socket: datagram.destination.socket
            )
            return DDPDatagram(
                source: datagram.source,
                destination: targetDest,
                protocolType: datagram.protocolType,
                payload: rewrittenPayload,
                hopCount: datagram.hopCount,
                checksum: 0,
                isShortHeader: false
            )
        }

        return datagram
    }

    // MARK: - Binary NBP Tuple Parser & Rewriter (`OTLib_ServerFwd.pef` `FUN_10004350`, `FUN_100043bc`, `FUN_100049b8`)

    private static func matchesClientAddress(
        network: UInt16,
        node: UInt8,
        clientNetwork: UInt16,
        clientNode: UInt8
    ) -> Bool {
        guard clientNode != 0, node == clientNode else { return false }
        return network == clientNetwork || network == 0
    }

    /// Strictly validate and parse the header and first NBP tuple of a DDP type 2 payload
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 7 Fig. 7-4; `OTLib_ServerFwd.pef` `FUN_100043bc`).
    private static func parseNBPFirstTuple(_ payload: Data) -> ParsedNBPPacket? {
        let bytes = Array(payload)
        // Minimum: 2B NBP hdr + 5B addr/enum + 3B (three zero-length Pascal strings) = 10B.
        guard bytes.count >= 10 else { return nil }

        let fn = bytes[0] >> 4
        let tupleCount = bytes[0] & 0x0F
        let nbpID = bytes[1]

        // Tuple header: [net: 2B BE][node: 1B][socket: 1B][enumerator: 1B] at bytes[2..6].
        let tupleNet = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        let tupleNode = bytes[4]

        var cursor = 7
        // Object Pascal string
        guard cursor < bytes.count else { return nil }
        let objLen = Int(bytes[cursor])
        cursor += 1 + objLen
        guard cursor <= bytes.count else { return nil }

        // Type Pascal string
        guard cursor < bytes.count else { return nil }
        let typeLen = Int(bytes[cursor])
        cursor += 1 + typeLen
        guard cursor <= bytes.count else { return nil }

        // Zone Pascal string
        guard cursor < bytes.count else { return nil }
        let zoneLenOffset = cursor
        let zoneLen = Int(bytes[cursor])
        let zoneStart = cursor + 1
        let zoneEnd = zoneStart + zoneLen
        guard zoneEnd <= bytes.count else { return nil }

        let zone = zoneLen > 0
            ? AppleTalkNameCodec.decode(Data(bytes[zoneStart..<zoneEnd]))
            : ""

        return ParsedNBPPacket(
            function: fn,
            tupleCount: tupleCount,
            nbpID: nbpID,
            tupleNetwork: tupleNet,
            tupleNode: tupleNode,
            zoneLengthOffset: zoneLenOffset,
            zoneEndOffset: zoneEnd,
            zone: zone
        )
    }

    /// Rewrite the NBP control byte function nibble (`FUN_10004350`) and first tuple's
    /// Pascal zone string (`FUN_100049b8`), returning `nil` if the resulting payload
    /// exceeds `maxDDPPayloadLength` (586 bytes -> 599 total Long DDP).
    private static func rewriteNBPPayload(
        _ payload: Data,
        parsed: ParsedNBPPacket,
        newFunction: UInt8,
        newZone: String
    ) -> Data? {
        let encodedZone: [UInt8]
        if let macRoman = MacRomanCodec.encode(newZone) {
            encodedZone = Array(macRoman.prefix(32))
        } else {
            encodedZone = Array(newZone.utf8.prefix(32))
        }

        let bytes = Array(payload)
        var out = Data()
        out.reserveCapacity(bytes.count + encodedZone.count)

        // Byte 0: [newFunction: 4b][tupleCount: 4b], Byte 1: nbpID.
        out.append(((newFunction & 0x0F) << 4) | (parsed.tupleCount & 0x0F))
        out.append(parsed.nbpID)

        // Preserve tuple address/enum + object + type bytes unchanged up to zoneLengthOffset.
        if parsed.zoneLengthOffset > 2 {
            out.append(contentsOf: bytes[2..<parsed.zoneLengthOffset])
        }

        // Write rewritten Pascal zone string.
        out.append(UInt8(encodedZone.count))
        out.append(contentsOf: encodedZone)

        // Preserve any trailing bytes after the first tuple's zone field.
        if parsed.zoneEndOffset < bytes.count {
            out.append(contentsOf: bytes[parsed.zoneEndOffset...])
        }

        guard out.count <= maxDDPPayloadLength else {
            return nil
        }
        return out
    }
}

// MARK: - ARAP Router Port Actor

/// `RouterPort` and `ARAPSessionRouterBridge` exposing ARAP dial-in sessions as a
/// seeded Phase 2 AppleTalk network attached to `AppleTalkRouter`, with authentic
/// `OTLib_ServerFwd.pef` RTMP drop and NBP zone/function translation.
public actor ARAPRouterPort: RouterPort, ARAPSessionRouterBridge {
    private struct BoundClient {
        let sessionID: String
        let node: UInt8
        /// Own queue, so a client with a stalled link does not delay the router or other clients.
        let outbound: DialInPacketQueue<DDPDatagram>
    }

    public nonisolated let id: String
    public nonisolated let config: RouterPortConfig
    public nonisolated var isExtended: Bool { true }
    public nonisolated var supportsMulticast: Bool { false }

    /// Virtual AppleTalk network number seeded for dial-in clients.
    public nonisolated let network: UInt16
    /// Default AppleTalk zone advertised for the ARAP dial-in network.
    public nonisolated let zoneName: String
    /// Router node ID reserved on the ARAP virtual network (`1`).
    public nonisolated let routerNode: UInt8

    private var isOpen = false
    private var address: AppleTalkAddress
    private var onPacket: (@Sendable (IncomingRouterPacket) -> Void)?
    private var exportRoutesAndZones: (@Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]]))?

    private var clientsBySessionID: [String: BoundClient] = [:]
    private var sessionIDByNode: [UInt8: String] = [:]
    private var nextCandidateNode: UInt8 = 2

    public init(
        id: String = "arap:dialin",
        network: UInt16 = ARAPConstants.defaultNetwork,
        zone: String = ARAPConstants.defaultZone,
        routerNode: UInt8 = 1,
        forwardingPolicy: PortForwardingPolicy = .unrestricted
    ) {
        let safeNet = max(1, min(network, 0xFEFF))
        let safeZone = zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ARAPConstants.defaultZone
            : zone.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeRouterNode: UInt8 = (routerNode >= 1 && routerNode <= 254) ? routerNode : 1

        self.id = id
        self.network = safeNet
        self.zoneName = safeZone
        self.routerNode = safeRouterNode
        self.address = AppleTalkAddress(network: safeNet, node: safeRouterNode, socket: 0)
        self.config = RouterPortConfig(
            id: id,
            kind: .arap,
            interface: "arap",
            seedMode: .seed,
            networkRange: AppleTalkNetworkRange(start: safeNet, end: safeNet),
            zones: [safeZone],
            defaultZone: safeZone,
            preferredNode: safeRouterNode,
            forwardingPolicy: forwardingPolicy
        )
    }

    // MARK: - RouterPort Conformance

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        self.onPacket = onPacket
        self.exportRoutesAndZones = exportRoutesAndZones
        self.isOpen = true
        self.address = AppleTalkAddress(network: network, node: routerNode, socket: 0)
        arapPortLogger.info("ARAP router port '\(id)' opened at \(address.network).\(address.node) (zone '\(zoneName)')")
        return address
    }

    public func updateAddress(network: UInt16, node: UInt8) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        self.address = AppleTalkAddress(network: network, node: node, socket: 0)
    }

    public func currentAddress() async -> AppleTalkAddress {
        address
    }

    /// Deliver an outbound DDP datagram routed by `AppleTalkRouter` to the matching
    /// dial-in `ARAPSession` (unicast by node ID) or all active dial-in clients (broadcast/multicast),
    /// applying `OTLib_ServerFwd.pef` (`FUN_10003e28`, `FUN_10003fe4`, `FUN_10004f90`) filtering:
    /// RTMP broadcasts are dropped, self-echoes are suppressed, and NBP `BrRq` -> `LkUp` +
    /// `"*"` zone translation is applied.
    public func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }

        // Fast-path OTLib_ServerFwd.pef FUN_10003e28: drop RTMP broadcasts before touching any client.
        if datagram.destination.node == 0xFF && datagram.protocolType == DDPConstants.protocolRTMPData {
            return
        }

        let allowedZones = await collectKnownZones()

        switch target {
        case .unicast(let nextHop):
            if nextHop.node == 0xFF || nextHop.node == 0x00 {
                await broadcastToAllClients(datagram, allowedZones: allowedZones)
            } else if let sid = sessionIDByNode[nextHop.node], let client = clientsBySessionID[sid] {
                await deliverFilteredOutbound(datagram, to: client, allowedZones: allowedZones)
            }

        case .directLink(let bytes):
            if let targetNode = bytes.first,
               let sid = sessionIDByNode[targetNode],
               let client = clientsBySessionID[sid] {
                await deliverFilteredOutbound(datagram, to: client, allowedZones: allowedZones)
            } else {
                await broadcastToAllClients(datagram, allowedZones: allowedZones)
            }

        case .phase1DirectLink(_, let targetNode):
            if let sid = sessionIDByNode[targetNode],
               let client = clientsBySessionID[sid] {
                await deliverFilteredOutbound(datagram, to: client, allowedZones: allowedZones)
            } else {
                await broadcastToAllClients(datagram, allowedZones: allowedZones)
            }

        case .broadcast, .phase1Broadcast, .zoneMulticast:
            await broadcastToAllClients(datagram, allowedZones: allowedZones)
        }
    }

    public func close() async {
        isOpen = false
        onPacket = nil
        exportRoutesAndZones = nil
        clientsBySessionID.removeAll()
        sessionIDByNode.removeAll()
    }

    // MARK: - ARAPSessionRouterBridge Conformance

    /// Allocate a unique virtual AppleTalk node ID (`2...254`) for a newly authenticated
    /// dial-in session and return its network assignment + live internetwork zone list.
    public func registerSession(
        sessionID: String,
        preferredNode: UInt8,
        deliverOutbound: @escaping @Sendable (DDPDatagram) async -> Void
    ) async -> ARAPNodeAssignment? {
        if let existing = clientsBySessionID[sessionID] {
            sessionIDByNode.removeValue(forKey: existing.node)
            clientsBySessionID.removeValue(forKey: sessionID)
        }

        guard let node = allocateNode(preferred: preferredNode) else {
            return nil
        }

        clientsBySessionID[sessionID] = BoundClient(
            sessionID: sessionID,
            node: node,
            outbound: DialInPacketQueue(capacity: 64, deliver: deliverOutbound)
        )
        sessionIDByNode[node] = sessionID

        let zones = await collectKnownZones()
        let clientAddr = AppleTalkAddress(network: address.network, node: node, socket: 0)
        return ARAPNodeAssignment(
            clientAddress: clientAddr,
            serverAddress: address,
            netRangeStart: address.network,
            netRangeEnd: address.network,
            defaultZone: zoneName,
            allZones: zones
        )
    }

    /// Release the virtual AppleTalk node ID held by `sessionID`.
    public func unregisterSession(sessionID: String) async {
        if let removed = clientsBySessionID.removeValue(forKey: sessionID) {
            sessionIDByNode.removeValue(forKey: removed.node)
        }
    }

    /// Forward an inbound DDP datagram received from a dial-in Mac into `AppleTalkRouter`,
    /// applying `OTLib_ServerFwd.pef` (`FUN_10003bf4`, `FUN_10004604`, `FUN_100049b8`)
    /// inbound NBP `BrRq`/`LkUp` & `"*"` -> `localZone` rewriting.
    public func forwardInboundDDP(_ datagram: DDPDatagram, fromSessionID sessionID: String) async {
        guard isOpen, let onPacket, let client = clientsBySessionID[sessionID] else { return }

        // The client may leave its net/node unset, but may not use another node's address.
        guard datagram.source.network == 0 || datagram.source.network == address.network,
              datagram.source.node == 0 || datagram.source.node == client.node else {
            arapPortLogger.debug("ARAP port '\(id)' dropped DDP with source \(datagram.source) from node \(client.node)")
            return
        }
        let normalized = DDPDatagram(
            source: AppleTalkAddress(network: address.network, node: client.node, socket: datagram.source.socket),
            destination: datagram.destination,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum,
            isShortHeader: false
        )

        guard let rewritten = ARAPServerForwarder.filterAndRewriteInbound(
            normalized,
            routerAddress: address,
            localZone: zoneName
        ) else {
            return
        }

        let isBcast = (rewritten.destination.node == 0xFF)
        let incoming = IncomingRouterPacket(
            portID: id,
            datagram: rewritten,
            sourceLinkAddress: [client.node],
            wasBroadcastOrMulticast: isBcast
        )
        onPacket(incoming)
    }

    /// Number of dial-in clients currently bound to virtual AppleTalk nodes on this port.
    public var activeClientCount: Int {
        clientsBySessionID.count
    }

    // MARK: - Private Helpers

    private func deliverFilteredOutbound(
        _ datagram: DDPDatagram,
        to client: BoundClient,
        allowedZones: [String]
    ) async {
        guard let filtered = ARAPServerForwarder.filterAndRewriteOutbound(
            datagram,
            clientNetwork: address.network,
            clientNode: client.node,
            localZone: zoneName,
            allowedZones: allowedZones
        ) else {
            return
        }
        client.outbound.send(filtered)
    }

    private func allocateNode(preferred: UInt8) -> UInt8? {
        if preferred >= 1 && preferred <= 254 && preferred != routerNode && sessionIDByNode[preferred] == nil {
            return preferred
        }
        // Scan 1...254 starting at nextCandidateNode, skipping routerNode.
        for offset in 0..<254 {
            let candidate = UInt8(((Int(nextCandidateNode) - 1 + offset) % 254) + 1)
            if candidate == routerNode { continue }
            if sessionIDByNode[candidate] == nil {
                nextCandidateNode = (candidate == 254) ? 2 : (candidate + 1)
                return candidate
            }
        }
        return nil
    }

    private func collectKnownZones() async -> [String] {
        var seen: Set<String> = [zoneName.lowercased()]
        var ordered: [String] = [zoneName]

        if let exporter = exportRoutesAndZones {
            let (_, zonesByNet) = await exporter()
            for list in zonesByNet.values {
                for z in list {
                    let key = z.lowercased()
                    if !seen.contains(key) {
                        seen.insert(key)
                        ordered.append(z)
                    }
                }
            }
        }
        return ordered
    }

    private func broadcastToAllClients(_ datagram: DDPDatagram, allowedZones: [String]) async {
        let targets = Array(clientsBySessionID.values)
        for client in targets {
            await deliverFilteredOutbound(datagram, to: client, allowedZones: allowedZones)
        }
    }
}
