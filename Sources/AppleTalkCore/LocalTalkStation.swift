// LocalTalkStation.swift
// AppleTalkCore
//
// What an end node on a LocalTalk link knows and does with packets, whether its frames travel over
// UDP (``LToUDPService``) or through a TashTalk adapter (``TashTalkService``). The services keep what
// differs: how frames are carried, and who answers `lapENQ`.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// An end node on a non-extended LocalTalk link: its address, its router, and how it packs, addresses
/// and unpacks DDP packets (*Inside AppleTalk, 2nd Ed.*, Ch. 1 and Ch. 4).
struct LocalTalkStation: Sendable {
    /// Our address, once a node ID has been acquired. The network number is 0 while it is unknown.
    var address: AppleTalkAddress?
    /// Name of the link in ``AppleTalkInterfaceTrafficRegistry``, for the Network Map.
    var interface: String?

    private var router: AppleTalkRouterInfo?
    private var routerExpiresAt: ContinuousClock.Instant?

    // MARK: - Router and network number

    /// `A-ROUTER`: the router to send packets for other networks to, unless it has been silent for too
    /// long (*Inside AppleTalk, 2nd Ed.*, Ch. 5 p. 5-20).
    var activeRouter: AppleTalkRouterInfo? {
        if let routerExpiresAt, ContinuousClock.now >= routerExpiresAt { return nil }
        return router
    }

    /// The link's network number (`THIS-NET`): ours, or else the router's, or 0 while neither is known.
    var network: UInt16 {
        address?.network ?? activeRouter?.networkRange.start ?? 0
    }

    /// Take `node` as our node ID.
    mutating func claim(node: UInt8) {
        address = AppleTalkAddress(network: network, node: node, socket: 0)
    }

    /// Set or forget the router. It is believed to exist for `lifetime`, or until RTMP Data says
    /// otherwise if that is `nil`.
    mutating func setRouter(_ newRouter: AppleTalkRouterInfo?, lifetime: Duration?) {
        router = newRouter
        routerExpiresAt = newRouter == nil ? nil : lifetime.map { ContinuousClock.now + $0 }
        if let newRouter, address?.network == 0 { adoptNetwork(newRouter.networkRange.start) }
    }

    /// A node on a non-extended network starts with network number 0 and takes the number from a router
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-7, Ch. 5 pp. 5-12–5-13). It sets the number again at every
    /// RTMP Data or Response packet (Ch. 5 p. 5-18), so it follows when the router gives the link another.
    private mutating func adoptNetwork(_ number: UInt16) {
        guard number != 0, let current = address, current.network != number else { return }
        address = AppleTalkAddress(network: number, node: current.node, socket: current.socket)
    }

    /// Learn from RTMP Data that a router sends every 10 seconds (*Inside AppleTalk, 2nd Ed.*, Ch. 5
    /// p. 5-20). What ZIP told about the zones stays while the router was not lost in between.
    private mutating func learnRouter(from datagram: AppleTalkDatagram) {
        guard datagram.protocolType == RTMPConstants.dataProtocolType,
              let rtmp = RTMPParser.parseData(datagram.payload) else { return }
        let known = activeRouter
        router = AppleTalkRouterInfo(
            address: rtmp.routerAddress,
            networkRange: rtmp.networkRange,
            isExtended: rtmp.isExtended,
            defaultZone: known?.defaultZone,
            multicastAddress: known?.multicastAddress,
            onlyOneZone: known?.onlyOneZone ?? false,
            useBroadcast: known?.useBroadcast ?? false
        )
        routerExpiresAt = ContinuousClock.now + .seconds(Int(RTMPConstants.agingTimeout))
        adoptNetwork(rtmp.routerNet)
    }

    // MARK: - Sending

    /// The node that a frame for `destination` goes to: the router for another network, or else the
    /// destination itself, which may be the broadcast node `0xFF` (*Inside AppleTalk, 2nd Ed.*, Ch. 4
    /// pp. 4-18–4-19).
    func nextHopNode(for destination: AppleTalkAddress) -> UInt8 {
        // Network 0 means this network, and 0xFF00...0xFFFE is the startup range, which routers do not
        // forward (Ch. 4 p. 4-8).
        guard let router = activeRouter,
              destination.network != 0,
              !router.networkRange.contains(destination.network),
              !(0xFF00...0xFFFE).contains(destination.network) else {
            return destination.node
        }
        return router.address.node
    }

    /// Pack a DDP packet from us. ``LLAPFrame/fromDDP(destination:source:nextHopNode:protocolType:payload:hopCount:checksum:preferShortDDP:)``
    /// chooses between the short and the long header.
    func frame(
        to destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        preferShortDDP: Bool
    ) -> LLAPFrame {
        LLAPFrame.fromDDP(
            destination: destination,
            source: AppleTalkAddress(network: address?.network ?? 0, node: address?.node ?? 0, socket: sourceSocket),
            nextHopNode: nextHopNode(for: destination),
            protocolType: protocolType,
            payload: payload,
            preferShortDDP: preferShortDDP
        )
    }

    // MARK: - Receiving

    /// Unpack a data frame heard on the link. Returns the datagram if it is for us and we have an
    /// address. Routers are learned from, and the traffic between two other stations is noted.
    ///
    /// - Parameter isClaimed: Whether a node ID is ours besides that of ``address``.
    mutating func receive(_ frame: LLAPFrame, isClaimed: (UInt8) -> Bool = { _ in false }) -> AppleTalkDatagram? {
        guard frame.lapType == LToUDPConstants.lapDDPShort || frame.lapType == LToUDPConstants.lapDDPLong else {
            return nil
        }
        let node = address?.node
        if let node {
            guard frame.destinationNode == node || frame.destinationNode == 0xFF || isClaimed(frame.destinationNode) else {
                // A frame between two others, which every station on the link can hear
                // (Ch. 1 p. 1-5, Ch. 4 pp. 4-6–4-8).
                if let interface {
                    LLAPTrafficObserver.recordThirdPartyFlow(
                        lapType: frame.lapType, destination: frame.destinationNode, source: frame.sourceNode,
                        payload: frame.payload, network: network, node: node, interface: interface
                    )
                }
                return nil
            }
        } else {
            // Before we have a node ID, only broadcasts matter, such as RTMP Data.
            guard frame.destinationNode == 0xFF else { return nil }
        }

        // Nodes 0 and 0xFF never send (Ch. 1 p. 1-5, Ch. 4 pp. 4-6–4-7; tashrouter #8).
        guard let ddp = frame.toDDPDatagram(localNetwork: network), DDPWireDoctor.isValidSource(ddp) else { return nil }
        // A long header names its destination itself. Node 0 stands for any router (Ch. 4 p. 4-7).
        if let node, !ddp.isShortHeader {
            let destination = ddp.destination.node
            guard destination == node || destination == 0xFF || destination == 0 || isClaimed(destination) else { return nil }
        }

        let datagram = AppleTalkDatagram(
            sourceNet: ddp.source.network,
            sourceNode: ddp.source.node,
            sourceSocket: ddp.source.socket,
            destinationNet: ddp.destination.network,
            destinationNode: ddp.destination.node,
            destinationSocket: ddp.destination.socket,
            protocolType: ddp.protocolType,
            payload: ddp.payload
        )
        learnRouter(from: datagram)
        return node == nil ? nil : datagram
    }

    // MARK: - Traffic records

    /// Count a packet we sent.
    func recordSent(to destination: AppleTalkAddress) {
        guard let interface else { return }
        AppleTalkInterfaceTrafficRegistry.shared.recordTx(
            interface: interface, destinationNetwork: destination.network, destinationNode: destination.node
        )
    }

    /// Count a packet that was delivered to a caller.
    func recordDelivered(_ datagram: AppleTalkDatagram) {
        guard let interface else { return }
        AppleTalkInterfaceTrafficRegistry.shared.recordRx(
            interface: interface, sourceNetwork: datagram.sourceNet, sourceNode: datagram.sourceNode
        )
    }
}

/// A service that is an end node on a LocalTalk link.
protocol LocalTalkEndNode: Actor, AppleTalkDatagramIO {
    var station: LocalTalkStation { get }
}

extension LocalTalkEndNode {
    /// Ask for a router and wait up to 250 ms for the answer, unless one is known already.
    ///
    /// A node that has just started on a non-extended network broadcasts an RTMP Request, and routers
    /// answer with their address and the network number (*Inside AppleTalk, 2nd Ed.*, Ch. 5
    /// pp. 5-12–5-13). Otherwise it could reach no other network until the next RTMP Data, which comes
    /// every 10 seconds. The answer reaches ``station`` through ``LocalTalkStation/receive(_:isClaimed:)``.
    func askForRouter() async {
        guard station.network == 0, station.activeRouter == nil else { return }
        try? await sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: RTMPConstants.socket),
            sourceSocket: 0xFE,
            protocolType: RTMPConstants.requestProtocolType,
            payload: Data([RTMPConstants.requestFunction])
        )
        let deadline = ContinuousClock.now + .milliseconds(250)
        while station.activeRouter == nil, station.address != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }
    }
}
