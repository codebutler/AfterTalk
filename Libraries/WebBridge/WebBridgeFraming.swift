// WebBridgeFraming.swift
// WebBridge
//
// Wire-level Layer-2 Ethernet (IEEE 802.3 + LLC/SNAP EtherTalk Phase 2),
// LocalTalk over UDP (LToUDP, 239.192.76.84:1954), and RFC 1504 AURP
// frame codecs and bidirectional translators for the AfterTalk WebSocket bridge.
//
// Specifications cited:
// - RFC 6455 (The WebSocket Protocol), Section 5.2 (Base Framing Protocol,
//   opcode 0x2 Binary Frame) & Section 5.5 (Control Frames)
// - Inside AppleTalk, Second Edition (1990):
//   - Chapter 1: LocalTalk Link Access Protocol (LLAP), Figures 1-4 & 1-5 (pp. 1-5–1-7)
//   - Chapter 2: AppleTalk Address Resolution Protocol (AARP), Section 2.1–2.4 (pp. 2-3–2-14)
//   - Chapter 3: EtherTalk and TokenTalk Link Access Protocols (ELAP, IEEE 802.3 + SNAP)
//   - Chapter 4: Datagram Delivery Protocol (DDP), Figures 4-4 & 4-5 (pp. 4-13–4-16)
// - LToUDP / TashTalk LocalTalk-over-UDP encapsulation (239.192.76.84:1954;
//   multicast group octets 76.84 = ASCII "LT"; 4-byte BE Sender ID + 3-byte LLAP header)
// - RFC 1504: AppleTalk Update-Based Routing Protocol (AURP, UDP port 387)

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AppleTalkCore

// MARK: - WebSocket Frame Constants & Layer-2 Classification

/// Wire constants and bounds for Ethernet frames transported inside RFC 6455
/// binary WebSocket messages (opcode `0x02`, RFC 6455 Section 5.2).
///
/// Each WebSocket binary message carries exactly one raw IEEE 802.3 + LLC/SNAP
/// Ethernet frame without the 4-byte FCS, matching the exact ABI of
/// `AfterTalkEmbed.wasm` (`host_send_frame` / `at_receive_frame`).
public enum WebBridgeFrameConstants {
    /// Minimum Ethernet header length: 6-byte dst MAC + 6-byte src MAC + 2-byte length/type
    /// (IEEE 802.3 Clause 3.1.1).
    public static let minEthernetHeaderSize = 14

    /// Maximum accepted frame size on the WebSocket relay (IEEE 802.3 1518 bytes +
    /// 4-byte 802.1Q VLAN tag + safety headroom). Oversized frames are dropped to
    /// prevent unbounded memory allocation on the virtual hub.
    public static let maxEthernetFrameSize = 2048

    /// Locally administered unicast OUI prefix (`02:4C:54`, where `4C:54` is ASCII `"LT"`)
    /// used to synthesize deterministic Ethernet MAC addresses for remote LToUDP
    /// LocalTalk stations when bridging to EtherTalk Phase 2 browser stations.
    ///
    /// Bit 1 of octet 0 (`0x02`) marks a Locally Administered Address (IEEE 802 Clause 8.2)
    /// and bit 0 (`0x00`) marks Unicast, preventing collisions with physical NIC OUIs
    /// and with AppleTalk multicast (`09:00:07:FF:FF:FF`).
    public static let ltoUDPProxyMACPrefix: (UInt8, UInt8, UInt8) = (0x02, 0x4C, 0x54)

    /// Locally administered unicast OUI prefix (`02:41:55`, where `41:55` is ASCII `"AU"`)
    /// used to synthesize deterministic Ethernet MAC addresses for remote RFC 1504 AURP
    /// peers when bridging exterior AppleTalk networks to EtherTalk Phase 2 stations.
    public static let aurpProxyMACPrefix: (UInt8, UInt8, UInt8) = (0x02, 0x41, 0x55)

    /// Canonical LToUDP multicast IPv4 group (`239.192.76.84`, where `76.84` = ASCII `"LT"`).
    public static let defaultLToUDPGroup = LToUDPConstants.defaultMulticastGroup

    /// Canonical LToUDP UDP port (`1954`).
    public static let defaultLToUDPPort = LToUDPConstants.defaultPort
}

/// Decoded Layer-2 metadata extracted from an IEEE 802.3 / EtherTalk Phase 2 frame
/// per *Inside AppleTalk, Second Edition*, Chapter 3 (ELAP) and IEEE 802.3 Clause 3.1.1.
public struct ParsedEthernetHeader: Equatable, Sendable {
    /// Payload protocol kind decoded from the LLC/SNAP header (or Ethernet II EtherType).
    public enum PayloadKind: Equatable, Sendable {
        /// AppleTalk DDP datagram (SNAP OUI `08:00:07`, PID `0x809B`; Ch. 3 p. 3-5).
        case appleTalkDDP(Data)
        /// AARP packet (SNAP OUI `00:00:00`, PID `0x80F3`; Ch. 2 p. 2-6).
        case aarp(Data)
        /// Any other valid Ethernet frame (e.g. non-AppleTalk frame forwarded on the L2 hub).
        case other
    }

    /// 6-byte destination MAC address (bytes 0..5).
    public let destination: MacAddress
    /// 6-byte source MAC address (bytes 6..11).
    public let source: MacAddress
    /// Decoded AppleTalk / AARP payload classification.
    public let kind: PayloadKind

    /// `true` if the destination MAC is multicast or broadcast (IEEE 802.3 I/G bit, octet 0 bit 0).
    public var isMulticastDestination: Bool {
        guard let first = destination.bytes.first else { return false }
        return (first & 0x01) != 0
    }

    /// `true` if the source MAC is a valid unicast address (I/G bit clear and non-zero).
    public var isValidUnicastSource: Bool {
        guard source.bytes.count == 6, let first = source.bytes.first else { return false }
        return (first & 0x01) == 0 && source.bytes.contains(where: { $0 != 0 })
    }

    /// Parse a raw Ethernet frame without copying beyond slice bounds.
    ///
    /// Returns `nil` when the frame is shorter than `14` bytes or exceeds
    /// `WebBridgeFrameConstants.maxEthernetFrameSize`.
    public static func parse(_ frame: Data) -> ParsedEthernetHeader? {
        guard frame.count >= WebBridgeFrameConstants.minEthernetHeaderSize,
              frame.count <= WebBridgeFrameConstants.maxEthernetFrameSize else {
            return nil
        }

        // IEEE 802.3 Clause 3.1.1: bytes 0..5 = destination MAC, bytes 6..11 = source MAC.
        let base = frame.startIndex
        let dst = MacAddress(bytes: Array(frame[base..<(base + 6)]))
        let src = MacAddress(bytes: Array(frame[(base + 6)..<(base + 12)]))

        // Delegate SNAP/LLC and Ethernet II classification to AppleTalkCore's spec-compliant EtherTalkFramer.
        let kind: PayloadKind
        if let parsed = EtherTalkFramer.parse(frame) {
            kind = parsed.isAppleTalk ? .appleTalkDDP(parsed.payload) : .aarp(parsed.payload)
        } else {
            kind = .other
        }

        return ParsedEthernetHeader(destination: dst, source: src, kind: kind)
    }
}

// MARK: - LToUDP ↔ EtherTalk Phase 2 Frame Translator

/// Result of translating an outbound EtherTalk frame from a browser station toward
/// a LocalTalk-over-UDP (`239.192.76.84:1954`) network.
public struct OutboundLToUDPTranslation: Equatable, Sendable {
    /// Zero or one encoded LToUDP datagrams to transmit onto the UDP multicast bus.
    public let ltoUDPDatagrams: [Data]
    /// Zero or one synthesized EtherTalk AARP Response frames to deliver back to the
    /// requesting browser station (so `AfterTalkEmbed.wasm`'s AARP session-binding
    /// verification succeeds for remote LocalTalk peers that do not speak AARP).
    public let localEthernetReplies: [Data]

    public init(ltoUDPDatagrams: [Data] = [], localEthernetReplies: [Data] = []) {
        self.ltoUDPDatagrams = ltoUDPDatagrams
        self.localEthernetReplies = localEthernetReplies
    }
}

/// Result of translating an inbound LToUDP datagram from `239.192.76.84:1954`
/// toward EtherTalk Phase 2 stations on the WebSocket virtual hub.
public struct InboundLToUDPTranslation: Equatable, Sendable {
    /// Synthesized IEEE 802.3 + LLC/SNAP EtherTalk frame to inject into the hub (if any).
    public let ethernetFrame: Data?
    /// Optional `lapACK` (0x82) defense datagram to send back to LToUDP when a remote
    /// LocalTalk station probes (`lapENQ`, 0x81) a node ID already owned by a browser station.
    public let ltoUDPReply: Data?

    public init(ethernetFrame: Data? = nil, ltoUDPReply: Data? = nil) {
        self.ethernetFrame = ethernetFrame
        self.ltoUDPReply = ltoUDPReply
    }
}

/// Stateful, pure-Swift translator between **EtherTalk Phase 2** (IEEE 802.3 + SNAP,
/// *Inside AppleTalk* Ch. 2–4) and **LocalTalk over UDP** (`239.192.76.84:1954`,
/// *Inside AppleTalk* Ch. 1 LLAP + 4-byte big-endian Sender ID).
///
/// ### Why Translation Is Needed
/// - `AfterTalkEmbed.wasm` speaks EtherTalk Phase 2: 6-byte Ethernet MACs, AARP
///   (`0x80F3`) for node acquisition and strict 300 ms session-binding verification,
///   and 13-byte Long DDP headers (`0x809B`).
/// - LocalTalk over UDP peers (Mini vMac, Snow, Basilisk II, TashRouter, `aft afp serve --ltoudp`)
///   speak LLAP frames prefixed by a 4-byte big-endian `senderID`:
///   `[senderID:4][dstNode:1][srcNode:1][lapType:1][ddpPayload:0..600]`.
///   LocalTalk has neither MAC addresses nor AARP; it uses `lapENQ` (`0x81`) / `lapACK` (`0x82`)
///   for dynamic node acquisition and either Short DDP (`lapType = 0x01`, 5-byte header) or
///   Long DDP (`lapType = 0x02`, 13-byte header).
///
/// ### Proxy MAC & AARP Emulation
/// Every remote LToUDP peer `(network, node)` is assigned a deterministic locally-administered
/// unicast MAC `[0x02, 0x4C, 0x54, netHi, netLo, node]`. When an EtherTalk station sends an
/// AARP Request (`function = 1`) or Probe (`function = 3`) for a known LToUDP peer, this
/// translator synthesizes an RFC-compliant AARP Response (`function = 2`) from that peer's
/// proxy MAC, allowing full AFP/ASP sessions without modifying Classic Mac or emulator code.
public actor LToUDPEtherTalkTranslator {
    /// 32-bit big-endian LToUDP Sender ID stamped on every datagram this bridge transmits,
    /// used to suppress multicast self-echoes.
    public let senderID: UInt32

    /// Whether unrouted same-network packets (`srcNet == 0 && dstNet == 0`) are encapsulated
    /// as Short DDP (`lapType = 0x01`, 5-byte header) instead of Long DDP (`lapType = 0x02`).
    public let preferShortDDP: Bool

    /// Observed remote LToUDP nodes keyed by `(network, node)` → synthesized proxy MAC.
    private var ltoUDPPeers: [NodeKey: MacAddress] = [:]

    /// Most recently observed network number for each 8-bit LToUDP node ID (handles
    /// network-0 matching when a browser station queries `(0, node)` or `(net, node)`).
    private var ltoUDPNodeNetworks: [UInt8: UInt16] = [:]

    /// Observed EtherTalk (WebSocket) stations keyed by `(network, node)` → real Ethernet MAC.
    private var etherTalkStations: [NodeKey: MacAddress] = [:]

    /// Observed EtherTalk station node IDs (for defending browser nodes against remote `lapENQ`).
    private var etherTalkNodesByID: [UInt8: MacAddress] = [:]

    /// Default AppleTalk network number observed from Long DDP traffic on LToUDP (0 if unrouted).
    private var localNetwork: UInt16 = 0

    /// Compact hashable key identifying a `(network, node)` AppleTalk station.
    private struct NodeKey: Hashable, Sendable {
        let network: UInt16
        let node: UInt8
    }

    /// Create a new bidirectional LToUDP ↔ EtherTalk translator.
    ///
    /// - Parameters:
    ///   - senderID: Non-zero 32-bit Sender ID for LToUDP self-echo suppression (random if nil).
    ///   - preferShortDDP: Emit LLAP type `0x01` (Short DDP) when both source and destination
    ///     networks are `0` (default `false` so extended network numbers are always preserved;
    ///     set `true` for strict unrouted LocalTalk compatibility).
    public init(senderID: UInt32? = nil, preferShortDDP: Bool = false) {
        self.senderID = senderID ?? {
            var id: UInt32 = 0
            while id == 0 { id = UInt32.random(in: 1...UInt32.max) }
            return id
        }()
        self.preferShortDDP = preferShortDDP
    }

    /// Deterministically derive the locally-administered proxy MAC address for a remote
    /// LToUDP station `(network, node)`.
    ///
    /// Layout: `[0x02, 0x4C ('L'), 0x54 ('T'), netHi, netLo, node]`.
    public static func proxyMAC(network: UInt16, node: UInt8) -> MacAddress {
        let p = WebBridgeFrameConstants.ltoUDPProxyMACPrefix
        return MacAddress(bytes: [
            p.0, p.1, p.2,
            UInt8((network >> 8) & 0xFF),
            UInt8(network & 0xFF),
            node,
        ])
    }

    /// Translate one outbound IEEE 802.3 + SNAP EtherTalk frame (from a WebSocket browser station)
    /// into LToUDP multicast datagram(s) and/or local AARP proxy response(s).
    ///
    /// - Parameter frame: Raw Ethernet frame received over WebSocket binary message.
    /// - Returns: Encapsulated LToUDP datagrams to transmit and any synthesized AARP replies.
    public func translateFromEtherTalk(_ frame: Data) -> OutboundLToUDPTranslation {
        guard let header = ParsedEthernetHeader.parse(frame) else {
            return OutboundLToUDPTranslation()
        }

        // Ignore frames originating from our own synthesized LToUDP proxy MACs to prevent loops.
        if isLToUDPProxyMAC(header.source) {
            return OutboundLToUDPTranslation()
        }

        switch header.kind {
        case .aarp(let aarpPayload):
            return handleOutboundAARP(aarpPayload, sourceMAC: header.source)

        case .appleTalkDDP(let ddpPayload):
            return handleOutboundDDP(ddpPayload, sourceMAC: header.source)

        case .other:
            return OutboundLToUDPTranslation()
        }
    }

    /// Translate one inbound LToUDP UDP datagram (from `239.192.76.84:1954`) into an
    /// IEEE 802.3 + LLC/SNAP EtherTalk Phase 2 frame (or `lapACK` collision defense).
    ///
    /// - Parameter datagram: Raw UDP payload received on the LToUDP multicast socket.
    /// - Returns: Translated Ethernet frame for the virtual hub and/or `lapACK` reply.
    public func translateFromLToUDP(_ datagram: Data) -> InboundLToUDPTranslation {
        // LToUDP wire format: [4B BE senderID][1B dstNode][1B srcNode][1B lapType][payload]
        guard let packet = LToUDPPacket.decode(datagram) else {
            return InboundLToUDPTranslation()
        }

        // Suppress self-echoes looped back by IP_MULTICAST_LOOP.
        if packet.senderID == senderID {
            return InboundLToUDPTranslation()
        }

        switch packet.lapType {
        case LToUDPConstants.lapENQ:
            // Inside AppleTalk Ch. 1 (p. 1-9): lapENQ probes a tentative node ID (dst == src).
            // Defend any node ID currently held by a bridged WebSocket EtherTalk station.
            if etherTalkNodesByID[packet.destinationNode] != nil {
                let ack = LToUDPPacket(
                    senderID: senderID,
                    destinationNode: packet.destinationNode,
                    sourceNode: packet.destinationNode,
                    lapType: LToUDPConstants.lapACK
                ).encode()
                return InboundLToUDPTranslation(ethernetFrame: nil, ltoUDPReply: ack)
            }
            return InboundLToUDPTranslation()

        case LToUDPConstants.lapACK, LToUDPConstants.lapRTS, LToUDPConstants.lapCTS:
            // Control frames have no EtherTalk counterpart; record active node presence on ACK.
            if packet.lapType == LToUDPConstants.lapACK, (1...254).contains(packet.sourceNode) {
                recordLToUDPPeer(network: localNetwork, node: packet.sourceNode)
            }
            return InboundLToUDPTranslation()

        case LToUDPConstants.lapDDPShort:
            // Inside AppleTalk Ch. 4 Fig. 4-4 (p. 4-13): 5-byte Short DDP header carries
            // only sockets and protocol type; node IDs come from the enclosing LLAP header.
            guard let shortDDP = DDPHelper.parse(packet.payload, lapType: LToUDPConstants.lapDDPShort) else {
                return InboundLToUDPTranslation()
            }
            let srcAddr = AppleTalkAddress(
                network: localNetwork,
                node: packet.sourceNode,
                socket: shortDDP.source.socket
            )
            let dstAddr = AppleTalkAddress(
                network: packet.destinationNode == 0xFF ? 0 : localNetwork,
                node: packet.destinationNode,
                socket: shortDDP.destination.socket
            )
            let longDDPBytes = DDPHelper.buildLongHeader(
                destination: dstAddr,
                source: srcAddr,
                protocolType: shortDDP.protocolType,
                payload: shortDDP.payload
            )
            return wrapInboundLongDDP(longDDPBytes, source: srcAddr, destination: dstAddr)

        case LToUDPConstants.lapDDPLong:
            // Inside AppleTalk Ch. 4 Fig. 4-5 (p. 4-15): 13-byte Extended (Long) DDP header.
            guard let longDDP = DDPHelper.parse(packet.payload, lapType: LToUDPConstants.lapDDPLong) else {
                return InboundLToUDPTranslation()
            }
            if longDDP.source.network != 0 && localNetwork == 0 {
                localNetwork = longDDP.source.network
            }
            // Re-emit exact Long DDP bytes trimmed to declared DDP length.
            let longDDPBytes = DDPHelper.buildLongHeader(
                destination: longDDP.destination,
                source: longDDP.source,
                protocolType: longDDP.protocolType,
                payload: longDDP.payload,
                hopCount: longDDP.hopCount,
                checksum: longDDP.checksum
            )
            return wrapInboundLongDDP(longDDPBytes, source: longDDP.source, destination: longDDP.destination)

        default:
            return InboundLToUDPTranslation()
        }
    }

    // MARK: - Private Helpers

    /// Record a remote LToUDP peer and return its deterministic proxy MAC.
    @discardableResult
    private func recordLToUDPPeer(network: UInt16, node: UInt8) -> MacAddress {
        let key = NodeKey(network: network, node: node)
        if let existing = ltoUDPPeers[key] {
            return existing
        }
        let mac = Self.proxyMAC(network: network, node: node)
        ltoUDPPeers[key] = mac
        ltoUDPNodeNetworks[node] = network
        return mac
    }

    /// Look up the proxy MAC for a remote LToUDP peer, allowing network-0 wildcard matching
    /// per *Inside AppleTalk* Ch. 4 ("network 0 means this cable").
    private func lookupLToUDPPeer(network: UInt16, node: UInt8) -> MacAddress? {
        if let exact = ltoUDPPeers[NodeKey(network: network, node: node)] {
            return exact
        }
        if let learnedNet = ltoUDPNodeNetworks[node] {
            if network == 0 || learnedNet == 0 {
                return ltoUDPPeers[NodeKey(network: learnedNet, node: node)]
            }
        }
        return nil
    }

    /// Learn an EtherTalk station's `(network, node) → MAC` binding.
    private func recordEtherTalkStation(network: UInt16, node: UInt8, mac: MacAddress) {
        guard (1...254).contains(node), !isLToUDPProxyMAC(mac) else { return }
        etherTalkStations[NodeKey(network: network, node: node)] = mac
        etherTalkNodesByID[node] = mac
    }

    /// Resolve the destination Ethernet MAC for an inbound LToUDP datagram.
    private func destinationMAC(for address: AppleTalkAddress) -> MacAddress {
        if address.node == 0xFF {
            return EtherTalkConstants.broadcastMac
        }
        if let exact = etherTalkStations[NodeKey(network: address.network, node: address.node)] {
            return exact
        }
        if let byNode = etherTalkNodesByID[address.node] {
            return byNode
        }
        // Unknown unicast destination: deliver to AppleTalk multicast so the target station receives it.
        return EtherTalkConstants.broadcastMac
    }

    private func wrapInboundLongDDP(
        _ longDDPBytes: Data,
        source: AppleTalkAddress,
        destination: AppleTalkAddress
    ) -> InboundLToUDPTranslation {
        let srcMAC = recordLToUDPPeer(network: source.network, node: source.node)
        let dstMAC = destinationMAC(for: destination)
        let ethFrame = EtherTalkFramer.buildAppleTalkFrame(
            destination: dstMAC,
            source: srcMAC,
            payload: longDDPBytes
        )
        return InboundLToUDPTranslation(ethernetFrame: ethFrame, ltoUDPReply: nil)
    }

    /// Handle outbound AARP Request (1), Response (2), or Probe (3) per
    /// *Inside AppleTalk, Second Edition*, Chapter 2, Figure 2-2 (pp. 2-6–2-11).
    private func handleOutboundAARP(_ aarpPayload: Data, sourceMAC: MacAddress) -> OutboundLToUDPTranslation {
        guard let aarp = AARPHelper.parse(aarpPayload) else {
            return OutboundLToUDPTranslation()
        }

        // AppleTalk protocol address layout in AARP (Ch. 2 Fig. 2-2): [0x00, netHi, netLo, node].
        let srcNet = (UInt16(aarp.sourceProto[1]) << 8) | UInt16(aarp.sourceProto[2])
        let srcNode = aarp.sourceProto[3]
        let dstNet = (UInt16(aarp.targetProto[1]) << 8) | UInt16(aarp.targetProto[2])
        let dstNode = aarp.targetProto[3]

        if aarp.function == 1 || aarp.function == 2 {
            // Only Request/Response confirm an active binding (a Probe is tentative, Ch. 2 p. 2-10).
            recordEtherTalkStation(network: srcNet, node: srcNode, mac: sourceMAC)
        }

        // If an EtherTalk station is resolving (function 1) or probing (function 3) an address
        // owned by a remote LToUDP peer, synthesize an AARP Response from the peer's proxy MAC.
        if (aarp.function == 1 || aarp.function == 3),
           let peerMAC = lookupLToUDPPeer(network: dstNet, node: dstNode) {
            let replyPayload = AARPHelper.buildResponse(
                sourceMac: peerMAC,
                sourceProto: aarp.targetProto,
                targetMac: aarp.sourceMac,
                targetProto: aarp.sourceProto
            )
            let replyFrame = EtherTalkFramer.buildAARPFrame(
                destination: aarp.sourceMac,
                source: peerMAC,
                payload: replyPayload
            )
            return OutboundLToUDPTranslation(ltoUDPDatagrams: [], localEthernetReplies: [replyFrame])
        }

        return OutboundLToUDPTranslation()
    }

    /// Handle outbound EtherTalk Long DDP packet by encapsulating it as an LToUDP datagram.
    private func handleOutboundDDP(_ ddpPayload: Data, sourceMAC: MacAddress) -> OutboundLToUDPTranslation {
        // EtherTalk Phase 2 always carries Long DDP (Inside AppleTalk Ch. 3 p. 3-5, Ch. 4 p. 4-15).
        guard let ddp = DDPHelper.parse(ddpPayload, lapType: LToUDPConstants.lapDDPLong) else {
            return OutboundLToUDPTranslation()
        }

        recordEtherTalkStation(network: ddp.source.network, node: ddp.source.node, mac: sourceMAC)

        // Choose Short DDP (0x01) only when explicitly preferred and both networks are 0.
        let useShort = preferShortDDP && ddp.source.network == 0 && ddp.destination.network == 0
        let lapType: UInt8
        let wireDDP: Data
        if useShort {
            lapType = LToUDPConstants.lapDDPShort
            wireDDP = DDPHelper.buildShortHeader(
                destination: ddp.destination,
                source: ddp.source,
                protocolType: ddp.protocolType,
                payload: ddp.payload
            )
        } else {
            lapType = LToUDPConstants.lapDDPLong
            wireDDP = DDPHelper.buildLongHeader(
                destination: ddp.destination,
                source: ddp.source,
                protocolType: ddp.protocolType,
                payload: ddp.payload,
                hopCount: ddp.hopCount,
                checksum: ddp.checksum
            )
        }

        // Guard against oversized payloads exceeding LLAP's 600-byte maximum (Ch. 1 App. B).
        guard wireDDP.count <= LToUDPConstants.maxLLAPPayload else {
            return OutboundLToUDPTranslation()
        }

        let packet = LToUDPPacket(
            senderID: senderID,
            destinationNode: ddp.destination.node,
            sourceNode: ddp.source.node,
            lapType: lapType,
            payload: wireDDP
        )
        return OutboundLToUDPTranslation(ltoUDPDatagrams: [packet.encode()], localEthernetReplies: [])
    }

    private func isLToUDPProxyMAC(_ mac: MacAddress) -> Bool {
        let p = WebBridgeFrameConstants.ltoUDPProxyMACPrefix
        return mac.bytes.count == 6
            && mac.bytes[0] == p.0
            && mac.bytes[1] == p.1
            && mac.bytes[2] == p.2
    }
}

// MARK: - AURP (RFC 1504) ↔ EtherTalk Phase 2 Translator

/// Stateful, pure-Swift translator between **EtherTalk Phase 2** Ethernet frames
/// (from WebSocket stations) and **RFC 1504 AURP** encapsulated Long DDP datagrams.
///
/// Mirrors `LToUDPEtherTalkTranslator`'s synthetic proxy MAC (`02:41:55:netHi:netLo:node`)
/// and AARP proxy mechanism so `AfterTalkEmbed.wasm` stations in a web browser can
/// discover and connect to AFP servers behind Apple Internet Router 3.0, `jrouter`,
/// or GlobalTalk peers over UDP port 387.
public actor AURPEtherTalkTranslator {
    private struct NodeKey: Hashable, Sendable {
        let network: UInt16
        let node: UInt8
    }

    /// Known remote AURP nodes keyed by `(network, node)` → synthesized proxy MAC.
    private var aurpPeers: [NodeKey: MacAddress] = [:]
    /// Observed EtherTalk WebSocket stations keyed by `(network, node)` → real MAC.
    private var etherTalkStations: [NodeKey: MacAddress] = [:]
    /// Fallback lookup by node ID for network-0 datagrams.
    private var etherTalkNodesByID: [UInt8: MacAddress] = [:]

    /// Create an AURP ↔ EtherTalk translator.
    public init() {}

    /// Deterministically derive the locally-administered proxy MAC address for a remote
    /// AURP peer `(network, node)`: `[0x02, 0x41 ('A'), 0x55 ('U'), netHi, netLo, node]`.
    public static func proxyMAC(network: UInt16, node: UInt8) -> MacAddress {
        let p = WebBridgeFrameConstants.aurpProxyMACPrefix
        return MacAddress(bytes: [
            p.0, p.1, p.2,
            UInt8((network >> 8) & 0xFF),
            UInt8(network & 0xFF),
            node,
        ])
    }

    /// Translate an inbound `AppleTalkDatagram` received from `AURPTunnelService`
    /// into an IEEE 802.3 + LLC/SNAP EtherTalk Phase 2 frame for the virtual hub.
    public func translateFromAURP(_ datagram: AppleTalkDatagram) -> Data {
        let srcAddr = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )
        let dstAddr = AppleTalkAddress(
            network: datagram.destinationNet,
            node: datagram.destinationNode,
            socket: datagram.destinationSocket
        )
        let srcMAC = recordAURPPeer(network: srcAddr.network, node: srcAddr.node)
        let dstMAC: MacAddress
        if dstAddr.node == 0xFF {
            dstMAC = EtherTalkConstants.broadcastMac
        } else if let exact = etherTalkStations[NodeKey(network: dstAddr.network, node: dstAddr.node)] {
            dstMAC = exact
        } else if let byNode = etherTalkNodesByID[dstAddr.node] {
            dstMAC = byNode
        } else {
            dstMAC = EtherTalkConstants.broadcastMac
        }

        let longDDP = DDPHelper.buildLongHeader(
            destination: dstAddr,
            source: srcAddr,
            protocolType: datagram.protocolType,
            payload: datagram.payload
        )
        return EtherTalkFramer.buildAppleTalkFrame(destination: dstMAC, source: srcMAC, payload: longDDP)
    }

    /// Translate an outbound EtherTalk frame from a WebSocket station into either a
    /// `DDPDatagram` to forward into `AURPTunnelService` or a synthesized AARP Response.
    public func translateFromEtherTalk(_ frame: Data) -> (ddpToSend: DDPDatagram?, localEthernetReply: Data?) {
        guard let header = ParsedEthernetHeader.parse(frame), !isAURPProxyMAC(header.source) else {
            return (nil, nil)
        }

        switch header.kind {
        case .aarp(let aarpPayload):
            guard let aarp = AARPHelper.parse(aarpPayload) else { return (nil, nil) }
            let srcNet = (UInt16(aarp.sourceProto[1]) << 8) | UInt16(aarp.sourceProto[2])
            let srcNode = aarp.sourceProto[3]
            let dstNet = (UInt16(aarp.targetProto[1]) << 8) | UInt16(aarp.targetProto[2])
            let dstNode = aarp.targetProto[3]

            if aarp.function == 1 || aarp.function == 2 {
                etherTalkStations[NodeKey(network: srcNet, node: srcNode)] = header.source
                etherTalkNodesByID[srcNode] = header.source
            }
            if (aarp.function == 1 || aarp.function == 3),
               let peerMAC = aurpPeers[NodeKey(network: dstNet, node: dstNode)] {
                let replyPayload = AARPHelper.buildResponse(
                    sourceMac: peerMAC,
                    sourceProto: aarp.targetProto,
                    targetMac: aarp.sourceMac,
                    targetProto: aarp.sourceProto
                )
                let replyFrame = EtherTalkFramer.buildAARPFrame(
                    destination: aarp.sourceMac,
                    source: peerMAC,
                    payload: replyPayload
                )
                return (nil, replyFrame)
            }
            return (nil, nil)

        case .appleTalkDDP(let ddpPayload):
            guard let ddp = DDPHelper.parse(ddpPayload, lapType: LToUDPConstants.lapDDPLong) else {
                return (nil, nil)
            }
            etherTalkStations[NodeKey(network: ddp.source.network, node: ddp.source.node)] = header.source
            etherTalkNodesByID[ddp.source.node] = header.source
            return (ddp, nil)

        case .other:
            return (nil, nil)
        }
    }

    @discardableResult
    private func recordAURPPeer(network: UInt16, node: UInt8) -> MacAddress {
        let key = NodeKey(network: network, node: node)
        if let existing = aurpPeers[key] { return existing }
        let mac = Self.proxyMAC(network: network, node: node)
        aurpPeers[key] = mac
        return mac
    }

    private func isAURPProxyMAC(_ mac: MacAddress) -> Bool {
        let p = WebBridgeFrameConstants.aurpProxyMACPrefix
        return mac.bytes.count == 6
            && mac.bytes[0] == p.0
            && mac.bytes[1] == p.1
            && mac.bytes[2] == p.2
    }
}
