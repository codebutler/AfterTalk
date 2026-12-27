// AEP.swift
// AppleTalkCore
//
// AppleTalk Echo Protocol (AEP) per Inside AppleTalk, Second Edition (1990):
// - Chapter 6: AppleTalk Echo Protocol (pp. 6-1 to 6-4, Figure 6-1 p. 6-3)
// - Chapter 4: Datagram Delivery Protocol (pp. 4-5 to 4-17, Figures 4-3 & 4-4)
// - Appendix C: AppleTalk Parameters (DDP pp. C-6 to C-8, Figs. C-3 & C-4; AEP p. C-9)
//
// Implements:
// - Wire constants, packet encoding/decoding, and validation (DDP type 4, SAS socket 4)
// - Always-on Echoer responder logic (Echo Request 0x01 -> Echo Reply 0x02)
// - Async AEP ping client, target parser (numeric address or NBP name), and RTT statistics
//   shared by `aft talk ping` and `AfterTalkGUI` diagnostics.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Constants

/// Constants for AEP (AppleTalk Echo Protocol).
///
/// Specification references (*Inside AppleTalk, Second Edition*, 1990):
/// - **Chapter 6** (pp. 6-2–6-4, **Figure 6-1** *AEP packet format*, p. 6-3)
/// - **Chapter 4** (p. 4-5 SAS/DAS socket ranges, p. 4-13 max 586-byte DDP data)
/// - **Appendix C** (pp. C-6–C-9, **Figure C-3** *DDP type field values* p. C-7,
///   **Figure C-4** *DDP socket numbers* p. C-8, *AEP parameters* p. C-9)
///
/// Wire layout inside DDP Data (protocol type `4`, destination socket `4`):
/// ```
/// +-------------------+-----------------------------------+
/// | Echo function (1B)| AEP data (0 to 585 bytes)         |
/// | 1 = Echo Request  | arbitrary client-chosen payload   |
/// | 2 = Echo Reply    | echoed verbatim by Echoer         |
/// +-------------------+-----------------------------------+
/// ```
public enum AEPConstants {
    /// DDP protocol type for AEP (`0x04`, Ch. 6 Fig. 6-1 p. 6-3; App. C Fig. C-3 p. C-7 & p. C-9).
    public static let protocolType: UInt8 = DDPConstants.protocolAEP

    /// Well-known Statically Assigned Socket (SAS) for the Echoer (`4`, Ch. 6 p. 6-2; App. C Fig. C-4 p. C-8 & p. C-9).
    public static let echoerSocket: UInt8 = DDPConstants.aepSocket

    /// AEP Echo function code: Echo Request (`0x01`, Ch. 6 p. 6-3, Fig. 6-1; App. C p. C-9).
    public static let echoRequest: UInt8 = 1

    /// AEP Echo function code: Echo Reply (`0x02`, Ch. 6 p. 6-3, Fig. 6-1; App. C p. C-9).
    public static let echoReply: UInt8 = 2

    /// Minimum valid AEP packet size in DDP data (1-byte Echo function + 0 bytes AEP data; Ch. 6 p. 6-3).
    public static let minimumPacketSize = 1

    /// Maximum valid AEP packet size in DDP data (`586` bytes = 1-byte function + 585-byte data; Ch. 4 p. 4-13, App. C p. C-6).
    public static let maxPacketSize = DDPConstants.maxPayloadSize

    /// Maximum AEP echo data payload size (`585` bytes, Ch. 6 Fig. 6-1 p. 6-3 & App. C p. C-9).
    public static let maxDataSize = DDPConstants.maxPayloadSize - 1

    /// Default AEP echo data payload size in bytes for ping clients (fits comfortably in any DDP frame).
    public static let defaultPingPayloadSize = 32

    /// Default Dynamically Assigned Socket (DAS `128...254`, Ch. 4 p. 4-5 & App. C Fig. C-4 p. C-8)
    /// used by ``AEPPingClient`` when the underlying IO is not already bound to a specific socket.
    public static let defaultClientSocket: UInt8 = 240
}

// MARK: - Parsed Packet

/// Parsed AEP packet (*Inside AppleTalk, 2nd Ed.*, Ch. 6, Figure 6-1, p. 6-3).
///
/// Represents the DDP data payload of a datagram carrying DDP type `4`:
/// byte `0` holds the `Echo function` (`1` = Echo Request, `2` = Echo Reply) and
/// bytes `1..<N` hold `0...585` bytes of opaque client-defined echo data.
public enum AEPPacket: Equatable, Sendable {
    /// Echo Request (function `0x01`) with 0...585 bytes of opaque AEP data.
    case request(echoData: Data)
    /// Echo Reply (function `0x02`) with 0...585 bytes of echoed AEP data.
    case reply(echoData: Data)

    /// Wire function code byte (`0x01` or `0x02`).
    public var functionCode: UInt8 {
        switch self {
        case .request: return AEPConstants.echoRequest
        case .reply: return AEPConstants.echoReply
        }
    }

    /// True if this is an Echo Request.
    public var isRequest: Bool {
        if case .request = self { return true }
        return false
    }

    /// True if this is an Echo Reply.
    public var isReply: Bool {
        if case .reply = self { return true }
        return false
    }

    /// The opaque AEP echo data bytes (excluding the 1-byte function code).
    public var echoData: Data {
        switch self {
        case .request(let data), .reply(let data):
            return data
        }
    }

    /// Encode this AEP packet into DDP payload bytes.
    public func encode() -> Data {
        switch self {
        case .request(let data):
            return AEPPacketBuilder.echoRequestPacket(echoData: data)
        case .reply(let data):
            return AEPPacketBuilder.echoReplyPacket(echoData: data)
        }
    }

    /// Decode a DDP payload into an `AEPPacket`, returning `nil` if malformed or unknown function.
    public static func decode(_ payload: Data) -> AEPPacket? {
        AEPPacketBuilder.parse(payload)
    }
}

// MARK: - Packet Builder & Parser

/// Pure functions for building, validating, and parsing AEP packets per
/// *Inside AppleTalk, Second Edition*, Ch. 6 (pp. 6-2–6-4, Fig. 6-1) and App. C (p. C-9).
public enum AEPPacketBuilder {

    // MARK: - Validation

    /// Result of validating an incoming DDP datagram against the Echoer rules in
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 6 (p. 6-3).
    public enum ValidationResult: Equatable, Sendable {
        /// Not an AEP packet (DDP protocol type != `4`, Ch. 6 p. 6-3).
        case notAEP
        /// AEP packet, but byte 0 Echo function != `1` (e.g. Echo Reply `2` or unknown code; must be ignored per Ch. 6 p. 6-3).
        case notEchoRequest
        /// Invalid packet (DDP data length == `0` per Ch. 6 p. 6-3, or > `586` bytes per Ch. 4 p. 4-13).
        case invalid
        /// Valid Echo Request (`0x01`) with its `0...585` bytes of opaque echo data (excluding byte 0).
        case echoRequest(echoData: Data)
    }

    /// Validate an incoming DDP datagram as an AEP Echo Request (*Inside AppleTalk, 2nd Ed.*, Ch. 6 p. 6-3).
    ///
    /// Enforces the three Echoer preconditions:
    /// 1. `DDP type == 4` (AEP; otherwise discard)
    /// 2. `1 <= DDP data length <= 586` (empty packets discarded per Ch. 6 p. 6-3; > 586 rejected per Ch. 4 p. 4-13)
    /// 3. Byte 0 `Echo function == 1` (`Echo Request`; any other value is ignored without replying)
    public static func validateEchoRequest(_ datagram: AppleTalkDatagram) -> ValidationResult {
        // Ch. 6 p. 6-3: Echoer discards packets whose DDP type is not 4.
        guard datagram.protocolType == AEPConstants.protocolType else {
            return .notAEP
        }

        // Ch. 6 p. 6-3 (data length 0 discarded) & Ch. 4 p. 4-13 (max DDP data 586 bytes).
        guard datagram.payload.count >= AEPConstants.minimumPacketSize,
              datagram.payload.count <= AEPConstants.maxPacketSize else {
            return .invalid
        }

        // Ch. 6 p. 6-3: Echoer responds ONLY when Echo function byte == 1 (Echo Request).
        guard datagram.payload[datagram.payload.startIndex] == AEPConstants.echoRequest else {
            return .notEchoRequest
        }

        // Bytes 1..N carry 0...585 bytes of opaque AEP data (Fig. 6-1, p. 6-3).
        let echoData = datagram.payload.count > 1
            ? Data(datagram.payload.dropFirst())
            : Data()

        return .echoRequest(echoData: echoData)
    }

    /// Quick check for whether a datagram carries a valid AEP Echo Request (Ch. 6 p. 6-3).
    public static func isEchoRequest(_ datagram: AppleTalkDatagram) -> Bool {
        if case .echoRequest = validateEchoRequest(datagram) {
            return true
        }
        return false
    }

    // MARK: - Packet Building

    /// Build an AEP Echo Request DDP payload (`[0x01] + echoData`) per Ch. 6 Fig. 6-1 (p. 6-3).
    public static func echoRequestPacket(echoData: Data = Data()) -> Data {
        var packet = Data(capacity: 1 + echoData.count)
        // Byte 0: Echo function = 1 (Echo Request), followed by opaque AEP data (0...585B).
        packet.append(AEPConstants.echoRequest)
        packet.append(echoData)
        return packet
    }

    /// Build an AEP Echo Reply DDP payload (`[0x02] + echoData`) per Ch. 6 Fig. 6-1 (p. 6-3).
    public static func echoReplyPacket(echoData: Data) -> Data {
        var packet = Data(capacity: 1 + echoData.count)
        // Byte 0: Echo function = 2 (Echo Reply), followed by echoed AEP data verbatim.
        packet.append(AEPConstants.echoReply)
        packet.append(echoData)
        return packet
    }

    /// Transform an incoming Echo Request payload into an Echo Reply payload per
    /// *Inside AppleTalk, 2nd Ed.*, Ch. 6 (p. 6-3): overwrite byte 0 from `0x01` (`Echo Request`)
    /// to `0x02` (`Echo Reply`) and preserve all subsequent `0...585` bytes verbatim.
    /// Returns `nil` if empty, `> 586` bytes, or byte 0 != `0x01`.
    public static func buildReplyFromRequest(_ requestPayload: Data) -> Data? {
        guard requestPayload.count >= AEPConstants.minimumPacketSize,
              requestPayload.count <= AEPConstants.maxPacketSize,
              requestPayload[requestPayload.startIndex] == AEPConstants.echoRequest else {
            return nil
        }

        // Ch. 6 p. 6-3: Echoer changes the first byte to 2 (Echo Reply) and leaves remaining bytes untouched.
        var reply = Data(requestPayload)
        reply[reply.startIndex] = AEPConstants.echoReply
        return reply
    }

    /// Build deterministic AEP echo data for ping sequence correlation and integrity checking.
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 6 (p. 6-4), AEP data is opaque to the Echoer, so
    /// the client embeds correlation fields to match replies to outstanding requests.
    ///
    /// Layout (clamped to `0...585` bytes per Ch. 6 Fig. 6-1 & App. C p. C-9):
    /// - `size >= 6`: `[4-byte BE sessionToken][2-byte BE sequence][repeating 0x10..0xFF, 0x00.. wrapping fill]`
    /// - `2 <= size < 6`: `[2-byte BE sequence][repeating 0x10.. wrapping fill]`
    /// - `size == 1`: `[low byte of sequence]`
    /// - `size == 0`: empty `Data`
    public static func buildPingPayload(
        sessionToken: UInt32,
        sequence: UInt16,
        size: Int
    ) -> Data {
        // Clamp to Appendix C p. C-9 AEP maximum data size (585 bytes).
        let clamped = max(0, min(size, AEPConstants.maxDataSize))
        guard clamped > 0 else { return Data() }

        var data = Data(capacity: clamped)
        if clamped >= 6 {
            // Bytes 0..3: big-endian 32-bit session token isolates concurrent ping runs.
            data.append(UInt8((sessionToken >> 24) & 0xFF))
            data.append(UInt8((sessionToken >> 16) & 0xFF))
            data.append(UInt8((sessionToken >> 8) & 0xFF))
            data.append(UInt8(sessionToken & 0xFF))
            // Bytes 4..5: big-endian 16-bit sequence number identifies the request.
            data.append(UInt8((sequence >> 8) & 0xFF))
            data.append(UInt8(sequence & 0xFF))
            // Bytes 6..<clamped: deterministic wrapping fill pattern starting at 0x10 for integrity checks.
            var fill: UInt8 = 0x10
            for _ in 6..<clamped {
                data.append(fill)
                fill &+= 1
            }
        } else if clamped >= 2 {
            // Compact layout when payloadSize is 2..5: big-endian sequence + wrapping 0x10 fill.
            data.append(UInt8((sequence >> 8) & 0xFF))
            data.append(UInt8(sequence & 0xFF))
            var fill: UInt8 = 0x10
            for _ in 2..<clamped {
                data.append(fill)
                fill &+= 1
            }
        } else {
            // 1-byte payload: low octet of sequence number.
            data.append(UInt8(sequence & 0xFF))
        }
        return data
    }

    // MARK: - Response Address Calculation

    /// Calculate the destination internet socket address for an Echo Reply per Ch. 6 (p. 6-3).
    ///
    /// Returns the Echo Request's originating `(sourceNet, sourceNode, sourceSocket)`, substituting
    /// `localNode` only as a defensive fallback if `datagram.sourceNode == 0` (unknown node ID,
    /// Ch. 4 pp. 4-6–4-7).
    public static func replyDestination(
        for datagram: AppleTalkDatagram,
        localNode: UInt8
    ) -> AppleTalkAddress {
        let destNode = datagram.sourceNode != 0 ? datagram.sourceNode : localNode
        return AppleTalkAddress(
            network: datagram.sourceNet,
            node: destNode,
            socket: datagram.sourceSocket
        )
    }

    // MARK: - Parsing

    /// Parse an AEP payload (DDP data of protocol type `4`, Ch. 6 Fig. 6-1 p. 6-3).
    ///
    /// Returns `nil` if empty, exceeds `586` bytes (Ch. 4 p. 4-13), or carries an Echo function
    /// code other than `1` (`Echo Request`) or `2` (`Echo Reply`).
    public static func parse(_ payload: Data) -> AEPPacket? {
        guard payload.count >= AEPConstants.minimumPacketSize,
              payload.count <= AEPConstants.maxPacketSize else {
            return nil
        }

        // Byte 0 = Echo function; bytes 1..N = AEP data (0...585 bytes, Fig. 6-1 p. 6-3).
        let functionCode = payload[payload.startIndex]
        let echoData = payload.count > 1
            ? Data(payload.dropFirst())
            : Data()

        switch functionCode {
        case AEPConstants.echoRequest:
            return .request(echoData: echoData)
        case AEPConstants.echoReply:
            return .reply(echoData: echoData)
        default:
            return nil
        }
    }
}

// MARK: - Always-On AEP Responder (Echoer on Socket 4)

/// Pure AEP Echoer responder (DDP SAS socket `4`, DDP type `4`) per
/// *Inside AppleTalk, Second Edition*, Ch. 6 (pp. 6-2–6-3, Fig. 6-1) and App. C (p. C-9).
///
/// Used by `LocalAppleTalkService`, `LToUDPService`, `AURPTunnelService`, `AppleTalkNode`,
/// and `AppleTalkRouter` so Classic Macs (e.g. Apple InterPoll) can ping AfterTalk whenever any
/// AppleTalk transport is active.
public enum AEPResponder {
    /// A prepared AEP Echo Reply ready for transmission back to the requester's originating socket.
    public struct Reply: Equatable, Sendable {
        /// Originating requester internet socket address `(sourceNet, sourceNode, sourceSocket)`.
        public let destination: AppleTalkAddress
        /// Always SAS socket `4` (Echoer socket, Ch. 6 p. 6-2 & App. C Fig. C-4 p. C-8).
        public let sourceSocket: UInt8
        /// Always DDP protocol type `4` (AEP, Ch. 6 p. 6-3 & App. C Fig. C-3 p. C-7).
        public let protocolType: UInt8
        /// Echo Reply payload (`[0x02] + original echoData`, `1...586` bytes).
        public let payload: Data
        /// Unicast 6-byte source hardware address from the request frame, if available
        /// (for direct-link EtherTalk replies without an extra AARP round-trip).
        public let replyHardwareAddress: [UInt8]?

        /// Create a prepared Echo Reply descriptor.
        public init(
            destination: AppleTalkAddress,
            sourceSocket: UInt8 = AEPConstants.echoerSocket,
            protocolType: UInt8 = AEPConstants.protocolType,
            payload: Data,
            replyHardwareAddress: [UInt8]? = nil
        ) {
            self.destination = destination
            self.sourceSocket = sourceSocket
            self.protocolType = protocolType
            self.payload = payload
            self.replyHardwareAddress = replyHardwareAddress
        }
    }

    /// Evaluate an incoming DDP datagram and construct the Echo Reply if it is a valid
    /// AEP Echo Request addressed to this node's Echoer (SAS socket `4`, Ch. 6 pp. 6-2–6-3).
    ///
    /// - Parameters:
    ///   - datagram: Incoming DDP datagram.
    ///   - localAddress: This node's acquired AppleTalk address (`nil` suppresses replies).
    ///   - networkRange: Optional local cable `THIS-NET-RANGE` for Phase 2 broadcast matching.
    ///   - allowIntranodeSelf: If `true`, allows an intranode ping from another socket on the
    ///     same node (never from socket 4 to prevent loops). Wire transports pass `false`.
    /// - Returns: A ``Reply`` to transmit, or `nil` if the datagram should not be echoed.
    public static func makeReply(
        for datagram: AppleTalkDatagram,
        localAddress: AppleTalkAddress?,
        networkRange: AppleTalkNetworkRange? = nil,
        allowIntranodeSelf: Bool = false
    ) -> Reply? {
        guard let localAddress else { return nil }
        // Ch. 6 pp. 6-2–6-3: Echoer listens strictly on SAS socket 4 and requires DDP type 4.
        guard datagram.protocolType == AEPConstants.protocolType,
              datagram.destinationSocket == AEPConstants.echoerSocket else {
            return nil
        }

        // Ch. 4 pp. 4-5–4-7 & App. C Fig. C-4: node 0 (unknown), node 255 (broadcast),
        // and sockets 0 / 255 (reserved/invalid) are never valid unicast reply targets.
        guard datagram.sourceNode != 0, datagram.sourceNode != 0xFF,
              datagram.sourceSocket != 0, datagram.sourceSocket != 0xFF else {
            return nil
        }

        // Prevent self-echo loops: ignore wire frames claiming our own node on our local network.
        let sameNode = datagram.sourceNode == localAddress.node
        let sameLocalNet = datagram.sourceNet == localAddress.network
            || datagram.sourceNet == 0
            || localAddress.network == 0
        if sameNode && sameLocalNet {
            guard allowIntranodeSelf, datagram.sourceSocket != AEPConstants.echoerSocket else {
                return nil
            }
        }

        // Verify destination node matches our node ID or cable broadcast 0xFF (Ch. 4 pp. 4-6–4-7).
        let destNodeMatches = datagram.destinationNode == localAddress.node || datagram.destinationNode == 0xFF
        guard destNodeMatches else { return nil }

        // Verify destination network matches our network, 0 (this-cable wildcard, Ch. 4 p. 4-6),
        // or a Phase 2 cable-wide broadcast within THIS-NET-RANGE.
        let destNetMatches = datagram.destinationNet == localAddress.network
            || datagram.destinationNet == 0
            || localAddress.network == 0
            || (datagram.destinationNode == 0xFF && (networkRange?.contains(datagram.destinationNet) ?? false))
        guard destNetMatches else { return nil }

        // Ch. 6 p. 6-3: flip byte 0 from 0x01 (Echo Request) -> 0x02 (Echo Reply), keeping bytes 1..N intact.
        guard let replyPayload = AEPPacketBuilder.buildReplyFromRequest(datagram.payload) else {
            return nil
        }

        // Ch. 6 p. 6-3: reply to the Echo Request sender's internet socket address.
        let destination = AppleTalkAddress(
            network: datagram.sourceNet,
            node: datagram.sourceNode,
            socket: datagram.sourceSocket
        )

        // Only reuse linkSource as a direct-reply MAC when it is a valid 6-byte unicast address
        // (IEEE 802.3 I/G multicast bit 0 of byte 0 == 0).
        let directMAC: [UInt8]?
        if let mac = datagram.linkSource, mac.count == 6, (mac[0] & 0x01) == 0 {
            directMAC = mac
        } else {
            directMAC = nil
        }

        return Reply(
            destination: destination,
            sourceSocket: AEPConstants.echoerSocket,
            protocolType: AEPConstants.protocolType,
            payload: replyPayload,
            replyHardwareAddress: directMAC
        )
    }
}

// MARK: - Ping Target Parsing

/// A target for `AEPPingClient` / `aft talk ping`: either a numeric AppleTalk address
/// or an NBP name to resolve.
public enum AEPPingTarget: Equatable, Sendable {
    /// Direct AppleTalk address (destination socket is always normalized to socket 4).
    case address(AppleTalkAddress)
    /// NBP entity name to resolve before pinging (default type `"="` matches any service,
    /// default zone `"*"` matches the local zone).
    case nbpName(object: String, type: String, zone: String)

    /// Human-readable target representation.
    public var displayDescription: String {
        switch self {
        case .address(let addr):
            return "\(addr.network).\(addr.node).\(addr.socket)"
        case .nbpName(let object, let type, let zone):
            return "\(object):\(type)@\(zone)"
        }
    }

    /// Parse a target string as either a numeric AppleTalk address (`net.node`, `net.node.socket`,
    /// or `net:node:socket`) or an NBP name (`object`, `object@zone`, `object:type`,
    /// `object:type@zone`, or `object:type:zone`).
    ///
    /// Returns `nil` for empty strings or malformed purely-numeric dotted addresses (e.g. `"99999.1"`).
    public static func parse(_ raw: String) -> AEPPingTarget? {
        let trimmed = trimWhitespace(raw)
        guard !trimmed.isEmpty else { return nil }

        // Check numeric dot-separated formats first: "net.node" or "net.node.socket".
        if !trimmed.contains("@") && !trimmed.contains(":") && trimmed.contains(".") {
            let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
            if (parts.count == 2 || parts.count == 3),
               parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) {
                guard let net = UInt16(parts[0]),
                      let node = UInt8(parts[1]),
                      node != 0 else {
                    return nil
                }
                if parts.count == 3 {
                    guard UInt8(parts[2]) != nil else { return nil }
                }
                return .address(AppleTalkAddress(
                    network: net,
                    node: node,
                    socket: AEPConstants.echoerSocket
                ))
            }
        }

        // Check 3-part numeric colon-separated format: "net:node:socket".
        if !trimmed.contains("@") && trimmed.contains(":") {
            let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count == 3,
               parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) {
                guard let net = UInt16(parts[0]),
                      let node = UInt8(parts[1]),
                      node != 0,
                      UInt8(parts[2]) != nil else {
                    return nil
                }
                return .address(AppleTalkAddress(
                    network: net,
                    node: node,
                    socket: AEPConstants.echoerSocket
                ))
            }
        }

        // Otherwise treat as an NBP name.
        if let atIndex = trimmed.lastIndex(of: "@") {
            let left = String(trimmed[..<atIndex])
            let zonePart = trimWhitespace(String(trimmed[trimmed.index(after: atIndex)...]))
            let parts = left.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let objectPart = parts.count > 0 ? trimWhitespace(String(parts[0])) : ""
            let typePart = parts.count > 1 ? trimWhitespace(String(parts[1])) : ""
            let object = objectPart.isEmpty ? "=" : objectPart
            let type = typePart.isEmpty ? "=" : typePart
            let zone = zonePart.isEmpty ? "*" : zonePart
            return .nbpName(object: object, type: type, zone: zone)
        }

        let parts = trimmed.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        let objectPart = parts.count > 0 ? trimWhitespace(String(parts[0])) : ""
        let typePart = parts.count > 1 ? trimWhitespace(String(parts[1])) : ""
        let zonePart = parts.count > 2 ? trimWhitespace(String(parts[2])) : ""
        let object = objectPart.isEmpty ? "=" : objectPart
        let type = typePart.isEmpty ? "=" : typePart
        let zone = zonePart.isEmpty ? "*" : zonePart
        return .nbpName(object: object, type: type, zone: zone)
    }

    private static func trimWhitespace(_ string: String) -> String {
        guard let first = string.firstIndex(where: { !$0.isWhitespace }),
              let last = string.lastIndex(where: { !$0.isWhitespace }) else {
            return ""
        }
        return String(string[first...last])
    }
}

// MARK: - Ping Errors, Configuration, Replies & Statistics

/// Errors thrown by `AEPPingClient`.
public enum AEPPingError: Error, LocalizedError, Equatable, Sendable {
    case invalidPayloadSize(Int)
    case invalidTarget(String)
    case nbpNotFound(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPayloadSize(let size):
            return "Invalid AEP payload size \(size): must be between 0 and \(AEPConstants.maxDataSize) bytes."
        case .invalidTarget(let target):
            return "Invalid AEP ping target '\(target)'."
        case .nbpNotFound(let name):
            return "Could not resolve NBP name '\(name)'."
        }
    }
}

/// Configuration for an AEP ping session.
public struct AEPPingConfiguration: Equatable, Sendable {
    /// Number of echo requests to transmit. `nil` runs continuously until cancelled.
    public var count: Int?
    /// Delay between consecutive echo requests.
    public var interval: Duration
    /// Timeout waiting for each echo reply.
    public var timeout: Duration
    /// Number of AEP echo data bytes (`0...585`, excluding the 1-byte AEP function code).
    public var payloadSize: Int
    /// Local DDP source socket (ignored when `io` conforms to `AppleTalkBoundSocketIO`).
    public var sourceSocket: UInt8

    public init(
        count: Int? = 4,
        interval: Duration = .seconds(1),
        timeout: Duration = .seconds(2),
        payloadSize: Int = AEPConstants.defaultPingPayloadSize,
        sourceSocket: UInt8 = AEPConstants.defaultClientSocket
    ) {
        self.count = count
        self.interval = interval
        self.timeout = timeout
        self.payloadSize = payloadSize
        self.sourceSocket = sourceSocket
    }
}

/// Result of a single AEP Echo Request.
public struct AEPPingReply: Equatable, Sendable {
    /// 1-based sequence number.
    public let sequence: UInt16
    /// Target address sent to (socket 4).
    public let target: AppleTalkAddress
    /// Responder address from the Echo Reply (`nil` on timeout).
    public let responder: AppleTalkAddress?
    /// AEP echo data payload size in bytes (excluding the 1-byte function code).
    public let payloadSize: Int
    /// Round-trip time (`nil` on timeout).
    public let roundTripTime: Duration?

    /// Total DDP payload size in bytes (`1 + payloadSize`).
    public var ddpPayloadSize: Int { 1 + payloadSize }

    /// Whether a matching Echo Reply arrived before timeout.
    public var succeeded: Bool { roundTripTime != nil }

    /// Round-trip time in milliseconds (`nil` on timeout).
    public var roundTripMilliseconds: Double? {
        roundTripTime.map(AEPPingStatistics.milliseconds(from:))
    }

    public init(
        sequence: UInt16,
        target: AppleTalkAddress,
        responder: AppleTalkAddress?,
        payloadSize: Int,
        roundTripTime: Duration?
    ) {
        self.sequence = sequence
        self.target = target
        self.responder = responder
        self.payloadSize = payloadSize
        self.roundTripTime = roundTripTime
    }
}

/// Aggregate statistics for an AEP ping run.
public struct AEPPingStatistics: Equatable, Sendable {
    public let target: AppleTalkAddress
    public let transmitted: Int
    public let received: Int
    public let minRTT: Duration?
    public let avgRTT: Duration?
    public let maxRTT: Duration?

    /// Number of packets with no reply received.
    public var lost: Int { max(0, transmitted - received) }

    /// Packet loss percentage in `0.0...100.0`.
    public var packetLossPercent: Double {
        guard transmitted > 0 else { return 0.0 }
        return (Double(lost) / Double(transmitted)) * 100.0
    }

    public var minRTTMilliseconds: Double? { minRTT.map(Self.milliseconds(from:)) }
    public var avgRTTMilliseconds: Double? { avgRTT.map(Self.milliseconds(from:)) }
    public var maxRTTMilliseconds: Double? { maxRTT.map(Self.milliseconds(from:)) }

    public init(
        target: AppleTalkAddress,
        transmitted: Int,
        received: Int,
        minRTT: Duration?,
        avgRTT: Duration?,
        maxRTT: Duration?
    ) {
        self.target = target
        self.transmitted = max(0, transmitted)
        self.received = max(0, min(received, max(0, transmitted)))
        self.minRTT = minRTT
        self.avgRTT = avgRTT
        self.maxRTT = maxRTT
    }

    /// Compute summary statistics from a list of per-packet `AEPPingReply` outcomes.
    public init(target: AppleTalkAddress, replies: [AEPPingReply]) {
        self.target = target
        self.transmitted = replies.count
        let rtts = replies.compactMap(\.roundTripTime)
        self.received = rtts.count
        if rtts.isEmpty {
            self.minRTT = nil
            self.avgRTT = nil
            self.maxRTT = nil
        } else {
            self.minRTT = rtts.min()
            self.maxRTT = rtts.max()
            // Accumulate attoseconds safely to avoid overflow even for long runs.
            var totalSeconds: Double = 0
            for rtt in rtts {
                totalSeconds += Self.seconds(from: rtt)
            }
            let avgSeconds = totalSeconds / Double(rtts.count)
            self.avgRTT = .nanoseconds(Int64((avgSeconds * 1_000_000_000.0).rounded()))
        }
    }

    /// Convert a `Duration` to milliseconds.
    public static func milliseconds(from duration: Duration) -> Double {
        seconds(from: duration) * 1_000.0
    }

    private static func seconds(from duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) + (Double(c.attoseconds) / 1e18)
    }
}

/// Complete output of a finished AEP ping session.
public struct AEPPingResult: Equatable, Sendable {
    public let target: AppleTalkAddress
    public let resolvedNBPName: String?
    public let replies: [AEPPingReply]
    public let statistics: AEPPingStatistics

    public init(
        target: AppleTalkAddress,
        resolvedNBPName: String? = nil,
        replies: [AEPPingReply]
    ) {
        self.target = target
        self.resolvedNBPName = resolvedNBPName
        self.replies = replies
        self.statistics = AEPPingStatistics(target: target, replies: replies)
    }
}

// MARK: - Async AEP Ping Client

/// Async AppleTalk Echo Protocol (AEP) ping client over any `AppleTalkDatagramIO`.
///
/// Implements the AEP client operation described in *Inside AppleTalk, Second Edition*,
/// Ch. 6 (p. 6-4): resolves an optional NBP target to its network/node, transmits Echo Requests
/// (`DDP type = 4`, `Echo function = 1`) from an open client socket to destination SAS socket `4`,
/// correlates Echo Replies (`Echo function = 2`) by exact payload equality, and estimates RTT.
///
/// Works over EtherTalk (`LocalAppleTalkService`), `AppleTalkSocket`, `LToUDPService`,
/// `AURPTunnelService`, XPC helper proxy (`XPCDDPDatagramIO`), and in-memory test mocks.
public struct AEPPingClient: Sendable {
    /// Underlying DDP datagram transport used to send Echo Requests and receive Echo Replies.
    public let io: any AppleTalkDatagramIO

    /// Create an AEP ping client backed by `io`.
    public init(io: any AppleTalkDatagramIO) {
        self.io = io
    }

    /// Check whether an incoming DDP datagram is an exact matching Echo Reply for a sent request.
    ///
    /// Verifies per *Inside AppleTalk, 2nd Ed.*, Ch. 6 (pp. 6-3–6-4):
    /// - `DDP type == 4` (AEP)
    /// - `destinationSocket == expectedSourceSocket` (Echoer returns reply to requester's socket)
    /// - `sourceSocket == 4` (Echoer SAS socket)
    /// - Responder network/node matches `expectedTarget` (allowing node `0xFF` broadcast and
    ///   network `0` local-cable wildcard per Ch. 4 pp. 4-6–4-7)
    /// - Payload decodes as `.reply` (`0x02`) with byte-for-byte identical echo data
    public static func matchesReply(
        _ datagram: AppleTalkDatagram,
        expectedTarget: AppleTalkAddress,
        expectedSourceSocket: UInt8,
        expectedEchoData: Data
    ) -> Bool {
        // Ch. 6 pp. 6-3–6-4: Echo Reply uses DDP type 4 from Echoer SAS 4 back to requester's socket.
        guard datagram.protocolType == AEPConstants.protocolType,
              datagram.destinationSocket == expectedSourceSocket,
              datagram.sourceSocket == AEPConstants.echoerSocket else {
            return false
        }

        // Broadcast target (node 0xFF, Ch. 4 p. 4-7) accepts replies from any responder node;
        // unicast target must match responder node and network (0 = local cable wildcard, Ch. 4 p. 4-6).
        if expectedTarget.node != 0xFF {
            guard datagram.sourceNode == expectedTarget.node else { return false }
            let netMatches = expectedTarget.network == 0
                || datagram.sourceNet == 0
                || datagram.sourceNet == expectedTarget.network
            guard netMatches else { return false }
        }

        // Ch. 6 p. 6-4: correlate Echo Reply (function 2) by comparing echoed client-chosen data.
        guard case .reply(let echoedData) = AEPPacketBuilder.parse(datagram.payload) else {
            return false
        }

        return echoedData == expectedEchoData
    }

    /// Resolve an ``AEPPingTarget`` (numeric address or NBP name) to a concrete destination
    /// address with socket `4` (``AEPConstants/echoerSocket``).
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 6 (p. 6-4), an AEP client resolving a target via NBP
    /// keeps the resolved network and node numbers and targets SAS socket `4` (Echoer) rather than
    /// the NBP entity's service socket.
    public static func resolveTarget(
        _ target: AEPPingTarget,
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8 = AEPConstants.defaultClientSocket,
        router: AppleTalkRouterInfo? = nil,
        timeout: Duration = .seconds(3)
    ) async throws -> (address: AppleTalkAddress, resolvedNBPName: String?) {
        switch target {
        case .address(let addr):
            // Normalize destination socket to Echoer SAS 4 (Ch. 6 p. 6-2).
            let normalized = AppleTalkAddress(
                network: addr.network,
                node: addr.node,
                socket: AEPConstants.echoerSocket
            )
            return (normalized, nil)

        case .nbpName(let object, let type, let zone):
            let effectiveSocket = (io as? any AppleTalkBoundSocketIO)?.boundAddress.socket ?? replySocket
            let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                io: io,
                localAddress: localAddress,
                replySocket: effectiveSocket,
                router: router,
                object: object,
                type: type,
                zone: zone,
                timeout: timeout,
                retryInterval: .milliseconds(750)
            )
            guard let tuple = tuples.first else {
                throw AEPPingError.nbpNotFound(target.displayDescription)
            }
            // Per Inside AppleTalk 2nd Ed., Ch. 6 (p. 6-4): keep the NBP-resolved network and node
            // and direct the Echo Request to SAS socket 4 (Echoer).
            let echoAddr = AppleTalkAddress(
                network: tuple.network,
                node: tuple.node,
                socket: AEPConstants.echoerSocket
            )
            let resolvedZone = (tuple.zone.isEmpty || tuple.zone == "*") ? zone : tuple.zone
            let resolvedName = "\(tuple.object):\(tuple.type)@\(resolvedZone)"
            return (echoAddr, resolvedName)
        }
    }

    /// Send a single AEP Echo Request and wait up to `timeout` for its matching Echo Reply.
    public func pingOnce(
        target: AppleTalkAddress,
        sequence: UInt16 = 1,
        payloadSize: Int = AEPConstants.defaultPingPayloadSize,
        timeout: Duration = .seconds(2),
        sourceSocket: UInt8 = AEPConstants.defaultClientSocket,
        sessionToken: UInt32? = nil
    ) async throws -> AEPPingReply {
        guard (0...AEPConstants.maxDataSize).contains(payloadSize) else {
            throw AEPPingError.invalidPayloadSize(payloadSize)
        }

        let effectiveSocket = (io as? any AppleTalkBoundSocketIO)?.boundAddress.socket ?? sourceSocket
        let destination = AppleTalkAddress(
            network: target.network,
            node: target.node,
            socket: AEPConstants.echoerSocket
        )
        let token = sessionToken ?? UInt32.random(in: 1...UInt32.max)
        let echoData = AEPPacketBuilder.buildPingPayload(
            sessionToken: token,
            sequence: sequence,
            size: payloadSize
        )
        let requestPayload = AEPPacketBuilder.echoRequestPacket(echoData: echoData)

        let reader = AEPDatagramInbox(io: io)
        await reader.start()

        do {
            let sendTime = ContinuousClock.now
            try await io.sendDDP(
                destination: destination,
                sourceSocket: effectiveSocket,
                protocolType: AEPConstants.protocolType,
                payload: requestPayload
            )

            let deadline = sendTime + timeout
            let reply = await awaitMatchingReply(
                inbox: reader,
                sequence: sequence,
                destination: destination,
                sourceSocket: effectiveSocket,
                expectedEchoData: echoData,
                sendTime: sendTime,
                deadline: deadline
            )
            // Deterministically await reader teardown before returning so a
            // consecutive `pingOnce` on the same `AppleTalkDatagramIO` never
            // races with the dying reader loop for incoming replies.
            await reader.stop()
            return reply
        } catch {
            await reader.stop()
            throw error
        }
    }

    /// Stream per-packet `AEPPingReply` outcomes as they complete.
    ///
    /// Uses a single background reader loop across the entire session so `XPCDDPDatagramIO`
    /// never sees overlapping `recvPacket` calls and EtherTalk keeps draining AARP/AEP frames
    /// during inter-packet intervals.
    public func pingStream(
        target: AppleTalkAddress,
        configuration: AEPPingConfiguration = AEPPingConfiguration()
    ) -> AsyncThrowingStream<AEPPingReply, any Error> {
        let io = self.io
        return AsyncThrowingStream { continuation in
            let task = Task {
                guard (0...AEPConstants.maxDataSize).contains(configuration.payloadSize) else {
                    continuation.finish(throwing: AEPPingError.invalidPayloadSize(configuration.payloadSize))
                    return
                }

                let effectiveSocket = (io as? any AppleTalkBoundSocketIO)?.boundAddress.socket
                    ?? configuration.sourceSocket
                let destination = AppleTalkAddress(
                    network: target.network,
                    node: target.node,
                    socket: AEPConstants.echoerSocket
                )
                let sessionToken = UInt32.random(in: 1...UInt32.max)

                let inbox = AEPDatagramInbox(io: io)
                await inbox.start()

                var sequence: UInt16 = 1
                var sentCount = 0

                do {
                    while !Task.isCancelled {
                        if let limit = configuration.count, sentCount >= limit {
                            break
                        }

                        let echoData = AEPPacketBuilder.buildPingPayload(
                            sessionToken: sessionToken,
                            sequence: sequence,
                            size: configuration.payloadSize
                        )
                        let requestPayload = AEPPacketBuilder.echoRequestPacket(echoData: echoData)

                        let sendTime = ContinuousClock.now
                        try await io.sendDDP(
                            destination: destination,
                            sourceSocket: effectiveSocket,
                            protocolType: AEPConstants.protocolType,
                            payload: requestPayload
                        )

                        let deadline = sendTime + configuration.timeout
                        let reply = await awaitMatchingReply(
                            inbox: inbox,
                            sequence: sequence,
                            destination: destination,
                            sourceSocket: effectiveSocket,
                            expectedEchoData: echoData,
                            sendTime: sendTime,
                            deadline: deadline
                        )

                        if Task.isCancelled { break }
                        continuation.yield(reply)
                        sentCount += 1
                        sequence = sequence == UInt16.max ? 1 : (sequence + 1)

                        if let limit = configuration.count, sentCount >= limit {
                            break
                        }

                        let nextSendTime = sendTime + configuration.interval
                        if nextSendTime > ContinuousClock.now {
                            try await Task.sleep(until: nextSendTime, clock: .continuous)
                        }
                    }
                    await inbox.stop()
                    continuation.finish()
                } catch is CancellationError {
                    await inbox.stop()
                    continuation.finish()
                } catch {
                    await inbox.stop()
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Run a complete ping session, optionally invoking `onReply` after each packet,
    /// and return all replies with computed summary statistics.
    public func ping(
        target: AppleTalkAddress,
        configuration: AEPPingConfiguration = AEPPingConfiguration(),
        resolvedNBPName: String? = nil,
        onReply: (@Sendable (AEPPingReply) async -> Void)? = nil
    ) async throws -> AEPPingResult {
        guard (0...AEPConstants.maxDataSize).contains(configuration.payloadSize) else {
            throw AEPPingError.invalidPayloadSize(configuration.payloadSize)
        }

        let destination = AppleTalkAddress(
            network: target.network,
            node: target.node,
            socket: AEPConstants.echoerSocket
        )
        var replies: [AEPPingReply] = []
        if let count = configuration.count, count > 0 {
            replies.reserveCapacity(count)
        }

        for try await reply in pingStream(target: destination, configuration: configuration) {
            replies.append(reply)
            await onReply?(reply)
        }

        return AEPPingResult(
            target: destination,
            resolvedNBPName: resolvedNBPName,
            replies: replies
        )
    }

    // MARK: - Reply Waiting

    private func awaitMatchingReply(
        inbox: AEPDatagramInbox,
        sequence: UInt16,
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        expectedEchoData: Data,
        sendTime: ContinuousClock.Instant,
        deadline: ContinuousClock.Instant
    ) async -> AEPPingReply {
        while !Task.isCancelled && ContinuousClock.now < deadline {
            guard let datagram = await inbox.next(until: deadline) else {
                break
            }
            if Self.matchesReply(
                datagram,
                expectedTarget: destination,
                expectedSourceSocket: sourceSocket,
                expectedEchoData: expectedEchoData
            ) {
                let rtt = ContinuousClock.now - sendTime
                let responder = AppleTalkAddress(
                    network: datagram.sourceNet,
                    node: datagram.sourceNode,
                    socket: datagram.sourceSocket
                )
                return AEPPingReply(
                    sequence: sequence,
                    target: destination,
                    responder: responder,
                    payloadSize: expectedEchoData.count,
                    roundTripTime: rtt
                )
            }
        }

        return AEPPingReply(
            sequence: sequence,
            target: destination,
            responder: nil,
            payloadSize: expectedEchoData.count,
            roundTripTime: nil
        )
    }
}

// MARK: - Single-Reader Datagram Inbox

/// Owns a single background `io.readDDP()` loop for the duration of a ping session
/// and supports deadline-bounded pops without cancelling the underlying `readDDP()`
/// between consecutive echo requests.
private actor AEPDatagramInbox {
    private let io: any AppleTalkDatagramIO
    private var buffer: [AppleTalkDatagram] = []
    private var waiter: CheckedContinuation<AppleTalkDatagram?, Never>?
    private var waiterGen: UInt64 = 0
    private var readTask: Task<Void, Never>?
    private var isStopped = false

    init(io: any AppleTalkDatagramIO) {
        self.io = io
    }

    func start() {
        guard readTask == nil, !isStopped else { return }
        let io = self.io
        readTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    if let datagram = try await io.readDDP() {
                        await self?.push(datagram)
                    } else {
                        // Avoid busy-spinning on non-blocking or mock IOs that return nil immediately.
                        try? await Task.sleep(for: .milliseconds(1))
                    }
                } catch {
                    await self?.markStopped()
                    return
                }
            }
        }
    }

    private func markStopped() {
        isStopped = true
        readTask = nil
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
    }

    func stop() async {
        isStopped = true
        let task = readTask
        readTask = nil
        task?.cancel()
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
        // Await completion of the background reader task so no overlapping
        // `io.readDDP()` call remains active after `stop()` returns.
        await task?.value
    }

    private func push(_ datagram: AppleTalkDatagram) {
        guard !isStopped else { return }
        if let w = waiter {
            waiter = nil
            w.resume(returning: datagram)
        } else if buffer.count < 256 {
            buffer.append(datagram)
        }
    }

    func next(until deadline: ContinuousClock.Instant) async -> AppleTalkDatagram? {
        if !buffer.isEmpty {
            return buffer.removeFirst()
        }
        if isStopped || ContinuousClock.now >= deadline {
            return nil
        }

        waiterGen &+= 1
        let gen = waiterGen
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<AppleTalkDatagram?, Never>) in
                if !self.buffer.isEmpty {
                    cont.resume(returning: self.buffer.removeFirst())
                    return
                }
                if self.isStopped || ContinuousClock.now >= deadline {
                    cont.resume(returning: nil)
                    return
                }
                self.waiter = cont
                Task { [weak self] in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    await self?.expireWaiter(generation: gen)
                }
            }
        } onCancel: {
            Task { await self.expireWaiter(generation: gen) }
        }
    }

    private func expireWaiter(generation: UInt64) {
        guard generation == waiterGen else { return }
        if let w = waiter {
            waiter = nil
            w.resume(returning: nil)
        }
    }
}
