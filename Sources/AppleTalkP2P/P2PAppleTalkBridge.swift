// P2PAppleTalkBridge.swift
// AppleTalkP2P
//
// Bridges an encrypted `PeerChannelLink` into:
// 1. `P2PRouterPort: RouterPort` — hot-plugged exterior router port with automatic
//    RFC 1504-style `NetworkNumberRemapper` and wire-level AppleShare/Printing filtering.
// 2. `P2PAppleTalkService: AppleTalkDatagramIO` — direct Chooser/AFP/PAP datagram I/O
//    multiplexing all connected P2P peers (works even without a local LAN router!).

public import Foundation
import Logging
public import AppleTalkCore
public import AppleTalkRouter

private let bridgeLogger = Logger(label: "com.codebutler.aftertalk.p2p.bridge")

// MARK: - Control Channel Messages ("ctrl", reliable sequenced)

public struct P2PRouteAdvertisement: Codable, Equatable, Sendable {
    public let networkStart: UInt16
    public let networkEnd: UInt16
    public let distance: UInt8
    public let zones: [String]

    public init(networkStart: UInt16, networkEnd: UInt16, distance: UInt8, zones: [String]) {
        self.networkStart = networkStart
        self.networkEnd = networkEnd
        self.distance = distance
        self.zones = zones
    }
}

public enum P2PControlMessage: Codable, Equatable, Sendable {
    case hello(peerID: String, displayName: String, zoneName: String, virtualNetwork: UInt16, localNode: UInt8)
    case routesSync(routes: [P2PRouteAdvertisement])
    case routesDelta(added: [P2PRouteAdvertisement], removedStarts: [UInt16])
    case serviceCapabilities(allowAppleShare: Bool, allowPrinting: Bool)
    case keepalive
    case goodbye
}

// MARK: - P2P Wire-Level Policy Filter

/// Wire-level inbound DDP/NBP policy filter enforced on `P2PRouterPort` before handing datagrams
/// to `AppleTalkRouter` (*Inside AppleTalk, 2nd Ed.*, Ch. 7 pp. 7-4–7-6, 7-14–7-17).
public enum P2PPacketPolicyFilter {
    /// Inspect an inbound DDP datagram from a P2P peer and enforce `allowAppleShare` / `allowPrinting`
    /// on NBP lookups/replies as well as ATP/ASP/PAP traffic.
    public static func shouldAcceptInbound(
        _ datagram: DDPDatagram,
        policy: PortForwardingPolicy
    ) -> Bool {
        // Always allow RTMP (1/5), ZIP (6), AEP echo (4)
        switch datagram.protocolType {
        case 1, 4, 5, DDPConstants.protocolZIP:
            return true
        case DDPConstants.protocolNBP:
            // Inspect NBP tuple type strings when filtering is selective
            if policy.allowAppleShare && policy.allowPrinting { return true }
            if let entityType = extractFirstNBPEntityType(datagram.payload) {
                let lowered = entityType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lowered.contains("afpserver") && !policy.allowAppleShare {
                    return false
                }
                if isClassicPrinterNBPEntityType(lowered) && !policy.allowPrinting {
                    return false
                }
            }
            return true
        default:
            // ATP/ASP/PAP traffic: allow if at least one service or LAN bridge is enabled
            return policy.allowAppleShare || policy.allowPrinting || policy.allowLocalLANBridge
        }
    }

    /// Returns `true` if `entityType` matches any Classic Mac AppleTalk printer NBP type
    /// (case-insensitive per *Inside AppleTalk, 2nd Ed.*, Ch. 7 pp. 7-4–7-6, Ch. 10 pp. 10-19–10-21):
    /// - PostScript LaserWriter (`"LaserWriter"`, `"LaserWriter_CSCP"`)
    /// - Apple ImageWriter II & LQ (`"ImageWriter"`, `"LQ"` per `LQ AppleTalk ImageWriter` `STR -4096`)
    /// - HP DeskWriter (`"DeskWriter"` per `DW 3.1 (AppleTalk)` `STR -4096`)
    /// - Apple Color StyleWriter / GrayShare / Printer Share (`"StyleWriter"`, `"StyleWriter1200"`,
    ///   `"ColorStyleWriter2400"`, `"ColorStyleWriterPro"`, `"GrayShare"`, `"Printer Share"`)
    public static func isClassicPrinterNBPEntityType(_ entityType: String) -> Bool {
        let lowered = entityType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered == "lq" {
            return true
        }
        return lowered.contains("laserwriter")
            || lowered.contains("imagewriter")
            || lowered.contains("deskwriter")
            || lowered.contains("stylewriter")
            || lowered.contains("grayshare")
            || lowered.contains("printer share")
            || lowered.contains("printershare")
    }

    /// Extracts the first NBP tuple's entity type Pascal string from an NBP packet payload
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 7 Fig. 7-2 p. 7-15).
    public static func extractFirstNBPEntityType(_ payload: Data) -> String? {
        guard payload.count >= 10 else { return nil }
        let bytes = Array(payload)
        let tupleCount = Int(bytes[0] & 0x0F)
        guard tupleCount >= 1 else { return nil }
        var offset = 2 + 5 // header(2) + net(2)+node(1)+sock(1)+enum(1)
        guard offset < bytes.count else { return nil }
        let objLen = Int(bytes[offset])
        offset += 1 + objLen
        guard offset < bytes.count else { return nil }
        let typeLen = Int(bytes[offset])
        offset += 1
        guard offset + typeLen <= bytes.count else { return nil }
        return String(bytes: bytes[offset..<(offset + typeLen)], encoding: .ascii)
    }
}

// MARK: - P2PRouterPort (Hot-Pluggable Exterior Router Port with Auto Network Remapping)

public actor P2PRouterPort: RouterPort {
    public nonisolated let id: String
    public nonisolated let config: RouterPortConfig
    public nonisolated var isExtended: Bool { true }
    public nonisolated var supportsMulticast: Bool { false }

    public nonisolated let peerID: String
    public nonisolated let displayName: String
    public nonisolated let isPublicGuest: Bool

    private let link: any PeerChannelLink
    /// Whether `close()` should also close the underlying `PeerChannelLink`.
    /// Set to `false` when `P2PManager` shares a `PeerChannelLinkFanout` between
    /// `P2PAppleTalkService` and dynamically attached/detached `P2PRouterPort`s.
    private let closesLinkOnClose: Bool
    private let localPeerID: String
    private let localDisplayName: String
    private let localZoneName: String
    private let localVirtualNetwork: UInt16
    private let occupiedRangesProvider: @Sendable () async -> [AppleTalkNetworkRange]
    /// Claims shared by every P2P port on the same router (`docs/P2P_PROTOCOL.md` §7.1).
    private let aliasRegistry: NetworkAliasRegistry

    public nonisolated let remapper = NetworkNumberRemapper()
    private var policy: PortForwardingPolicy
    private var address: AppleTalkAddress
    private var remoteVirtualNetwork: UInt16 = 0
    private var remoteZoneName: String = ""
    private var remoteRoutes: [P2PRouteAdvertisement] = []

    private var isOpen = false
    private var gameLobbySockets: Set<UInt8> = []
    private var egressQueue = P2PGameModePriorityQueue<Data>(maxDepth: 256)
    private var isDrainingEgress = false
    private var ddpRxTask: Task<Void, Never>?
    private var ctrlRxTask: Task<Void, Never>?
    private var onPacketCallback: (@Sendable (IncomingRouterPacket) -> Void)?
    private var onExteriorEventCallback: (@Sendable (ExteriorPortRoutingEvent) async -> Void)?
    private var exportProvider: (@Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]]))?

    public init(
        peerID: String,
        displayName: String,
        isPublicGuest: Bool = false,
        policy: PortForwardingPolicy,
        link: any PeerChannelLink,
        localPeerID: String,
        localDisplayName: String,
        localZoneName: String,
        localVirtualNetwork: UInt16,
        closesLinkOnClose: Bool = true,
        aliasRegistry: NetworkAliasRegistry = NetworkAliasRegistry(),
        occupiedRangesProvider: @escaping @Sendable () async -> [AppleTalkNetworkRange] = { [] }
    ) {
        let portID = "p2p-\(peerID.prefix(12))"
        self.id = portID
        self.peerID = peerID.lowercased()
        self.displayName = displayName
        self.isPublicGuest = isPublicGuest
        self.policy = policy
        self.link = link
        self.closesLinkOnClose = closesLinkOnClose
        self.localPeerID = localPeerID.lowercased()
        self.localDisplayName = localDisplayName
        self.localZoneName = localZoneName
        self.localVirtualNetwork = localVirtualNetwork
        self.occupiedRangesProvider = occupiedRangesProvider
        self.aliasRegistry = aliasRegistry
        self.address = AppleTalkAddress(network: localVirtualNetwork, node: 1, socket: 0)
        self.config = RouterPortConfig(
            id: portID,
            kind: .p2p,
            interface: "p2p://\(peerID.prefix(12))",
            seedMode: .nonSeed,
            networkRange: nil,
            zones: [],
            defaultZone: nil,
            forwardingPolicy: policy
        )
    }

    public func updatePolicy(_ newPolicy: PortForwardingPolicy) {
        self.policy = newPolicy
    }

    /// Updates the set of active LAN game lobby DDP sockets promoted to `.realtimeGame`
    /// priority by the always-on low-latency egress scheduler.
    public func updateGameLobbySockets(_ sockets: Set<UInt8>) {
        self.gameLobbySockets = sockets
    }

    /// Snapshot of always-on egress priority queue telemetry for diagnostics & tests.
    public func gameModeQueueStats() -> P2PGameModeQueueStats {
        egressQueue.stats
    }

    public func activeAliases() -> [NetworkRangeAlias] {
        remapper.activeAliases
    }

    /// Returns true if `network` belongs to this P2P peer (either its remapped local alias
    /// range or its remote virtual network).
    public func ownsLocalNetwork(_ network: UInt16) -> Bool {
        if network == 0 { return false }
        for alias in remapper.activeAliases where alias.localAliasRange.contains(network) {
            return true
        }
        return remoteVirtualNetwork != 0 && network == remoteVirtualNetwork
    }

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        guard !isOpen else { return address }
        isOpen = true
        self.onPacketCallback = onPacket
        self.onExteriorEventCallback = onExteriorEvent
        self.exportProvider = exportRoutesAndZones

        // Start receiving DDP datagrams on channel "ddp"
        let ddpStream = link.incomingDDP
        ddpRxTask = Task { [weak self] in
            for await raw in ddpStream {
                guard let self else { break }
                await self.handleIncomingDDP(raw)
            }
            await self?.handleLinkClosed()
        }

        // Start receiving control messages on channel "ctrl"
        let ctrlStream = link.incomingControl
        ctrlRxTask = Task { [weak self] in
            for await raw in ctrlStream {
                guard let self else { break }
                await self.handleIncomingControl(raw)
            }
        }

        // Send Hello + initial route table sync
        try? await sendControl(.hello(
            peerID: localPeerID,
            displayName: localDisplayName,
            zoneName: localZoneName,
            virtualNetwork: localVirtualNetwork,
            localNode: address.node
        ))
        await syncLocalRoutesToPeer()
        bridgeLogger.info("P2PRouterPort '\(id)' (\(displayName)) opened")
        return address
    }

    public func updateAddress(network: UInt16, node: UInt8) async throws {
        self.address = AppleTalkAddress(network: network, node: node, socket: 0)
    }

    public func currentAddress() async -> AppleTalkAddress {
        address
    }

    public func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        guard isOpen else { throw PeerTransportError.closed }
        let rewritten = remapper.rewriteEgress(datagram)
        let wire = DDPHelper.buildLongHeader(
            destination: rewritten.destination,
            source: rewritten.source,
            protocolType: rewritten.protocolType,
            payload: rewritten.payload,
            hopCount: rewritten.hopCount,
            checksum: rewritten.checksum
        )
        let priority = P2PGameModeClassifier.classify(datagram, gameLobbySockets: gameLobbySockets)
        egressQueue.enqueue(wire, priority: priority)
        try await drainEgressQueue()
    }

    private func drainEgressQueue() async throws {
        guard !isDrainingEgress else { return }
        isDrainingEgress = true
        defer { isDrainingEgress = false }
        while isOpen, let next = egressQueue.dequeue() {
            try await link.sendDDP(next.element)
        }
    }

    public func pushExteriorUpdate(_ events: [AURPEventTuple]) async {
        guard isOpen else { return }
        await syncLocalRoutesToPeer()
    }

    public func close() async {
        guard isOpen else { return }
        isOpen = false
        aliasRegistry.release(portID: id, remapper: remapper)
        egressQueue.removeAll()
        if closesLinkOnClose {
            try? await sendControl(.goodbye)
            await link.close()
        } else if link is any PeerChannelLinkFanout.SubscriberLinkView {
            // Unsubscribe this router-port view from the fanout without closing the upstream link.
            await link.close()
        }
        ddpRxTask?.cancel()
        ctrlRxTask?.cancel()
        ddpRxTask = nil
        ctrlRxTask = nil
    }

    // MARK: - Internal Control & DDP Handling

    private func sendControl(_ message: P2PControlMessage) async throws {
        let data = try JSONEncoder().encode(message)
        try await link.sendControl(data)
    }

    private func syncLocalRoutesToPeer() async {
        guard isOpen, let exportProvider else { return }
        let exported = await exportProvider()
        var adverts: [P2PRouteAdvertisement] = []

        // Always advertise our own virtual network + zone if no local LAN routes are bridged
        if exported.routes.isEmpty || !policy.allowLocalLANBridge {
            let zone = localZoneName.isEmpty ? "*" : localZoneName
            adverts.append(P2PRouteAdvertisement(
                networkStart: localVirtualNetwork,
                networkEnd: localVirtualNetwork,
                distance: 1,
                zones: [zone]
            ))
        } else {
            for r in exported.routes {
                let zones = exported.zones[r.rangeStart] ?? []
                adverts.append(P2PRouteAdvertisement(
                    networkStart: r.rangeStart,
                    networkEnd: r.rangeEnd,
                    distance: r.distance,
                    zones: zones
                ))
            }
        }
        try? await sendControl(.routesSync(routes: adverts))
    }

    private func handleIncomingControl(_ data: Data) async {
        guard isOpen, let msg = try? JSONDecoder().decode(P2PControlMessage.self, from: data) else {
            return
        }
        switch msg {
        case .hello(_, _, let zoneName, let virtualNet, _):
            remoteVirtualNetwork = virtualNet
            remoteZoneName = zoneName
            if remoteRoutes.isEmpty {
                let fallback = P2PRouteAdvertisement(
                    networkStart: virtualNet,
                    networkEnd: virtualNet,
                    distance: 1,
                    zones: zoneName.isEmpty ? ["*"] : [zoneName]
                )
                await applyRemoteRoutes([fallback])
            }

        case .routesSync(let routes):
            remoteRoutes = routes
            await applyRemoteRoutes(routes)

        case .routesDelta(let added, let removedStarts):
            var updated = remoteRoutes.filter { !removedStarts.contains($0.networkStart) }
            for r in added {
                updated.removeAll { $0.networkStart == r.networkStart }
                updated.append(r)
            }
            remoteRoutes = updated
            await applyRemoteRoutes(updated)

        case .serviceCapabilities, .keepalive:
            break

        case .goodbye:
            await handleLinkClosed()
        }
    }

    private func applyRemoteRoutes(_ adverts: [P2PRouteAdvertisement]) async {
        let remoteRanges = adverts.map { AppleTalkNetworkRange(start: $0.networkStart, end: $0.networkEnd) }
        let occupied = await occupiedRangesProvider()
        // The link can close during the `await` above; claiming now would leak the claim.
        guard isOpen else { return }
        // `occupied` can already be stale: another peer's port may have picked an alias since it was
        // read, without the router having installed that route yet. The registry closes that gap.
        let aliases = aliasRegistry.updateMappings(
            of: remapper,
            portID: id,
            remoteRanges: remoteRanges,
            occupiedRanges: occupied
        )

        var tuples: [AURPRouteTuple] = []
        var zonesByNet: [UInt16: [String]] = [:]

        for adv in adverts {
            let remoteRange = AppleTalkNetworkRange(start: adv.networkStart, end: adv.networkEnd)
            let mapped = aliases.first(where: { $0.remoteRange == remoteRange })?.localAliasRange ?? remoteRange
            let isExtended = mapped.start != mapped.end || true
            let tuple = AURPRouteTuple(
                rangeStart: mapped.start,
                rangeEnd: mapped.end,
                isExtended: isExtended,
                distance: max(1, adv.distance)
            )
            tuples.append(tuple)
            if !adv.zones.isEmpty {
                zonesByNet[mapped.start] = adv.zones
            }
        }

        await onExteriorEventCallback?(.routesSynced(portID: id, routes: tuples, zonesByNetwork: zonesByNet))
    }

    private func handleIncomingDDP(_ raw: Data) async {
        guard isOpen, let parsed = DDPHelper.parse(raw, lapType: 2) else { return }
        guard P2PPacketPolicyFilter.shouldAcceptInbound(parsed, policy: policy) else { return }
        let rewritten = remapper.rewriteIngress(parsed)
        let incoming = IncomingRouterPacket(
            portID: id,
            datagram: rewritten,
            sourceLinkAddress: nil,
            wasBroadcastOrMulticast: rewritten.destination.node == 0xFF
        )
        onPacketCallback?(incoming)
    }

    private func handleLinkClosed() async {
        guard isOpen else { return }
        isOpen = false
        aliasRegistry.release(portID: id, remapper: remapper)
        await onExteriorEventCallback?(.peerDisconnected(portID: id))
    }
}

// MARK: - P2PAppleTalkService (Direct AppleTalkDatagramIO Multiplexer for Standalone P2P)

/// Multiplexes all connected `PeerChannelLink` instances into a single `AppleTalkDatagramIO`
/// so `AFPServerCore`, `AFPClient`, `PAPClient`, `PAPServer`, and `NBPBrowseService` work
/// directly over P2P even when no local Ethernet/LToUDP router is active!
public actor P2PAppleTalkService: AppleTalkDatagramIO, AppleTalkSelfAddressingIO {
    private struct AttachedPeer {
        let peerID: String
        let displayName: String
        let isPublicGuest: Bool
        let link: any PeerChannelLink
        let remapper: NetworkNumberRemapper
        var policy: PortForwardingPolicy
        var knownNetworks: Set<UInt16>
        var rxTask: Task<Void, Never>?
    }

    private var localAddress: AppleTalkAddress
    private var localZone: String
    private var peers: [String: AttachedPeer] = [:]
    private var pendingDatagrams: [AppleTalkDatagram] = []
    private var readWaiters: [(id: UUID, cont: CheckedContinuation<AppleTalkDatagram?, any Error>)] = []
    private var pendingReadWaiterIDs: Set<UUID> = []
    private var cancelledReadWaiterIDs: Set<UUID> = []
    private var isOpen = true
    private var gameLobbySockets: Set<UInt8> = []
    private var egressQueue = P2PGameModePriorityQueue<(link: any PeerChannelLink, wire: Data)>(maxDepth: 256)
    private var isDrainingEgress = false
    private var onLearnedPeerNetwork: (@Sendable (String, UInt16) -> Void)?

    public init(virtualNetwork: UInt16, localNode: UInt8 = 1, localZone: String = "AfterTalk") {
        self.localAddress = AppleTalkAddress(network: virtualNetwork, node: localNode, socket: 0)
        self.localZone = localZone
    }

    /// Updates the local AppleTalk zone name advertised by this standalone P2P node so
    /// locally hosted services (`AFPServerCore`, `PAPServer`, etc.) match named-zone NBP
    /// queries routed from bridged remote peers (*Inside AppleTalk, 2nd Ed.*, Ch. 8 p. 8-19).
    public func setLocalZone(_ zone: String) {
        self.localZone = zone
    }

    public func localZoneName() async -> String? {
        let trimmed = localZone.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Updates the active LAN game lobby DDP sockets promoted to `.realtimeGame` priority
    /// by the always-on low-latency egress scheduler across all attached P2P peer links.
    public func updateGameLobbySockets(_ sockets: Set<UInt8>) {
        self.gameLobbySockets = sockets
    }

    /// Returns the currently registered active game lobby sockets.
    public func activeGameLobbySockets() -> Set<UInt8> {
        gameLobbySockets
    }

    /// Returns cumulative egress priority queue statistics for diagnostics & tests.
    public func gameModeQueueStats() -> P2PGameModeQueueStats {
        egressQueue.stats
    }

    /// Installs a callback fired whenever a P2P peer's inbound DDP header reveals a new
    /// source AppleTalk network (e.g. a browser peer's startup network `65280..65534`).
    public func setLearnedNetworkCallback(_ callback: (@Sendable (String, UInt16) -> Void)?) {
        self.onLearnedPeerNetwork = callback
    }

    public func acquiredLocalAddress() async -> AppleTalkAddress? {
        localAddress
    }

    public func open(interface: String, promiscuous: Bool) async throws {
        isOpen = true
    }

    public func close() async {
        isOpen = false
        egressQueue.removeAll()
        for (_, peer) in peers {
            peer.rxTask?.cancel()
        }
        peers.removeAll()
        let waiters = readWaiters
        readWaiters.removeAll()
        pendingReadWaiterIDs.removeAll()
        cancelledReadWaiterIDs.removeAll()
        for w in waiters { w.cont.resume(returning: nil) }
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        localAddress = AppleTalkAddress(network: network, node: node, socket: 0)
    }

    /// Register a connected peer link so DDP traffic flows bidirectionally.
    public func attachPeer(
        peerID: String,
        displayName: String,
        isPublicGuest: Bool,
        remoteVirtualNetwork: UInt16,
        policy: PortForwardingPolicy,
        link: any PeerChannelLink
    ) {
        let key = peerID.lowercased()
        peers[key]?.rxTask?.cancel()

        let remapper = NetworkNumberRemapper()
        let occupied = allOccupiedRanges()
        let remoteRange = AppleTalkNetworkRange(start: remoteVirtualNetwork, end: remoteVirtualNetwork)
        let aliases = remapper.updateMappings(remoteRanges: [remoteRange], occupiedRanges: occupied)
        let mappedNet = aliases.first?.localAliasRange.start ?? remoteVirtualNetwork

        var entry = AttachedPeer(
            peerID: key,
            displayName: displayName,
            isPublicGuest: isPublicGuest,
            link: link,
            remapper: remapper,
            policy: policy,
            knownNetworks: [mappedNet],
            rxTask: nil
        )
        let stream = link.incomingDDP
        entry.rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handlePeerDDP(peerID: key, raw: raw)
            }
        }
        peers[key] = entry
    }

    public func detachPeer(peerID: String) {
        let key = peerID.lowercased()
        peers.removeValue(forKey: key)?.rxTask?.cancel()
    }

    public func updatePeerPolicy(peerID: String, policy: PortForwardingPolicy) {
        let key = peerID.lowercased()
        peers[key]?.policy = policy
    }

    /// Resolve which P2P peer owns a given workstation AppleTalk address (for `AFPServerConfig.sessionOriginResolver`).
    public func resolveOrigin(for address: AppleTalkAddress?) -> (peerID: String, displayName: String, isPublicGuest: Bool)? {
        guard let net = address?.network, net != 0 else { return nil }
        for peer in peers.values {
            if peer.knownNetworks.contains(net) || peer.remapper.activeAliases.contains(where: { $0.localAliasRange.contains(net) }) {
                return (peer.peerID, peer.displayName, peer.isPublicGuest)
            }
        }
        return nil
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard isOpen else { throw AppleTalkIOError.deviceNotOpen }
        let src = AppleTalkAddress(network: localAddress.network, node: localAddress.node, socket: sourceSocket)
        let datagram = DDPDatagram(
            source: src,
            destination: destination,
            protocolType: protocolType,
            payload: payload
        )

        // Broadcast / NBP lookup -> fan out to all connected peers
        if destination.network == 0 || destination.node == 0xFF {
            let priority = P2PGameModeClassifier.classify(datagram, gameLobbySockets: gameLobbySockets)
            for peer in peers.values {
                let rewritten = peer.remapper.rewriteEgress(datagram)
                let wire = DDPHelper.buildLongHeader(
                    destination: rewritten.destination,
                    source: rewritten.source,
                    protocolType: rewritten.protocolType,
                    payload: rewritten.payload
                )
                try? await dispatchEgress(wire: wire, to: peer.link, priority: priority)
            }
            return
        }

        // Unicast -> route to the peer owning destination.network
        if let target = peers.values.first(where: {
            $0.knownNetworks.contains(destination.network)
                || $0.remapper.activeAliases.contains(where: { $0.localAliasRange.contains(destination.network) })
        }) {
            let rewritten = target.remapper.rewriteEgress(datagram)
            let wire = DDPHelper.buildLongHeader(
                destination: rewritten.destination,
                source: rewritten.source,
                protocolType: rewritten.protocolType,
                payload: rewritten.payload
            )
            let priority = P2PGameModeClassifier.classify(datagram, gameLobbySockets: gameLobbySockets)
            try await dispatchEgress(wire: wire, to: target.link, priority: priority)
            return
        }

        // Fallback fan-out if destination network hasn't been learned yet
        let priority = P2PGameModeClassifier.classify(datagram, gameLobbySockets: gameLobbySockets)
        for peer in peers.values {
            let wire = DDPHelper.buildLongHeader(
                destination: datagram.destination,
                source: datagram.source,
                protocolType: datagram.protocolType,
                payload: datagram.payload
            )
            try? await dispatchEgress(wire: wire, to: peer.link, priority: priority)
        }
    }

    private func dispatchEgress(
        wire: Data,
        to link: any PeerChannelLink,
        priority: P2PDDPPriority
    ) async throws {
        egressQueue.enqueue((link: link, wire: wire), priority: priority)
        guard !isDrainingEgress else { return }
        isDrainingEgress = true
        defer { isDrainingEgress = false }
        while isOpen, let next = egressQueue.dequeue() {
            try await next.element.link.sendDDP(next.element.wire)
        }
    }

    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for p in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: p)
        }
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        if !pendingDatagrams.isEmpty {
            return pendingDatagrams.removeFirst()
        }
        guard isOpen else { throw AppleTalkIOError.deviceClosed }
        try Task.checkCancellation()

        let waiterID = UUID()
        pendingReadWaiterIDs.insert(waiterID)
        defer {
            pendingReadWaiterIDs.remove(waiterID)
            cancelledReadWaiterIDs.remove(waiterID)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                pendingReadWaiterIDs.remove(waiterID)
                if cancelledReadWaiterIDs.remove(waiterID) != nil {
                    cont.resume(throwing: CancellationError())
                } else if !pendingDatagrams.isEmpty {
                    cont.resume(returning: pendingDatagrams.removeFirst())
                } else if !isOpen {
                    cont.resume(returning: nil)
                } else {
                    readWaiters.append((id: waiterID, cont: cont))
                }
            }
        } onCancel: {
            Task { await self.cancelReadWaiter(id: waiterID) }
        }
    }

    private func cancelReadWaiter(id: UUID) {
        if let idx = readWaiters.firstIndex(where: { $0.id == id }) {
            let entry = readWaiters.remove(at: idx)
            entry.cont.resume(throwing: CancellationError())
        } else if pendingReadWaiterIDs.contains(id) && isOpen {
            cancelledReadWaiterIDs.insert(id)
        }
    }

    private func handlePeerDDP(peerID: String, raw: Data) {
        guard isOpen, var peer = peers[peerID], let parsed = DDPHelper.parse(raw, lapType: 2) else { return }
        guard P2PPacketPolicyFilter.shouldAcceptInbound(parsed, policy: peer.policy) else { return }
        let rewritten = peer.remapper.rewriteIngress(parsed)
        var learnedNets: [UInt16] = []
        if rewritten.source.network != 0 {
            learnedNets.append(rewritten.source.network)
        }

        // Virtual router boundary for standalone P2P nodes (*Inside AppleTalk, 2nd Ed.*,
        // Ch. 8 pp. 8-19–8-20): when a bridged remote peer's `AppleTalkRouter` forwards an
        // NBP `FwdReq` (function 4) or `BrRq` (function 1) addressed to our virtual network
        // (`(localAddress.network, 0x00, 2)`), convert it into an NBP `LkUp` (function 2)
        // preserving the NBP ID and requester tuple so locally hosted services (`AFPServerCore`,
        // `PAPServer`, `TimeServer`) respond directly to the Classic Mac requester!
        var effectivePayload = rewritten.payload
        if rewritten.protocolType == DDPConstants.protocolNBP,
           rewritten.destination.socket == NBPConstants.nisSocket,
           (rewritten.destination.network == localAddress.network || rewritten.destination.network == 0),
           let nbpReq = NBPParser.parseSingleTupleRequest(rewritten.payload) {
            if nbpReq.tuple.network != 0 {
                learnedNets.append(nbpReq.tuple.network)
            }
            if nbpReq.function == NBPConstants.fwdReq || nbpReq.function == NBPConstants.brRq,
               let lkUpPayload = NBPBuilder.rewriteFunction(rewritten.payload, to: NBPConstants.lookup) {
                effectivePayload = lkUpPayload
            }
        }

        var newlyLearned: [UInt16] = []
        for net in learnedNets where peer.knownNetworks.insert(net).inserted {
            newlyLearned.append(net)
        }
        if !newlyLearned.isEmpty {
            peers[peerID] = peer
            for net in newlyLearned {
                onLearnedPeerNetwork?(peerID, net)
            }
        }

        let dgram = AppleTalkDatagram(
            sourceNet: rewritten.source.network,
            sourceNode: rewritten.source.node,
            sourceSocket: rewritten.source.socket,
            destinationNet: rewritten.destination.network,
            destinationNode: rewritten.destination.node,
            destinationSocket: rewritten.destination.socket,
            protocolType: rewritten.protocolType,
            payload: effectivePayload,
            linkSource: nil
        )
        if !readWaiters.isEmpty {
            let w = readWaiters.removeFirst()
            w.cont.resume(returning: dgram)
        } else {
            pendingDatagrams.append(dgram)
        }
    }

    private func allOccupiedRanges() -> [AppleTalkNetworkRange] {
        var ranges = [AppleTalkNetworkRange(start: localAddress.network, end: localAddress.network)]
        for p in peers.values {
            ranges.append(contentsOf: p.remapper.activeAliases.map(\.localAliasRange))
        }
        return ranges
    }
}

// MARK: - PeerChannelLinkFanout (Safe Multi-Consumer Link Multiplexer)

/// Single-reader fan-out wrapper around a `PeerChannelLink` so `P2PAppleTalkService` and
/// dynamically attached/detached `P2PRouterPort` instances can share one underlying WebRTC /
/// in-memory peer tunnel without competing over single-consumer `AsyncStream`s or closing the
/// underlying transport when a router port is detached.
///
/// Also caches the most recent remote `.hello` and `.routesSync` control messages so a
/// `P2PRouterPort` attached *after* the peer has already connected (for example, when toggling
/// `allowRouterBridge` on live or switching between auto-bridge and a user-managed router)
/// immediately learns the peer's routes and zones without forcing a reconnect.
public final class PeerChannelLinkFanout: @unchecked Sendable {
    internal protocol SubscriberLinkView: PeerChannelLink {}

    private final class SubscriberLink: SubscriberLinkView, @unchecked Sendable {
        let id = UUID()
        let peerID: String
        let isRelayed: Bool
        let incomingDDP: AsyncStream<Data>
        let incomingControl: AsyncStream<Data>
        private let ddpCont: AsyncStream<Data>.Continuation
        private let ctrlCont: AsyncStream<Data>.Continuation
        private weak var parent: PeerChannelLinkFanout?

        init(parent: PeerChannelLinkFanout, replayControl: [Data]) {
            self.parent = parent
            self.peerID = parent.upstream.peerID
            self.isRelayed = parent.upstream.isRelayed
            let (dStream, dCont) = AsyncStream.makeStream(of: Data.self)
            let (cStream, cCont) = AsyncStream.makeStream(of: Data.self)
            self.incomingDDP = dStream
            self.ddpCont = dCont
            self.incomingControl = cStream
            self.ctrlCont = cCont
            for payload in replayControl {
                cCont.yield(payload)
            }
        }

        func yieldDDP(_ data: Data) { ddpCont.yield(data) }
        func yieldControl(_ data: Data) { ctrlCont.yield(data) }

        func finishStreams() {
            ddpCont.finish()
            ctrlCont.finish()
        }

        func connectionState() async -> PeerConnectionState {
            guard let parent else { return .offline }
            return await parent.upstream.connectionState()
        }

        func sendDDP(_ payload: Data) async throws {
            guard let parent else { throw PeerTransportError.closed }
            try await parent.upstream.sendDDP(payload)
        }

        func sendControl(_ payload: Data) async throws {
            guard let parent else { throw PeerTransportError.closed }
            try await parent.upstream.sendControl(payload)
        }

        func restartICE() async {
            await parent?.upstream.restartICE()
        }

        func close() async {
            parent?.removeSubscriber(id: id)
            finishStreams()
        }
    }

    public let upstream: any PeerChannelLink
    private let lock = NSLock()
    private var subscribers: [UUID: SubscriberLink] = [:]
    private var cachedHelloControl: Data?
    private var cachedRoutesSyncControl: Data?
    private var isClosed = false
    private var ddpPumpTask: Task<Void, Never>?
    private var ctrlPumpTask: Task<Void, Never>?

    public init(upstream: any PeerChannelLink) {
        self.upstream = upstream
        let ddpStream = upstream.incomingDDP
        let ctrlStream = upstream.incomingControl
        self.ddpPumpTask = Task { [weak self] in
            for await raw in ddpStream {
                guard let self else { break }
                self.broadcastDDP(raw)
            }
            self?.finishAllSubscribers()
        }
        self.ctrlPumpTask = Task { [weak self] in
            for await raw in ctrlStream {
                guard let self else { break }
                self.broadcastControl(raw)
            }
        }
    }

    /// Creates an independent `PeerChannelLink` view receiving every inbound DDP/control frame.
    /// Closing the returned view only unsubscribes that view without closing `upstream`.
    public func makeSubscriber(replayControl: Bool = false) -> any PeerChannelLink {
        lock.withLock {
            var replay: [Data] = []
            if replayControl {
                if let hello = cachedHelloControl { replay.append(hello) }
                if let sync = cachedRoutesSyncControl { replay.append(sync) }
            }
            let sub = SubscriberLink(parent: self, replayControl: replay)
            if isClosed {
                sub.finishStreams()
            } else {
                subscribers[sub.id] = sub
            }
            return sub
        }
    }

    public func connectionState() async -> PeerConnectionState {
        await upstream.connectionState()
    }

    public func restartICE() async {
        await upstream.restartICE()
    }

    public var isRelayed: Bool {
        upstream.isRelayed
    }

    /// Closes the underlying `PeerChannelLink` and terminates all active subscribers.
    public func close() async {
        let (ddpTask, ctrlTask, subs) = lock.withLock { () -> (Task<Void, Never>?, Task<Void, Never>?, [SubscriberLink]) in
            isClosed = true
            let all = Array(subscribers.values)
            subscribers.removeAll()
            let d = ddpPumpTask
            let c = ctrlPumpTask
            ddpPumpTask = nil
            ctrlPumpTask = nil
            return (d, c, all)
        }
        ddpTask?.cancel()
        ctrlTask?.cancel()
        for sub in subs { sub.finishStreams() }
        await upstream.close()
    }

    private func removeSubscriber(id: UUID) {
        lock.withLock {
            _ = subscribers.removeValue(forKey: id)
        }
    }

    private func broadcastDDP(_ data: Data) {
        let targets = lock.withLock { Array(subscribers.values) }
        for sub in targets { sub.yieldDDP(data) }
    }

    private func broadcastControl(_ data: Data) {
        let targets = lock.withLock { () -> [SubscriberLink] in
            if let decoded = try? JSONDecoder().decode(P2PControlMessage.self, from: data) {
                switch decoded {
                case .hello:
                    cachedHelloControl = data
                case .routesSync:
                    cachedRoutesSyncControl = data
                default:
                    break
                }
            }
            return Array(subscribers.values)
        }
        for sub in targets { sub.yieldControl(data) }
    }

    private func finishAllSubscribers() {
        let subs = lock.withLock { () -> [SubscriberLink] in
            let all = Array(subscribers.values)
            subscribers.removeAll()
            return all
        }
        for sub in subs { sub.finishStreams() }
    }
}
