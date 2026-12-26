// ARAPRouterPort.swift
// ARAPServer
//
// Pure-Swift, WASI-safe `RouterPort` implementation bridging ARAP dial-in
// sessions into AfterTalk's Phase 2 `AppleTalkRouter`.
//
// Each authenticated dial-in Macintosh receives a unique virtual AppleTalk node
// ID (`2...254`) on the configured ARAP virtual network (e.g. network `500`,
// zone `"Dial-In"`). Inbound DDP packets from dial-in clients are handed straight
// to `AppleTalkRouter`'s DDP/RTMP/ZIP/NBP/AEP engine, and outbound DDP replies
// (unicast, broadcast, or zone multicast) are delivered back over the client's
// `ARAPSession`.
//
// Authoritative Specifications:
// - Apple Computer, "Inside AppleTalk, Second Edition" (1990), Ch. 4 (DDP),
//   Ch. 5 (RTMP), Ch. 7 (NBP), Ch. 8 (ZIP).
// - Apple Computer, "Apple Remote Access Protocol (ARAP) Version 2.0 External
//   Reference Specification" (R0612LL/B, September 1994), §§4.3–5.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
import AppleTalkCore
import AppleTalkRouter

private let arapPortLogger = Logger(label: "com.codebutler.aftertalk.arap.port")

/// `RouterPort` and `ARAPSessionRouterBridge` exposing ARAP dial-in sessions as a
/// seeded Phase 2 AppleTalk network attached to `AppleTalkRouter`.
public actor ARAPRouterPort: RouterPort, ARAPSessionRouterBridge {
    private struct BoundClient {
        let sessionID: String
        let node: UInt8
        let deliverOutbound: @Sendable (DDPDatagram) async -> Void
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
    /// dial-in `ARAPSession` (unicast by node ID) or all active dial-in clients (broadcast/multicast).
    public func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }

        switch target {
        case .unicast(let nextHop):
            if nextHop.node == 0xFF || nextHop.node == 0x00 {
                await broadcastToAllClients(datagram)
            } else if let sid = sessionIDByNode[nextHop.node], let client = clientsBySessionID[sid] {
                await client.deliverOutbound(datagram)
            }

        case .directLink(let bytes):
            if let targetNode = bytes.first,
               let sid = sessionIDByNode[targetNode],
               let client = clientsBySessionID[sid] {
                await client.deliverOutbound(datagram)
            } else {
                await broadcastToAllClients(datagram)
            }

        case .broadcast, .zoneMulticast:
            await broadcastToAllClients(datagram)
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
            deliverOutbound: deliverOutbound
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

    /// Forward an inbound DDP datagram received from a dial-in Mac into `AppleTalkRouter`.
    public func forwardInboundDDP(_ datagram: DDPDatagram, fromSessionID sessionID: String) async {
        guard isOpen, let onPacket, let client = clientsBySessionID[sessionID] else { return }

        // Ensure source address matches the client's assigned virtual node when net/node are unset.
        let srcNet = datagram.source.network == 0 ? address.network : datagram.source.network
        let srcNode = datagram.source.node == 0 ? client.node : datagram.source.node
        let normalized = DDPDatagram(
            source: AppleTalkAddress(network: srcNet, node: srcNode, socket: datagram.source.socket),
            destination: datagram.destination,
            protocolType: datagram.protocolType,
            payload: datagram.payload,
            hopCount: datagram.hopCount,
            checksum: datagram.checksum,
            isShortHeader: false
        )

        let isBcast = (normalized.destination.node == 0xFF)
        let incoming = IncomingRouterPacket(
            portID: id,
            datagram: normalized,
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

    private func broadcastToAllClients(_ datagram: DDPDatagram) async {
        let targets = Array(clientsBySessionID.values)
        for client in targets {
            await client.deliverOutbound(datagram)
        }
    }
}
