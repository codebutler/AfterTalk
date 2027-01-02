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
import Utilities
public import AfterTalkChat
public import AppleTalkCore
public import AppleTalkRouter

private let bridgeLogger = Logger(label: "com.codebutler.aftertalk.p2p.bridge")

// MARK: - Control Channel Messages ("ctrl", reliable sequenced)

/// One network range a peer offers, with its distance and zones (`docs/P2P_PROTOCOL.md`).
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

/// Message on the `ctrl` channel between two peers (`docs/P2P_PROTOCOL.md`).
public enum P2PControlMessage: Codable, Equatable, Sendable {
    case hello(peerID: String, displayName: String, zoneName: String, virtualNetwork: UInt16, localNode: UInt8)
    case routesSync(routes: [P2PRouteAdvertisement])
    case routesDelta(added: [P2PRouteAdvertisement], removedStarts: [UInt16])
    case serviceCapabilities(allowAppleShare: Bool, allowPrinting: Bool)
    case keepalive
    case goodbye
    /// The exchange between two nodes that have the Lobby turned on (section 11).
    case lobby(LobbyMessage)
    /// The keys that the sender uses in the Lobby, with a signature that they are its own (section 11.1).
    case lobbyID(keys: Data, signature: Data)
    /// Whether the user of the sender is writing a message to the one of the recipient (section 11.8).
    case lobbyTyping(Bool)
    /// About a file that one of the two offered the other (section 11.9).
    case file(PeerFileMessage)

    /// The JSON for the channel. `/` stays as it is: a backslash before each one in Base64 can make a message too long.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(self)
    }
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
            // The permissions say what the peer may use here. An answer names what it offers itself.
            if datagram.payload.first.map({ $0 >> 4 }) == NBPConstants.lookupReply { return true }
            if let entityType = extractFirstNBPEntityType(datagram.payload) {
                if !policy.allowAppleShare, isFileServerNBPEntityType(entityType) { return false }
                if !policy.allowPrinting, isClassicPrinterNBPEntityType(entityType) { return false }
            }
            return true
        case DDPConstants.protocolIP:
            // The gateway gives access to the networks here, not to one service.
            return policy.allowLocalLANBridge
        default:
            // ATP/ASP/PAP traffic: allow if at least one service or LAN bridge is enabled
            return policy.allowAppleShare || policy.allowPrinting || policy.allowLocalLANBridge
        }
    }

    /// Whether `datagram` is the first packet of any use of a printer: a PAP `OpenConn` or `SendStatus`
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 10 pp. 10-10-10-14, Figs. 10-4 and 10-5).
    ///
    /// Both are ATP requests with the PAP function in the second user byte. ASP puts its function in the
    /// first user byte (Ch. 11), so a session ID can look like a PAP function. What tells them apart:
    /// - `OpenConn` (1) carries exactly four bytes, and the first is the client's ATP socket. Client
    ///   sockets are dynamic (`0x80...0xFE`, Ch. 4). The only AFP commands that high are `0xC0...`,
    ///   and those are longer.
    /// - `SendStatus` (8) has the connection ID 0, which is not an ASP function.
    static func isPAPContact(_ datagram: DDPDatagram) -> Bool {
        let bytes = [UInt8](datagram.payload)
        // ATP header (Ch. 9 Fig. 9-3): control, bitmap, transaction ID (2), user bytes (4). TReq = 01.
        guard datagram.protocolType == DDPConstants.protocolATP, bytes.count >= 8, bytes[0] & 0xC0 == 0x40 else {
            return false
        }
        switch bytes[5] {
        case 1: return bytes[6] == 0 && bytes[7] == 0 && bytes.count == 12 && bytes[8] >= 0x80
        case 8: return bytes[4] == 0
        default: return false
        }
    }

    /// The NBP packet to send to a peer: without the printers in a `LkUp-Reply` if it may not print, and
    /// without the file servers if it may not use AppleShare (*Inside AppleTalk, 2nd Ed.*, Ch. 7 Figs. 7-1
    /// and 7-2), or `nil` when no tuple is left. A lookup for all types is allowed, so the answers have to be
    /// filtered. Other packets pass unchanged.
    static func hidingServices(inNBP payload: Data, policy: PortForwardingPolicy) -> Data? {
        guard !policy.allowPrinting || !policy.allowAppleShare else { return payload }
        let bytes = [UInt8](payload)
        guard bytes.count >= 2, bytes[0] >> 4 == NBPConstants.lookupReply else { return payload }
        var kept: [UInt8] = [], count: UInt8 = 0
        var offset = 2
        for _ in 0..<(bytes[0] & 0x0F) {
            // Address (4) and enumerator (1), then object, type and zone as Pascal strings.
            let start = offset
            var fields: [ArraySlice<UInt8>] = []
            offset += 5
            for _ in 0..<3 {
                guard offset < bytes.count, offset + 1 + Int(bytes[offset]) <= bytes.count else { return nil }
                fields.append(bytes[(offset + 1)..<(offset + 1 + Int(bytes[offset]))])
                offset += 1 + Int(bytes[offset])
            }
            let type = AppleTalkNameCodec.decode(Data(fields[1]))
            if !policy.allowPrinting, isClassicPrinterNBPEntityType(type) { continue }
            if !policy.allowAppleShare, isFileServerNBPEntityType(type) { continue }
            kept += bytes[start..<offset]
            count += 1
        }
        guard count > 0 else { return nil }
        return Data([(NBPConstants.lookupReply << 4) | count, bytes[1]] + kept)
    }

    /// Whether `entityType` is that of a file server, `AFPServer` (*Inside AppleTalk, 2nd Ed.*, Ch. 13).
    static func isFileServerNBPEntityType(_ entityType: String) -> Bool {
        entityType.lowercased().contains("afpserver")
    }

    /// Returns `true` if `entityType` matches any Classic Mac AppleTalk printer NBP type
    /// (case-insensitive per *Inside AppleTalk, 2nd Ed.*, Ch. 7 pp. 7-4–7-6, Ch. 10 pp. 10-19–10-21):
    /// - PostScript LaserWriter (`"LaserWriter"`, `"LaserWriter_CSCP"`)
    /// - Apple ImageWriter II & LQ (`"ImageWriter"`, `"LQ"` per `LQ AppleTalk ImageWriter` `STR -4096`)
    /// - HP DeskWriter (`"DeskWriter"` per `DW 3.1 (AppleTalk)` `STR -4096`)
    /// - Apple Color StyleWriter / GrayShare / Printer Share (`"StyleWriter"`, `"StyleWriter1200"`,
    ///   `"ColorStyleWriter2400"`, `"ColorStyleWriterPro"`, `"GrayShare"`, `"Printer Share"`)
    /// - LaserWriter 300 and Canon BJC-4550 shared by a Mac (`"LWSelect300"`, `"BJC-4550.Backgrounder"`) and EPSON
    ///   Stylus (`"EPSONLQ2"`)
    public static func isClassicPrinterNBPEntityType(_ entityType: String) -> Bool {
        let lowered = entityType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["lq", "epsonlq2", "epson stylus color 880", "bjc-4550.backgrounder", "lwselect300"].contains(lowered) {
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
        return AppleTalkNameCodec.decode(Data(bytes[offset..<(offset + typeLen)]))
    }
}

// MARK: - Peer Network Ownership

/// Decides which AppleTalk network numbers a peer may use as a source, on both the
/// router-bridged (`P2PRouterPort`) and standalone (`P2PAppleTalkService`) paths.
///
/// AFP share access depends on which peer a source network belongs to
/// (`docs/P2P_PROTOCOL.md` §7.3 Invariant 4), so ownership comes only from the peer's
/// authenticated `"ctrl"` route advertisements after collision remapping, never from the
/// source field of a datagram or an NBP tuple, which the sender can fill in freely.
enum P2PNetworkOwnership {
    /// Most network numbers one peer may advertise in total. The alias pool has 25 000
    /// numbers, so a single peer cannot use it up.
    static let maxNetworksPerPeer = 8192
    /// Most separate ranges one peer may advertise.
    static let maxRangesPerPeer = 512

    /// Most zone names in all advertisements of one peer together. One network has at most 255
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 8).
    static let maxZonesPerPeer = 2048
    static let maxZonesPerRange = 255
    /// A zone name has at most 32 characters (Ch. 8), which are up to 4 bytes each in UTF-8.
    static let maxZoneNameBytes = 128

    /// Drops advertisements naming network 0 (which means "this network" and is never a
    /// routable number, *Inside AppleTalk, 2nd Ed.*, Ch. 4) or the startup range `0xFF00` to
    /// `0xFFFE` (p. 4-6), which no cable may have, and everything beyond the per-peer limits, also
    /// zone names. Keep only the result: a peer can send any amount.
    static func usableAdvertisements(_ adverts: [P2PRouteAdvertisement]) -> [P2PRouteAdvertisement] {
        var total = 0
        var zonesLeft = maxZonesPerPeer
        var kept: [P2PRouteAdvertisement] = []
        for adv in adverts {
            let range = AppleTalkNetworkRange(start: adv.networkStart, end: adv.networkEnd)
            guard range.start != 0, range.end <= 0xFEFF, kept.count < maxRangesPerPeer else { continue }
            let width = Int(range.end - range.start) + 1
            guard total + width <= maxNetworksPerPeer else { continue }
            total += width
            let zones = adv.zones.lazy.filter { !$0.isEmpty && $0.utf8.count <= maxZoneNameBytes }
                .prefix(min(maxZonesPerRange, zonesLeft))
            zonesLeft -= zones.count
            kept.append(P2PRouteAdvertisement(
                networkStart: adv.networkStart, networkEnd: adv.networkEnd, distance: adv.distance, zones: Array(zones)
            ))
        }
        return kept
    }

    /// Whether a datagram from the peer carries a source address the peer is entitled to:
    /// a unicast node on a network it advertised. Source network 0 is refused because the
    /// AFP layer treats an unknown network as the local LAN.
    static func ownsSource(of datagram: DDPDatagram, remapper: NetworkNumberRemapper) -> Bool {
        let source = datagram.source
        guard source.network != 0, source.node != 0, source.node != 0xFF else { return false }
        return remapper.hasMapping(forRemoteNetwork: source.network)
    }
}

// MARK: - P2PRouterPort (Hot-Pluggable Exterior Router Port with Auto Network Remapping)

/// Router port that carries DDP to one peer over the `ddp` channel (`docs/P2P_PROTOCOL.md`).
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
    /// The network derived from the peer's public key, which its router uses as its own address.
    private let peerVirtualNetwork: UInt16?
    private let occupiedRangesProvider: @Sendable () async -> [AppleTalkNetworkRange]
    /// Claims shared by every P2P port on the same router (`docs/P2P_PROTOCOL.md` §7.1).
    private let aliasRegistry: NetworkAliasRegistry
    /// Called with the peer's local (remapped) ranges whenever they change, and with an empty
    /// list on close, before the router learns the routes.
    private let onOwnedRangesChanged: (@Sendable ([AppleTalkNetworkRange]) -> Void)?
    /// Called with each datagram that is let in, in the network numbers used here, before anyone else sees it.
    private let onDatagramArrived: (@Sendable (DDPDatagram) -> Void)?
    /// Which services the peer may use. What it learned stays useful when a new port replaces this one.
    private let serviceGate: PeerServiceGate

    public nonisolated let remapper = NetworkNumberRemapper()
    private var policy: PortForwardingPolicy
    private var address: AppleTalkAddress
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
        serviceGate: PeerServiceGate = PeerServiceGate(),
        localPeerID: String,
        localDisplayName: String,
        localZoneName: String,
        localVirtualNetwork: UInt16,
        closesLinkOnClose: Bool = true,
        aliasRegistry: NetworkAliasRegistry = NetworkAliasRegistry(),
        occupiedRangesProvider: (@Sendable () async -> [AppleTalkNetworkRange])? = nil,
        onOwnedRangesChanged: (@Sendable ([AppleTalkNetworkRange]) -> Void)? = nil,
        onDatagramArrived: (@Sendable (DDPDatagram) -> Void)? = nil
    ) {
        let portID = "p2p-\(peerID.prefix(12))"
        self.id = portID
        self.peerID = peerID.lowercased()
        self.displayName = displayName
        self.isPublicGuest = isPublicGuest
        self.policy = policy
        self.link = link
        self.closesLinkOnClose = closesLinkOnClose
        self.peerVirtualNetwork = Data(canonicalPeerID: peerID).map { NodeIdentity.defaultVirtualNetwork(for: $0) }
        self.localPeerID = localPeerID.lowercased()
        self.localDisplayName = localDisplayName
        self.localZoneName = localZoneName
        self.localVirtualNetwork = localVirtualNetwork
        self.occupiedRangesProvider = occupiedRangesProvider ?? { [] }
        self.aliasRegistry = aliasRegistry
        self.onOwnedRangesChanged = onOwnedRangesChanged
        self.onDatagramArrived = onDatagramArrived
        self.serviceGate = serviceGate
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

    /// Returns true if `network` lies in one of this peer's remapped local ranges.
    public func ownsLocalNetwork(_ network: UInt16) -> Bool {
        if network == 0 { return false }
        return remapper.activeAliases.contains { $0.localAliasRange.contains(network) }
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
        serviceGate.willSend(datagram)
        var datagram = datagram
        if datagram.protocolType == DDPConstants.protocolNBP {
            guard let payload = P2PPacketPolicyFilter.hidingServices(inNBP: datagram.payload, policy: policy) else { return }
            if payload != datagram.payload {
                datagram = DDPDatagram(
                    source: datagram.source, destination: datagram.destination,
                    protocolType: datagram.protocolType, payload: payload, hopCount: datagram.hopCount
                )
            }
        }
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
        onOwnedRangesChanged?([])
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
        try await link.sendControl(message.encoded())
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
        case .hello:
            // Routes come from `routesSync`, which every node sends after `hello`.
            break

        case .routesSync(let routes):
            remoteRoutes = P2PNetworkOwnership.usableAdvertisements(routes)
            await applyRemoteRoutes(remoteRoutes)

        case .routesDelta(let added, let removedStarts):
            var updated = remoteRoutes.filter { !removedStarts.contains($0.networkStart) }
            for r in added {
                updated.removeAll { $0.networkStart == r.networkStart }
                updated.append(r)
            }
            remoteRoutes = P2PNetworkOwnership.usableAdvertisements(updated)
            await applyRemoteRoutes(remoteRoutes)

        case .serviceCapabilities, .keepalive, .lobby, .lobbyID, .lobbyTyping, .file:
            break

        case .goodbye:
            await handleLinkClosed()
        }
    }

    /// - Parameter adverts: Within the limits of ``P2PNetworkOwnership/usableAdvertisements(_:)``.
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
        onOwnedRangesChanged?(aliases.map(\.localAliasRange))

        let localRanges = Dictionary(aliases.map { ($0.remoteRange, $0.localAliasRange) }, uniquingKeysWith: { first, _ in first })
        var tuples: [AURPRouteTuple] = []
        var zonesByNet: [UInt16: [String]] = [:]

        for adv in adverts {
            let remoteRange = AppleTalkNetworkRange(start: adv.networkStart, end: adv.networkEnd)
            // No alias left for a colliding range: the route is not installed.
            guard let mapped = localRanges[remoteRange] else {
                bridgeLogger.warning("No free network range for \(remoteRange.start)-\(remoteRange.end) advertised by '\(displayName)'; route ignored")
                continue
            }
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
        // Ingress filter: only sources on networks this peer advertised (§7.3 Invariant 4).
        guard P2PNetworkOwnership.ownsSource(of: parsed, remapper: remapper) || isFromPeerRouter(parsed) else { return }
        guard P2PPacketPolicyFilter.shouldAcceptInbound(parsed, policy: policy),
              serviceGate.accepts(parsed, policy: policy) else { return }
        let rewritten = remapper.rewriteIngress(parsed)
        onDatagramArrived?(rewritten)
        let incoming = IncomingRouterPacket(
            portID: id,
            datagram: rewritten,
            sourceLinkAddress: nil,
            wasBroadcastOrMulticast: rewritten.destination.node == 0xFF
        )
        onPacketCallback?(incoming)
    }

    /// Whether the peer's router itself sent `datagram`. A router that bridges a LAN advertises
    /// only the cables behind it, not its own virtual network, but sends NBP `FwdReq`
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 7) and ZIP Queries (Ch. 8) from there. Nothing else is
    /// accepted from that network, so it can never be the client of a service.
    private func isFromPeerRouter(_ datagram: DDPDatagram) -> Bool {
        guard let peerVirtualNetwork, datagram.source.network == peerVirtualNetwork,
              (1...0xFD).contains(datagram.source.node) else { return false }
        return datagram.protocolType == DDPConstants.protocolNBP || datagram.protocolType == ZIPConstants.ddpProtocolType
    }

    private func handleLinkClosed() async {
        guard isOpen else { return }
        isOpen = false
        aliasRegistry.release(portID: id, remapper: remapper)
        onOwnedRangesChanged?([])
        await onExteriorEventCallback?(.peerDisconnected(portID: id))
    }
}

// MARK: - P2PAppleTalkService (Direct AppleTalkDatagramIO Multiplexer for Standalone P2P)

/// Multiplexes all connected `PeerChannelLink` instances into a single `AppleTalkDatagramIO`
/// so `AFPServerCore`, `AFPClient`, `PAPClient`, `PAPServer`, and `NBPBrowseService` work
/// directly over P2P even when no local Ethernet/LToUDP router is active!
public actor P2PAppleTalkService: AppleTalkDatagramIO, AppleTalkSelfAddressingIO {
    /// A linked peer, with its network numbers and what it may send.
    private struct AttachedPeer {
        let peerID: String
        let displayName: String
        let isPublicGuest: Bool
        let link: any PeerChannelLink
        let remapper: NetworkNumberRemapper
        var policy: PortForwardingPolicy
        /// The network derived from the peer's public key; it always belongs to the peer.
        let virtualNetwork: UInt16
        /// The peer's latest `"ctrl"` route advertisements, without the zones, which nothing here uses.
        var adverts: [P2PRouteAdvertisement] = []
        /// Whether the peer has sent its networks over this link. An offer to a peer that is offline never gets so far.
        var hasSentNetworks = false
        /// This node's sockets that contacted a server of the peer (``isClientContact(_:)``).
        var clientSockets: Set<UInt8> = []
        var rxTask: Task<Void, Never>?
        var ctrlTask: Task<Void, Never>?
        /// Distinguishes this attachment from a later one for the same peer.
        let attachID = UUID()

        func cancelTasks() {
            rxTask?.cancel()
            ctrlTask?.cancel()
        }
    }

    private var localAddress: AppleTalkAddress
    private var localZone: String
    private var peers: [String: AttachedPeer] = [:]
    /// The networks of peers that are gone, which no other peer may have yet.
    private var departed = DepartedNetworks()
    /// Which services each peer may use, shared with its router port.
    nonisolated let serviceGates = PeerServiceGates()
    private let firewall = PacketFirewall()
    private var firewallLog = PacketFirewallLog.shared
    /// The socket of a MacIP gateway.
    private static let macIPSocket: UInt8 = 72
    /// Most unread datagrams kept. DDP is best effort, so the oldest is dropped when no
    /// service reads the queue.
    static let maxPendingDatagrams = 1024
    /// Received datagrams that nobody has read yet.
    private let received = DatagramQueue(capacity: maxPendingDatagrams)
    private var isOpen = true
    private var gameLobbySockets: Set<UInt8> = []
    private var egressQueue = P2PGameModePriorityQueue<(id: UInt64, link: any PeerChannelLink, wire: Data)>(maxDepth: 256)
    private var nextEgressID: UInt64 = 0
    private var isDrainingEgress = false
    private var onPeerRangesChanged: (@Sendable (String, [AppleTalkNetworkRange], AppleTalkNetworkRange?) -> Void)?
    private var externallyOccupiedRanges: (@Sendable (String) async -> [AppleTalkNetworkRange])?
    private var isPrinterSocket: (@Sendable (UInt8) -> Bool)?
    private var onDatagramArrived: (@Sendable (_ peerID: String, DDPDatagram) -> Void)?

    public init(virtualNetwork: UInt16, localNode: UInt8 = 1, localZone: String = ComputerName.fallback) {
        self.localAddress = AppleTalkAddress(network: virtualNetwork, node: localNode, socket: 0)
        self.localZone = localZone
    }

    /// Keeps what a test blocks out of the log that every other test shares.
    func setFirewallLog(_ log: PacketFirewallLog) { firewallLog = log }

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

    /// Installs a callback fired with a peer's complete set of local (remapped) network ranges
    /// whenever its attachment or route advertisements change them, and with an empty list when
    /// the peer is detached. The last argument is the local range of the peer's own network, which
    /// follows from its public key; the other ranges are the peer's claims (`docs/P2P_PROTOCOL.md`
    /// §6). It is nil when the peer is detached.
    public func setPeerRangesCallback(
        _ callback: (@Sendable (String, [AppleTalkNetworkRange], AppleTalkNetworkRange?) -> Void)?
    ) {
        self.onPeerRangesChanged = callback
    }

    /// Installs a provider of ranges in use outside this service (local router cables and other
    /// peers' router ports), given the peer whose own ranges to leave out.
    public func setOccupiedRangesProvider(_ provider: (@Sendable (String) async -> [AppleTalkNetworkRange])?) {
        self.externallyOccupiedRanges = provider
    }

    /// Installs the check for sockets of this node that a printer uses, also for a connection
    /// that is open. Only peers with `allowPrinting` reach those, whatever protocol the printer uses: PAP, or ADSP for a StyleWriter.
    func setPrinterSocketCheck(_ check: (@Sendable (UInt8) -> Bool)?) {
        isPrinterSocket = check
    }

    /// Installs a callback for each datagram that is let in from a peer, in the network numbers used here. It runs
    /// before any service can read the datagram.
    func setArrivalCallback(_ callback: (@Sendable (_ peerID: String, DDPDatagram) -> Void)?) {
        onDatagramArrived = callback
    }

    /// Whether a printer uses `socket` of this node and the peer may not print.
    func isClosedToPeer(_ peerID: String, socket: UInt8) -> Bool {
        peers[peerID]?.policy.allowPrinting != true && isPrinterSocket?(socket) == true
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
        for (key, peer) in peers {
            peer.cancelTasks()
            reserveNetworks(of: peer)
            onPeerRangesChanged?(key, [], nil)
        }
        peers.removeAll()
        // Not closed for good: the service can be opened again.
        received.reset()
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
        peers.removeValue(forKey: key)?.cancelTasks()

        var entry = AttachedPeer(
            peerID: key,
            displayName: displayName,
            isPublicGuest: isPublicGuest,
            link: link,
            remapper: NetworkNumberRemapper(),
            policy: policy,
            virtualNetwork: remoteVirtualNetwork
        )
        entry.remapper.remember(departed.aliases(ofPeer: key))
        let attachID = entry.attachID
        let stream = link.incomingDDP
        entry.rxTask = Task { [weak self] in
            for await raw in stream {
                guard let self else { break }
                await self.handlePeerDDP(peerID: key, attachID: attachID, raw: raw)
            }
        }
        let control = link.incomingControl
        entry.ctrlTask = Task { [weak self] in
            for await raw in control {
                guard let self else { break }
                await self.handlePeerControl(peerID: key, attachID: attachID, raw: raw)
            }
        }
        peers[key] = entry
        // Map the peer's own virtual network now, before any datagram can be handled.
        updateMappings(peerID: key, external: [])
    }

    public func detachPeer(peerID: String) {
        let key = peerID.lowercased()
        guard let removed = peers.removeValue(forKey: key) else { return }
        removed.cancelTasks()
        reserveNetworks(of: removed)
        // A guest does not come back with the same sessions.
        if removed.isPublicGuest { serviceGates.remove(peerID: key) }
        onPeerRangesChanged?(key, [], nil)
    }

    /// Keeps the networks of a peer that is gone for it. Strangers can come and go as often as they like, so
    /// of a guest only its own network is kept, not those that it advertised.
    private func reserveNetworks(of peer: AttachedPeer) {
        // The peer never came back, so what is reserved since it left still counts.
        if !peer.hasSentNetworks, !departed.aliases(ofPeer: peer.peerID).isEmpty { return }
        let own = AppleTalkNetworkRange(start: peer.virtualNetwork, end: peer.virtualNetwork)
        let aliases = peer.remapper.activeAliases.filter { !peer.isPublicGuest || $0.remoteRange == own }
        departed.reserve(aliases, ofPeer: peer.peerID, isGuest: peer.isPublicGuest)
    }

    /// Recomputes a peer's network mappings, for example after a router port for the peer (and
    /// with it a set of local cable ranges) has been attached.
    public func refreshPeerMappings(peerID: String) async {
        let key = peerID.lowercased()
        guard let attachID = peers[key]?.attachID else { return }
        let external = await externallyOccupiedRanges?(key) ?? []
        guard peers[key]?.attachID == attachID else { return }
        updateMappings(peerID: key, external: external)
    }

    /// Ranges in use on this service by the node itself and by every peer except `peerID`, also those kept for
    /// peers that are gone.
    public func occupiedRanges(excludingPeer peerID: String) -> [AppleTalkNetworkRange] {
        let key = peerID.lowercased()
        var ranges = [AppleTalkNetworkRange(start: localAddress.network, end: localAddress.network)]
        for (other, peer) in peers where other != key {
            ranges.append(contentsOf: peer.remapper.activeAliases.map(\.localAliasRange))
        }
        ranges += departed.ranges(excludingPeer: key)
        return ranges
    }

    /// Tracks the peer's `hello` / `routesSync` / `routesDelta` messages (`docs/P2P_PROTOCOL.md`
    /// §6), so hosts on a LAN the peer bridges can reach this node's services.
    private func handlePeerControl(peerID: String, attachID: UUID, raw: Data) async {
        guard isOpen, var peer = peers[peerID], peer.attachID == attachID,
              let message = try? JSONDecoder().decode(P2PControlMessage.self, from: raw) else { return }
        switch message {
        case .routesSync(let routes):
            peer.adverts = routes
        case .routesDelta(let added, let removedStarts):
            peer.adverts.removeAll { adv in
                removedStarts.contains(adv.networkStart) || added.contains { $0.networkStart == adv.networkStart }
            }
            peer.adverts.append(contentsOf: added)
        case .hello, .serviceCapabilities, .keepalive, .goodbye, .lobby, .lobbyID, .lobbyTyping, .file:
            // The virtual network in `hello` is a claim; the real one follows from the peer's
            // public key and is already mapped.
            return
        }
        peer.hasSentNetworks = true
        peer.adverts = P2PNetworkOwnership.usableAdvertisements(peer.adverts.map {
            P2PRouteAdvertisement(networkStart: $0.networkStart, networkEnd: $0.networkEnd, distance: $0.distance, zones: [])
        })
        peers[peerID] = peer
        await refreshPeerMappings(peerID: peerID)
    }

    /// Networks a standalone node never uses unchanged for a peer: the low numbers private LANs
    /// normally use and the startup range `65280...65534` (*Inside AppleTalk, 2nd Ed.*, Ch. 4).
    /// This node does not know the cables around it, so an identity mapping there could take
    /// over the numbers of a real local network. Peers' virtual networks lie between the two.
    private static let neverIdentityRanges = [
        AppleTalkNetworkRange(start: 1, end: 9999),
        AppleTalkNetworkRange(start: 65000, end: 65535),
    ]

    private func updateMappings(peerID key: String, external: [AppleTalkNetworkRange]) {
        guard let peer = peers[key] else { return }
        // The key-derived network comes first, so advertised routes cannot displace it.
        var remote = [AppleTalkNetworkRange(start: peer.virtualNetwork, end: peer.virtualNetwork)]
        var known = Set(remote)
        for adv in peer.adverts {
            let range = AppleTalkNetworkRange(start: adv.networkStart, end: adv.networkEnd)
            if known.insert(range).inserted { remote.append(range) }
        }
        let aliases = peer.remapper.updateMappings(
            remoteRanges: remote,
            occupiedRanges: occupiedRanges(excludingPeer: key) + external + Self.neverIdentityRanges
        )
        onPeerRangesChanged?(
            key, aliases.map(\.localAliasRange),
            aliases.first { $0.remoteRange == remote[0] }?.localAliasRange
        )
    }

    public func updatePeerPolicy(peerID: String, policy: PortForwardingPolicy) {
        let key = peerID.lowercased()
        peers[key]?.policy = policy
    }

    /// Resolve which P2P peer owns a given workstation AppleTalk address (for `AFPServerConfig.sessionOriginResolver`).
    public func resolveOrigin(for address: AppleTalkAddress?) -> (peerID: String, displayName: String, isPublicGuest: Bool)? {
        guard let net = address?.network, net != 0 else { return nil }
        for peer in peers.values {
            if peer.remapper.activeAliases.contains(where: { $0.localAliasRange.contains(net) }) {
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
            payload: protocolType == DDPConstants.protocolNBP ? namingThisNode(inNBP: payload) : payload
        )

        // Broadcast / NBP lookup -> fan out to all connected peers
        if destination.network == 0 || destination.node == 0xFF {
            let priority = P2PGameModeClassifier.classify(datagram, gameLobbySockets: gameLobbySockets)
            for peer in peers.values {
                guard let wire = wireForm(of: datagram, for: peer) else { continue }
                try? await dispatchEgress(wire: wire, to: peer.link, priority: priority)
            }
            return
        }

        // Unicast -> route to the peer owning destination.network
        if let target = peers.values.first(where: {
            $0.remapper.activeAliases.contains(where: { $0.localAliasRange.contains(destination.network) })
        }) {
            // Not the file server's own socket, which a client may have had before the server started.
            if sourceSocket != P2PManager.afpSocket, Self.isClientContact(datagram) {
                peers[target.peerID]?.clientSockets.insert(sourceSocket)
            }
            guard let wire = wireForm(of: datagram, for: target) else { return }
            let priority = P2PGameModeClassifier.classify(datagram, gameLobbySockets: gameLobbySockets)
            try await dispatchEgress(wire: wire, to: target.link, priority: priority)
            return
        }

        // Nobody owns the network, for example because the peer's link just went down. The datagram
        // may hold that peer's data, so no other peer may see it (`docs/P2P_PROTOCOL.md` §7.3).
        bridgeLogger.debug("No peer has network \(destination.network); dropping a type \(protocolType) datagram")
    }

    /// A datagram as it goes to one peer: in the peer's network numbers, and with only the names of
    /// services that the peer may use.
    /// - Returns: nil if nothing is left of it for this peer.
    private func wireForm(of datagram: DDPDatagram, for peer: AttachedPeer) -> Data? {
        serviceGates.gate(forPeer: peer.peerID).willSend(datagram)
        var payload = datagram.payload
        if datagram.protocolType == DDPConstants.protocolNBP {
            guard let visible = P2PPacketPolicyFilter.hidingServices(inNBP: payload, policy: peer.policy) else {
                return nil
            }
            payload = visible
        }
        let rewritten = peer.remapper.rewriteEgress(DDPDatagram(
            source: datagram.source, destination: datagram.destination,
            protocolType: datagram.protocolType, payload: payload
        ))
        return DDPHelper.buildLongHeader(
            destination: rewritten.destination,
            source: rewritten.source,
            protocolType: rewritten.protocolType,
            payload: rewritten.payload
        )
    }

    /// Makes an outgoing NBP `LkUp` or `LkUp-Reply` name this node's own address.
    ///
    /// A browser host mirrors both here from its in-page node, whose address (usually in the
    /// startup range) means nothing to the peer. The datagram's source is this service's
    /// address, so the tuples (*Inside AppleTalk, 2nd Ed.*, Ch. 7, Fig. 7-2) must name it too:
    /// a peer only routes to, and only accepts, networks that were advertised to it.
    private func namingThisNode(inNBP payload: Data) -> Data {
        var bytes = [UInt8](payload)
        guard bytes.count >= 2 else { return payload }
        // Byte 0: function in the high nibble, tuple count in the low nibble; byte 1: NBP ID.
        let function = bytes[0] >> 4
        guard function == NBPConstants.lookup || function == NBPConstants.lookupReply else { return payload }
        var offset = 2
        for _ in 0..<Int(bytes[0] & 0x0F) {
            // Tuple: network (2), node (1), socket (1), enumerator (1), then three
            // length-prefixed strings (object, type, zone).
            guard offset + 5 <= bytes.count else { return payload }
            bytes[offset] = UInt8(localAddress.network >> 8)
            bytes[offset + 1] = UInt8(localAddress.network & 0xFF)
            bytes[offset + 2] = localAddress.node
            offset += 5
            for _ in 0..<3 {
                guard offset < bytes.count else { return payload }
                offset += 1 + Int(bytes[offset])
            }
        }
        return Data(bytes)
    }

    private func dispatchEgress(
        wire: Data,
        to link: any PeerChannelLink,
        priority: P2PDDPPriority
    ) async throws {
        nextEgressID &+= 1
        let ownID = nextEgressID
        egressQueue.enqueue((id: ownID, link: link, wire: wire), priority: priority)
        guard !isDrainingEgress else { return }
        isDrainingEgress = true
        defer { isDrainingEgress = false }
        // The queue holds datagrams for all peers: one that cannot be reached must not hold up the
        // others, and only the caller whose own datagram failed gets the error.
        var ownError: (any Error)?
        while isOpen, let next = egressQueue.dequeue() {
            do {
                try await next.element.link.sendDDP(next.element.wire)
            } catch {
                bridgeLogger.debug("Could not send a datagram to \(next.element.link.peerID.prefix(12)): \(error)")
                if next.element.id == ownID { ownError = error }
            }
        }
        if let ownError { throw ownError }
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
        guard isOpen else { throw AppleTalkIOError.deviceClosed }
        return try await received.pop()
    }

    /// Whether `datagram` belongs to something this node asked of the peer. The permissions say what the peer
    /// may use here, so they do not apply to that.
    ///
    /// - ATP to a socket from which this node contacted a server of the peer: responses, and the server's own
    ///   requests on the session, such as `Tickle` and `WriteContinue` (Ch. 11 pp. 11-14-11-19).
    /// - ADSP to a socket from which this node opened a connection to the peer, such as a shared StyleWriter's
    ///   (Ch. 12). Only a new connection from the peer is not an answer.
    private func isAnswer(_ datagram: DDPDatagram, from peer: AttachedPeer) -> Bool {
        guard [DDPConstants.protocolATP, DDPConstants.protocolADSP].contains(datagram.protocolType) else { return false }
        // A server never opens a session or asks for a status, so that is not an answer. The socket may
        // belong to a server of this node by now.
        return peer.clientSockets.contains(datagram.destination.socket) && !Self.isClientContact(datagram)
    }

    /// Whether `datagram` is a client's first request to a server: ASP `GetStatus` (3) or `OpenSess` (4)
    /// (Ch. 11), a PAP contact, or ADSP's Open Connection Request (Ch. 12 p. 12-14). A server never sends these, so
    /// its sockets are never taken for a client's.
    static func isClientContact(_ datagram: DDPDatagram) -> Bool {
        if datagram.protocolType == DDPConstants.protocolADSP {
            return datagram.payload.dropFirst(12).first.map { ADSPDescriptor(rawValue: $0).controlCode } == .openRequest
        }
        let bytes = [UInt8](datagram.payload.prefix(6))
        guard datagram.protocolType == DDPConstants.protocolATP, bytes.count == 6, bytes[0] & 0xC0 == 0x40 else {
            return false
        }
        // The second user byte is 0 in GetStatus (Fig. 11-11), and the client's session socket in OpenSess
        // (Fig. 11-10). In PAP it is a function, 1 to 9, and the first is a connection ID, which may be 3 or 4.
        return bytes[4] == 3 && bytes[5] == 0 || bytes[4] == 4 && bytes[5] > 9 || P2PPacketPolicyFilter.isPAPContact(datagram)
    }

    private func handlePeerDDP(peerID: String, attachID: UUID, raw: Data) {
        guard isOpen, let peer = peers[peerID], peer.attachID == attachID,
              let parsed = DDPHelper.parse(raw, lapType: 2) else { return }
        // Ingress filter: only sources on networks this peer advertised (§7.3 Invariant 4).
        guard P2PNetworkOwnership.ownsSource(of: parsed, remapper: peer.remapper) else { return }
        guard !isClosedToPeer(peerID, socket: parsed.destination.socket) else { return }
        // A MacIP gateway on this node leads to the networks here. Peers on this path are not bridged to
        // those, so they get neither IP nor an address.
        guard parsed.protocolType != DDPConstants.protocolIP, parsed.destination.socket != Self.macIPSocket else { return }
        guard P2PPacketPolicyFilter.shouldAcceptInbound(parsed, policy: peer.policy)
                && serviceGates.gate(forPeer: peerID).accepts(parsed, policy: peer.policy)
                || isAnswer(parsed, from: peer) else { return }
        let rewritten = peer.remapper.rewriteIngress(parsed)

        // In the web demo this leads to the Macs in the page.
        if let rule = firewall.violation(in: rewritten) {
            // The router port of the same peer records what is for the networks behind it.
            if rewritten.destination.network == 0 || rewritten.destination.network == localAddress.network {
                firewallLog.record(rule, origin: P2PManager.routerPortID(peerID: peerID), datagram: rewritten)
            }
            return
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
            if nbpReq.function == NBPConstants.fwdReq || nbpReq.function == NBPConstants.brRq,
               let lkUpPayload = NBPBuilder.rewriteFunction(rewritten.payload, to: NBPConstants.lookup) {
                effectivePayload = lkUpPayload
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
        onDatagramArrived?(peerID, rewritten)
        received.push(dgram)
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
public final class PeerChannelLinkFanout: Sendable {
    /// Marks a link that is one reader's view of a shared one.
    internal protocol SubscriberLinkView: PeerChannelLink {}

    /// What one reader of the link sees of it.
    private final class SubscriberLink: SubscriberLinkView {
        let id = UUID()
        let peerID: String
        let isRelayed: Bool
        let incomingDDP: AsyncStream<Data>
        let incomingControl: AsyncStream<Data>
        private let ddpCont: AsyncStream<Data>.Continuation
        private let ctrlCont: AsyncStream<Data>.Continuation
        private weak let parent: PeerChannelLinkFanout?

        init(parent: PeerChannelLinkFanout, replayControl: [Data]) {
            self.parent = parent
            self.peerID = parent.upstream.peerID
            self.isRelayed = parent.upstream.isRelayed
            let (dStream, dCont) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(2048))
            let (cStream, cCont) = AsyncStream.makeStream(
                of: Data.self, bufferingPolicy: .bufferingOldest(PeerChannelLinkFanout.maxUnreadControl)
            )
            self.incomingDDP = dStream
            self.ddpCont = dCont
            self.incomingControl = cStream
            self.ctrlCont = cCont
            for payload in replayControl {
                cCont.yield(payload)
            }
        }

        func yieldDDP(_ data: Data) { ddpCont.yield(data) }
        /// False when the reader is so far behind that the message was dropped.
        func yieldControl(_ data: Data) -> Bool {
            if case .dropped = ctrlCont.yield(data) { return false }
            return true
        }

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

    /// Most control messages one subscriber may leave unread. They are at most 256 KiB each, and
    /// applying routes is slower than receiving them, so a peer could otherwise fill the memory.
    static let maxUnreadControl = 64

    private struct State {
        var subscribers: [UUID: SubscriberLink] = [:]
        var cachedHelloControl: Data?
        var cachedRoutesSyncControl: Data?
        var isClosed = false
        /// What reads the link, until it is closed.
        var pumps: [Task<Void, Never>] = []
        var lobbyHandler: (@Sendable (P2PControlMessage) async -> Void)?
        var earlyLobbyID: P2PControlMessage?

        mutating func takeSubscribers() -> [SubscriberLink] {
            defer { subscribers.removeAll() }
            return Array(subscribers.values)
        }
    }

    public let upstream: any PeerChannelLink
    private let state = Locked(State())

    public init(upstream: any PeerChannelLink) {
        self.upstream = upstream
        let ddpStream = upstream.incomingDDP
        let ctrlStream = upstream.incomingControl
        let ddpPump = Task { [weak self] in
            for await raw in ddpStream {
                guard let self else { break }
                self.broadcastDDP(raw)
            }
            self?.finishAllSubscribers()
        }
        let controlPump = Task { [weak self] in
            for await raw in ctrlStream {
                guard let self else { break }
                await self.broadcastControl(raw)
            }
        }
        state.withLock { $0.pumps = [ddpPump, controlPump] }
    }

    /// Creates an independent `PeerChannelLink` view receiving every inbound DDP/control frame.
    /// Closing the returned view only unsubscribes that view without closing `upstream`.
    public func makeSubscriber(replayControl: Bool = false) -> any PeerChannelLink {
        state.withLock { state in
            let replay = replayControl ? [state.cachedHelloControl, state.cachedRoutesSyncControl].compactMap { $0 } : []
            let sub = SubscriberLink(parent: self, replayControl: replay)
            if state.isClosed {
                sub.finishStreams()
            } else {
                state.subscribers[sub.id] = sub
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
        let (pumps, subs) = state.withLock { state in
            state.isClosed = true
            defer { state.pumps = [] }
            return (state.pumps, state.takeSubscribers())
        }
        for pump in pumps { pump.cancel() }
        for sub in subs { sub.finishStreams() }
        await upstream.close()
    }

    private func removeSubscriber(id: UUID) {
        state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
    }

    private func broadcastDDP(_ data: Data) {
        let targets = state.withLock { Array($0.subscribers.values) }
        for sub in targets { sub.yieldDDP(data) }
    }

    /// Takes the messages of the Lobby from now on, one after the other. Without a handler they are
    /// dropped, because the exchange starts again later.
    /// - Returns: The peer's Lobby ID if it came before. The peer tells it only once.
    func setLobbyHandler(_ handler: @escaping @Sendable (P2PControlMessage) async -> Void) -> P2PControlMessage? {
        state.withLock { state in
            state.lobbyHandler = handler
            defer { state.earlyLobbyID = nil }
            return state.earlyLobbyID
        }
    }

    private func broadcastControl(_ data: Data) async {
        let message = try? JSONDecoder().decode(P2PControlMessage.self, from: data)
        switch message {
        case .lobby, .lobbyID, .lobbyTyping, .file:
            // Waiting here leaves later messages with the link, which limits how many it keeps.
            guard let message else { return }
            let handler = state.withLock {
                if $0.lobbyHandler == nil, case .lobbyID = message { $0.earlyLobbyID = message }
                return $0.lobbyHandler
            }
            await handler?(message)
            return
        default: break
        }
        let targets = state.withLock { state in
            switch message {
            case .hello:
                state.cachedHelloControl = data
            case .routesSync:
                state.cachedRoutesSyncControl = data
            default:
                break
            }
            return Array(state.subscribers.values)
        }
        var isKeepingUp = true
        for sub in targets where !sub.yieldControl(data) { isKeepingUp = false }
        // `"ctrl"` is an ordered channel whose messages build on each other, so none may be left out.
        if !isKeepingUp {
            bridgeLogger.warning("Closing the link to \(upstream.peerID.prefix(12)): too many unread control messages")
            Task { await close() }
        }
    }

    private func finishAllSubscribers() {
        for sub in state.withLock({ $0.takeSubscribers() }) { sub.finishStreams() }
    }
}
