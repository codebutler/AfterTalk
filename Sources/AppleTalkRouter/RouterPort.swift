// RouterPort.swift
// AppleTalkRouter
//
// Router port abstraction. Each port has a file of its own: EtherTalk, UDP Ethernet, LToUDP,
// AURP and TashTalk. Every port supports both live OS transports and deterministic in-memory
// test injection (`QueuedFrameDevice`, `LToUDPPacketBus`, `AURPLoopbackWireLink`).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging
public import AppleTalkCore

/// Logger shared by the router ports.
let portLogger = Logger(label: "com.codebutler.aftertalk.router.port")

/// A DDP datagram received on a router port with link-layer metadata.
public struct IncomingRouterPacket: Sendable {
    public let portID: String
    public let datagram: DDPDatagram
    /// 6-byte Ethernet source MAC (EtherTalk) or 1-byte LLAP source node (LToUDP), if applicable.
    public let sourceLinkAddress: [UInt8]?
    public let wasBroadcastOrMulticast: Bool
    /// `true` when received via EtherTalk Phase 1 Ethernet II framing (`EtherType 0x809B` +
    /// 3-byte LLAP header) on an Ethernet transition port, so RTMP/ZIP/AEP replies preserve
    /// Phase 1 framing and non-extended semantics.
    public let isPhase1Frame: Bool

    public init(
        portID: String,
        datagram: DDPDatagram,
        sourceLinkAddress: [UInt8]? = nil,
        wasBroadcastOrMulticast: Bool = false,
        isPhase1Frame: Bool = false
    ) {
        self.portID = portID
        self.datagram = datagram
        self.sourceLinkAddress = sourceLinkAddress
        self.wasBroadcastOrMulticast = wasBroadcastOrMulticast
        self.isPhase1Frame = isPhase1Frame
    }
}

/// Queue bounds shared by the router ports and the forwarder.
enum RouterPortLimits {
    /// Packets held between a port's receiver and the router. A flood beyond it is dropped, as an
    /// Ethernet interface drops frames when its receive ring is full.
    static let receiveQueue = 1024
}

/// Link-layer delivery target for transmitting a DDP datagram out a `RouterPort`.
public enum RouterPortDeliveryTarget: Sendable {
    /// Unicast to the specified AppleTalk next-hop address (AARP / LLAP node / AURP tunnel).
    case unicast(AppleTalkAddress)
    /// Cable-wide AppleTalk broadcast (`09:00:07:FF:FF:FF` on EtherTalk Phase 2, `0xFF` on LToUDP/TashTalk).
    case broadcast
    /// Phase 1 Ethernet II cable-wide broadcast (`FF:FF:FF:FF:FF:FF`, EtherType `0x809B`, LLAP dst `0xFF`).
    case phase1Broadcast
    /// Phase 2 zone multicast (`09:00:07:00:00:xx` on EtherTalk, `0xFF` fallback on LToUDP/TashTalk).
    case zoneMulticast(String)
    /// Direct hardware link address reply (e.g. replying to a startup-range `GetNetInfo`).
    case directLink([UInt8])
    /// Direct Phase 1 Ethernet II hardware link reply (`EtherType 0x809B` + 3-byte LLAP header).
    case phase1DirectLink(mac: [UInt8], node: UInt8)
}

/// Events surfaced by an exterior-router AURP port to `AppleTalkRouter`.
public enum ExteriorPortRoutingEvent: Sendable {
    case routesSynced(portID: String, routes: [AURPRouteTuple], zonesByNetwork: [UInt16: [String]])
    case routeEvents(portID: String, events: [AURPEventTuple], zonesByNetwork: [UInt16: [String]])
    case peerDisconnected(portID: String)
    /// Why the port can't reach its peer, or `nil` once it can. The port keeps trying by itself.
    case problemChanged(portID: String, problem: String?)
}

/// Abstract AppleTalk router port (EtherTalk, LToUDP, TashTalk, AURP, P2P, or ARAP).
public protocol RouterPort: Sendable {
    var id: String { get }
    var config: RouterPortConfig { get }
    var isExtended: Bool { get }
    var supportsMulticast: Bool { get }
    /// `true` when an extended Ethernet port also accepts and transmits EtherTalk Phase 1
    /// Ethernet II (`0x809B` DDP / `0x80F3` AARP) transition frames alongside Phase 2 SNAP.
    var phase1TransitionEnabled: Bool { get }

    func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress

    func updateAddress(network: UInt16, node: UInt8) async throws
    func currentAddress() async -> AppleTalkAddress
    func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws
    /// Sends a datagram to a station of the cable it came from, unless the station got it already.
    /// - Returns: false if it did.
    func repeatDDP(_ datagram: DDPDatagram, to station: AppleTalkAddress) async throws -> Bool
    func pushExteriorUpdate(_ events: [AURPEventTuple]) async
    /// Returns when the networks behind a port that leads elsewhere are known, or its peer took too long to answer.
    func waitForFirstRoutes() async
    func close() async
}

public extension RouterPort {
    var phase1TransitionEnabled: Bool { false }
    func repeatDDP(_ datagram: DDPDatagram, to station: AppleTalkAddress) async throws -> Bool {
        try await sendDDP(datagram, target: .unicast(station))
        return true
    }
    func pushExteriorUpdate(_ events: [AURPEventTuple]) async {}
    func waitForFirstRoutes() async {}
}
