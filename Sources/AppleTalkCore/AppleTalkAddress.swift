// AppleTalkAddress.swift
// AppleTalkCore
//
// AppleTalk internet socket address (network.node.socket) value type
// per Inside AppleTalk, Second Edition (1990), Chapter 4 (pp. 4-5 to 4-7) and
// Appendix C (pp. C-6 to C-8, Figure C-4 "DDP socket numbers").

/// An AppleTalk internet socket address consisting of a 16-bit network number,
/// 8-bit node ID, and 8-bit DDP socket number (*Inside AppleTalk, 2nd Ed.*, Ch. 4 pp. 4-5–4-7).
///
/// Field ranges per *Inside AppleTalk, Second Edition* (Ch. 4 pp. 4-5–4-7; App. C pp. C-6–C-8):
/// - `network` (`UInt16`): `0` = local/unknown network, `1...65279` (`0x0001...0xFEFF`) = routed
///   network numbers, `65280...65534` (`0xFF00...0xFFFE`) = Phase 2 startup range (Ch. 2/3),
///   `65535` (`0xFFFF`) = reserved.
/// - `node` (`UInt8`): `0` = unknown node, `1...253` = valid extended-network node IDs
///   (nonextended LocalTalk permits `1...254`), `255` (`0xFF`) = broadcast (Ch. 4 pp. 4-6–4-7).
/// - `socket` (`UInt8`): `0` & `255` = reserved/invalid; `1...127` = Statically Assigned Sockets
///   (SAS: `1`=RTMP, `2`=NIS, `4`=AEP Echoer, `6`=ZIS; App. C Fig. C-4 p. C-8); `128...254` =
///   Dynamically Assigned Sockets (DAS).
public struct AppleTalkAddress: Hashable, Sendable {
    /// 16-bit AppleTalk network number (big-endian on the wire; `0` = this cable).
    public let network: UInt16
    /// 8-bit AppleTalk node ID (`1...254`, or `0xFF` for cable broadcast).
    public let node: UInt8
    /// 8-bit DDP socket number (SAS `1...127` or DAS `128...254`).
    public let socket: UInt8

    /// Create an AppleTalk internet socket address from its network, node, and socket components.
    public init(network: UInt16, node: UInt8, socket: UInt8) {
        self.network = network
        self.node = node
        self.socket = socket
    }
}
