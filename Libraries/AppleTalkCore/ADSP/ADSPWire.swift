// ADSPWire.swift
// AppleTalkCore
//
// Wire-format codec, descriptor validation, and 32-bit modular sequence
// arithmetic for the AppleTalk Data Stream Protocol (ADSP, DDP type 7) per
// *Inside AppleTalk, Second Edition* (1990), Chapter 12 ("AppleTalk Data
// Stream Protocol", pp. 12-1–12-39).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

// MARK: - Protocol Constants

/// Wire-format and protocol constants defined by *Inside AppleTalk, Second Edition*,
/// Chapter 12 ("Packet format", pp. 12-12–12-13; "Control packets", pp. 12-14–12-15;
/// "Attention messages", pp. 12-19–12-21; "Open-connection Control packet format",
/// pp. 12-27–12-29).
public enum ADSPConstants {
    /// DDP protocol type for ADSP (`7`; "Packet format", p. 12-12, Fig. 12-2 p. 12-13).
    public static let ddpType: UInt8 = DDPConstants.protocolADSP // 0x07

    /// Fixed size of the ADSP header in bytes ("Packet format", p. 12-12, Fig. 12-2 p. 12-13).
    ///
    /// Layout (all multi-byte fields big-endian):
    /// - Bytes `0..1`: 16-bit `Source ConnID`
    /// - Bytes `2..5`: 32-bit `PktFirstByteSeq` (or `PktAttnSendSeq` on Attention packets)
    /// - Bytes `6..9`: 32-bit `PktNextRecvSeq` (or `PktAttnRecvSeq` on Attention packets)
    /// - Bytes `10..11`: 16-bit `PktRecvWdw` (or `PktAttnRecvWdw = 0` on Attention packets)
    /// - Byte `12`: 8-bit ADSP descriptor
    public static let headerSize = 13

    /// Size of the open-connection parameter block immediately following the 13-byte header
    /// ("Open-connection Control packet format", pp. 12-27–12-29, Fig. 12-11 p. 12-29).
    ///
    /// Layout (big-endian):
    /// - Bytes `13..14`: 16-bit `ADSP version` (`0x0100`)
    /// - Bytes `15..16`: 16-bit `Destination ConnID`
    /// - Bytes `17..20`: 32-bit `PktAttnRecvSeq`
    public static let openPayloadSize = 8

    /// Total byte length of an open-connection control packet (`13 + 8 = 21` bytes;
    /// Fig. 12-11, p. 12-29).
    public static let openPacketSize = headerSize + openPayloadSize

    /// Maximum client data payload bytes in a single ADSP data packet (`0...572` bytes;
    /// "Packet format", p. 12-12, Fig. 12-2 p. 12-13). Total DDP data is at most
    /// `13 + 572 = 585` bytes, fitting within DDP's 586-byte maximum.
    public static let maxDataPayloadSize = 572

    /// Size in bytes of the big-endian 16-bit `AttnCode` field at the start of an
    /// Attention data packet's payload ("Attention messages", p. 12-19, Fig. 12-7 p. 12-20).
    public static let attentionCodeSize = 2

    /// Maximum client data bytes in an ADSP Attention message (`572 - 2 = 570` bytes;
    /// "Attention messages", p. 12-19, Fig. 12-7 p. 12-20).
    public static let maxAttentionDataSize = 570

    /// Highest client-usable Attention code (`0x0000...0xEFFF`). Codes `0xF000...0xFFFF`
    /// are reserved by Apple for future ADSP expansion ("Attention messages", p. 12-19).
    public static let maxAttentionCode: UInt16 = 0xEFFF

    /// ADSP protocol version 1.0 (`$0100`). All other version values are reserved;
    /// receivers must reject incompatible versions with Open Connection Denial
    /// ("Open-connection Control packet format", p. 12-28).
    public static let protocolVersion: UInt16 = 0x0100

    /// Reserved connection identifier meaning "unknown" ("Connection identifiers", p. 12-6).
    /// Used as `Destination ConnID` in initial Open Connection Requests and as
    /// `Source ConnID` in Open Connection Denials (pp. 12-26–12-28).
    public static let unknownConnID: UInt16 = 0

    // MARK: Descriptor Byte Bit Masks (Fig. 12-2, p. 12-13)

    /// Bit 7 (`0x80`): Control bit (`1` = Control packet, `0` = Data or Attention data;
    /// "Packet format", p. 12-12, Fig. 12-2 p. 12-13).
    public static let controlBit: UInt8 = 0x80

    /// Bit 6 (`0x40`): Ack Request bit (`1` = remote end must immediately reply with an
    /// acknowledgment carrying current `RecvSeq` and `RecvWdw`; "Packet format", p. 12-12).
    public static let ackRequestBit: UInt8 = 0x40

    /// Bit 5 (`0x20`): End-of-Message (EOM) bit (`1` = marks end of client message,
    /// consuming 1 sequence unit; valid ONLY on Data packets; "ADSP messages", p. 12-9,
    /// "Packet format", p. 12-12, Fig. 12-2 p. 12-13).
    public static let eomBit: UInt8 = 0x20

    /// Bit 4 (`0x10`): Attention bit (`1` = Attention data or Attention Ack packet;
    /// "Packet format", p. 12-12, Fig. 12-2 p. 12-13).
    public static let attentionBit: UInt8 = 0x10

    /// Bits 3..0 (`0x0F`): 4-bit Control code field ("Control packets", p. 12-14).
    public static let controlCodeMask: UInt8 = 0x0F
}

// MARK: - 32-Bit Modular Sequence Arithmetic

/// 32-bit unsigned modular sequence number comparison helpers per *Inside AppleTalk,
/// Second Edition*, Chapter 12 ("Sequence numbers", p. 12-7; "Attention messages", p. 12-21).
///
/// Both data-stream byte sequence numbers (`SendSeq`, `FirstRtmtSeq`, `RecvSeq`, `SendWdwSeq`)
/// and attention packet sequence numbers (`AttnSendSeq`, `AttnRecvSeq`) are unsigned 32-bit
/// integers starting at `0` and wrapping from `0xFFFFFFFF` to `0x00000000`. Because ADSP's
/// maximum 16-bit window (`0xFFFF = 65535`) is strictly less than `2^31`, signed 32-bit
/// modular subtraction (`Int32(bitPattern: a &- b)`) unambiguously orders any two sequence
/// numbers within a live window.
public enum ADSPSequence {
    /// Returns `true` if `a` strictly precedes `b` in modulo-`2^32` order ("Sequence numbers", p. 12-7).
    @inline(__always)
    public static func lessThan(_ a: UInt32, _ b: UInt32) -> Bool {
        // Signed 32-bit difference is negative iff `b` lies within (0, 2^31) ahead of `a` mod 2^32.
        Int32(bitPattern: a &- b) < 0
    }

    /// Returns `true` if `a` precedes or equals `b` in modulo-`2^32` order ("Sequence numbers", p. 12-7).
    @inline(__always)
    public static func lessThanOrEqual(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) <= 0
    }

    /// Returns `true` if `a` strictly follows `b` in modulo-`2^32` order ("Sequence numbers", p. 12-7).
    @inline(__always)
    public static func greaterThan(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) > 0
    }

    /// Returns `true` if `a` follows or equals `b` in modulo-`2^32` order ("Sequence numbers", p. 12-7).
    @inline(__always)
    public static func greaterThanOrEqual(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) >= 0
    }

    /// Signed modular distance `b - a` (`> 0` when `b` is ahead of `a`, `< 0` when behind).
    @inline(__always)
    public static func distance(from a: UInt32, to b: UInt32) -> Int32 {
        Int32(bitPattern: b &- a)
    }

    /// Returns `true` if `value` lies within the closed modular interval `[lower, upper]`
    /// (requires `lower <= upper` in modulo-`2^32` order).
    ///
    /// Used for ACK validation (`FirstRtmtSeq <= PktNextRecvSeq <= SendSeq`, p. 12-8) and
    /// Forward Reset range validation (`RecvSeq <= PktFirstByteSeq <= RecvSeq + RecvWdw`
    /// and `SendSeq <= PktNextRecvSeq <= SendWdwSeq + 1`, p. 12-10).
    @inline(__always)
    public static func inClosedRange(_ value: UInt32, from lower: UInt32, to upper: UInt32) -> Bool {
        guard lessThanOrEqual(lower, upper) else { return false }
        // Unsigned modular offsets from `lower` map the wrapped arc [lower, upper] to [0, upper &- lower].
        return (value &- lower) <= (upper &- lower)
    }
}

// MARK: - Control Codes & Descriptor

/// ADSP control packet codes occupying bits 3..0 of the descriptor byte when
/// `Control = 1` and `Attention = 0` (*Inside AppleTalk, Second Edition*, Ch. 12,
/// "Control packets", pp. 12-14–12-15; "Open-connection Control packet format", p. 12-28).
///
/// Control codes `9...15` (`0x9...0xF`) are reserved by Apple and must be rejected as
/// invalid (p. 12-14).
public enum ADSPControlCode: UInt8, Sendable, Equatable, Hashable, CaseIterable, CustomStringConvertible {
    /// Probe (when `AckRequest = 1`, descriptor `0xC0`) or Acknowledgment
    /// (when `AckRequest = 0`, descriptor `0x80`) ("Control packets", p. 12-14).
    case probeOrAck = 0
    /// Open Connection Request (`0x81`; p. 12-14, table p. 12-28).
    case openRequest = 1
    /// Open Connection Acknowledgment (`0x82`; p. 12-14, table p. 12-28).
    case openAck = 2
    /// Open Connection Request and Acknowledgment (`0x83`; p. 12-14, table p. 12-28).
    case openRequestAndAck = 3
    /// Open Connection Denial (`0x84`; p. 12-14, table p. 12-28).
    case openDenial = 4
    /// Close Connection Advice (`0x85`; advisory, unacknowledged; p. 12-14, pp. 12-38–12-39).
    case closeAdvice = 5
    /// Forward Reset (`0x86`; p. 12-10, pp. 12-14–12-15).
    case forwardReset = 6
    /// Forward Reset Acknowledgment (`0x87`; p. 12-10, pp. 12-14–12-15).
    case forwardResetAck = 7
    /// Retransmit Advice (`0x88`; pp. 12-14–12-15).
    case retransmitAdvice = 8

    /// Returns `true` for the four open-connection control codes (`1...4`) that carry the
    /// 8-byte open-connection parameter payload (Fig. 12-11, p. 12-29).
    public var isOpenPacket: Bool {
        switch self {
        case .openRequest, .openAck, .openRequestAndAck, .openDenial:
            return true
        case .probeOrAck, .closeAdvice, .forwardReset, .forwardResetAck, .retransmitAdvice:
            return false
        }
    }

    /// Short human-readable name for logging and packet dissection.
    public var description: String {
        switch self {
        case .probeOrAck: "Probe/Ack"
        case .openRequest: "OpenReq"
        case .openAck: "OpenAck"
        case .openRequestAndAck: "OpenReqAck"
        case .openDenial: "OpenDenial"
        case .closeAdvice: "CloseAdvice"
        case .forwardReset: "ForwardReset"
        case .forwardResetAck: "ForwardResetAck"
        case .retransmitAdvice: "RetransmitAdvice"
        }
    }
}

/// 8-bit ADSP descriptor byte at offset 12 of the fixed ADSP header (*Inside AppleTalk,
/// Second Edition*, Ch. 12, "Packet format", pp. 12-12–12-13, Fig. 12-2 p. 12-13).
///
/// Bit layout (MSB = bit 7, LSB = bit 0):
/// - Bit 7 (`0x80`): `Control`
/// - Bit 6 (`0x40`): `AckRequest`
/// - Bit 5 (`0x20`): `EOM`
/// - Bit 4 (`0x10`): `Attention`
/// - Bits 3..0 (`0x0F`): `Control code`
public struct ADSPDescriptor: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// Raw on-the-wire descriptor byte.
    public let rawValue: UInt8

    /// Create a descriptor from its raw wire byte.
    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Bit 7 (`0x80`): `true` for Control packets (internal ADSP, no client data,
    /// consumes 0 sequence numbers); `false` for client Data or Attention data packets
    /// ("Packet format", p. 12-12).
    public var isControl: Bool { (rawValue & ADSPConstants.controlBit) != 0 }

    /// Bit 6 (`0x40`): `true` when requesting an immediate acknowledgment carrying the
    /// remote end's current `RecvSeq` and `RecvWdw` ("Packet format", p. 12-12).
    public var isAckRequest: Bool { (rawValue & ADSPConstants.ackRequestBit) != 0 }

    /// Bit 5 (`0x20`): `true` when marking End-of-Message on a client Data packet
    /// ("ADSP messages", p. 12-9; "Packet format", p. 12-12).
    public var isEOM: Bool { (rawValue & ADSPConstants.eomBit) != 0 }

    /// Bit 4 (`0x10`): `true` for Attention data (`0x50`) and Attention Ack (`0x90`)
    /// packets ("Packet format", p. 12-12; "Attention messages", pp. 12-19–12-20).
    public var isAttention: Bool { (rawValue & ADSPConstants.attentionBit) != 0 }

    /// Raw 4-bit control code field (bits 3..0, mask `0x0F`).
    public var controlCodeRaw: UInt8 { rawValue & ADSPConstants.controlCodeMask }

    /// Typed ``ADSPControlCode`` when `isControl && !isAttention`, or `nil` for data,
    /// attention, or reserved control codes (`9...15`).
    public var controlCode: ADSPControlCode? {
        guard isControl, !isAttention else { return nil }
        return ADSPControlCode(rawValue: controlCodeRaw)
    }

    /// Validates all bit-combination constraints required by *Inside AppleTalk*, Ch. 12
    /// ("Packet format", p. 12-12; "Control packets", p. 12-14).
    public var isValid: Bool {
        // EOM applies only to client Data packets: neither Control (0x80) nor Attention (0x10)
        // may be set alongside EOM (0x20) ("Packet format", p. 12-12).
        if isEOM && (isControl || isAttention) {
            return false
        }
        if isAttention {
            // Attention packets must always have Control code == 0; packets with a nonzero
            // code must be discarded ("Packet format", p. 12-12).
            guard controlCodeRaw == 0 else { return false }
            // Per "Packet format" (p. 12-12):
            // - Attention control/ACK packet: Control=1, AckRequest=0, Attention=1, code=0 (0x90).
            // - Attention data packet: Control=0, AckRequest=1, Attention=1, code=0 (0x50).
            if isControl {
                return !isAckRequest
            } else {
                return isAckRequest
            }
        }
        if isControl {
            // Control codes 0..8 are defined; 9..15 are reserved by Apple and must be rejected
            // ("Control packets", p. 12-14).
            return ADSPControlCode(rawValue: controlCodeRaw) != nil
        } else {
            // Client Data packets carry no control code (valid values: 0x00, 0x20, 0x40, 0x60).
            return controlCodeRaw == 0
        }
    }

    // MARK: Factories

    /// Build a client Data packet descriptor (`0x00`, `0x20`, `0x40`, or `0x60`;
    /// "Packet format", pp. 12-12–12-13).
    public static func data(ackRequest: Bool = false, eom: Bool = false) -> ADSPDescriptor {
        var value: UInt8 = 0
        if ackRequest { value |= ADSPConstants.ackRequestBit }
        if eom { value |= ADSPConstants.eomBit }
        return ADSPDescriptor(rawValue: value)
    }

    /// Build a non-Attention Control packet descriptor (`Control = 1`, `code` in `0...8`;
    /// "Control packets", p. 12-14).
    public static func control(_ code: ADSPControlCode, ackRequest: Bool = false) -> ADSPDescriptor {
        var value = ADSPConstants.controlBit | code.rawValue
        if ackRequest { value |= ADSPConstants.ackRequestBit }
        return ADSPDescriptor(rawValue: value)
    }

    /// Probe packet (`0xC0`: `Control | AckRequest | code 0`; "Control packets", p. 12-14).
    public static let probe = ADSPDescriptor(rawValue: ADSPConstants.controlBit | ADSPConstants.ackRequestBit)

    /// Acknowledgment packet (`0x80`: `Control | code 0`; "Control packets", p. 12-14).
    public static let ack = ADSPDescriptor(rawValue: ADSPConstants.controlBit)

    /// Attention message packet (`0x50`: `AckRequest | Attention`; "Packet format", p. 12-12,
    /// Fig. 12-7 p. 12-20).
    public static let attentionData = ADSPDescriptor(rawValue: ADSPConstants.ackRequestBit | ADSPConstants.attentionBit)

    /// Attention acknowledgment packet (`0x90`: `Control | Attention`; "Packet format", p. 12-12,
    /// "Attention messages", p. 12-22).
    public static let attentionAck = ADSPDescriptor(rawValue: ADSPConstants.controlBit | ADSPConstants.attentionBit)

    /// Human-readable representation including packet kind, flags, and raw hex value.
    public var description: String {
        if isAttention {
            return isControl ? "AttentionAck(0x\(rawValue.hex(2)))" : "Attention(0x\(rawValue.hex(2)))"
        }
        if isControl {
            if let code = controlCode {
                if code == .probeOrAck {
                    return isAckRequest ? "Probe(0x\(rawValue.hex(2)))" : "Ack(0x\(rawValue.hex(2)))"
                }
                return "\(code)(0x\(rawValue.hex(2)))"
            }
            return "InvalidControl(0x\(rawValue.hex(2)))"
        }
        var flags: [String] = []
        if isAckRequest { flags.append("AckReq") }
        if isEOM { flags.append("EOM") }
        let suffix = flags.isEmpty ? "" : "[\(flags.joined(separator: ","))]"
        return "Data\(suffix)(0x\(rawValue.hex(2)))"
    }
}

// MARK: - Packet Structures

/// 13-byte fixed ADSP header common to all ADSP packets (*Inside AppleTalk, Second Edition*,
/// Ch. 12, "Packet format", pp. 12-12–12-13, Fig. 12-2 p. 12-13; Fig. 12-7 p. 12-20).
public struct ADSPHeader: Equatable, Sendable {
    /// Bytes `0..1`: Sender's connection identifier (`0` only on Open Connection Denial;
    /// "Connection identifiers", p. 12-6; table p. 12-28).
    public var sourceConnID: UInt16

    /// Bytes `2..5`: `PktFirstByteSeq` on Data/Control packets (sequence number of the first
    /// byte in this packet or next byte to send; p. 12-10), or `PktAttnSendSeq` on Attention
    /// packets (Fig. 12-7, p. 12-20).
    public var firstByteSeq: UInt32

    /// Bytes `6..9`: `PktNextRecvSeq` on Data/Control packets (sender's current `RecvSeq`,
    /// implicitly acknowledging all prior bytes; p. 12-10), or `PktAttnRecvSeq` on Attention
    /// packets (Fig. 12-7, p. 12-20).
    public var nextRecvSeq: UInt32

    /// Bytes `10..11`: `PktRecvWdw` on Data/Control packets (free space in sender's receive
    /// buffer, `0...65535`; p. 12-9), or `PktAttnRecvWdw` (always `0`; p. 12-21) on Attention
    /// packets.
    public var recvWindow: UInt16

    /// Byte `12`: ADSP packet descriptor (Fig. 12-2, p. 12-13).
    public var descriptor: ADSPDescriptor

    /// Initialize an ADSP header with all five fixed fields.
    public init(
        sourceConnID: UInt16,
        firstByteSeq: UInt32,
        nextRecvSeq: UInt32,
        recvWindow: UInt16,
        descriptor: ADSPDescriptor
    ) {
        self.sourceConnID = sourceConnID
        self.firstByteSeq = firstByteSeq
        self.nextRecvSeq = nextRecvSeq
        self.recvWindow = recvWindow
        self.descriptor = descriptor
    }
}

/// 8-byte open-connection parameter payload appended to Open Connection Control packets
/// (codes `1...4`: `0x81`, `0x82`, `0x83`, `0x84`) per *Inside AppleTalk, Second Edition*,
/// Ch. 12 ("Open-connection Control packet format", pp. 12-27–12-29, Fig. 12-11 p. 12-29).
public struct ADSPOpenParameters: Equatable, Sendable {
    /// Bytes `13..14`: ADSP version stamp (`0x0100` for ADSP 1.0; p. 12-28).
    public var version: UInt16

    /// Bytes `15..16`: Remote end's connection ID (`0` in an initial Open Request when
    /// remote ConnID is unknown; peer's `Source ConnID` in Open Ack, Open Request+Ack,
    /// and Open Denial; table p. 12-28).
    public var destinationConnID: UInt16

    /// Bytes `17..20`: Sender's initial/current `AttnRecvSeq` (next attention sequence
    /// number expected from the peer; pp. 12-23, 12-28).
    public var attnRecvSeq: UInt32

    /// Initialize open-connection parameters.
    public init(
        version: UInt16 = ADSPConstants.protocolVersion,
        destinationConnID: UInt16 = 0,
        attnRecvSeq: UInt32 = 0
    ) {
        self.version = version
        self.destinationConnID = destinationConnID
        self.attnRecvSeq = attnRecvSeq
    }
}

/// Out-of-band ADSP Attention message carried by an Attention Data packet (`0x50`) per
/// *Inside AppleTalk, Second Edition*, Ch. 12 ("Attention messages", pp. 12-19–12-20,
/// Fig. 12-7 p. 12-20).
public struct ADSPAttentionMessage: Equatable, Sendable {
    /// Bytes `13..14`: Big-endian 16-bit attention code (`0x0000...0xEFFF` for client use;
    /// `0xF000...0xFFFF` reserved by Apple; p. 12-19).
    public var code: UInt16

    /// Bytes `15..`: Optional client attention data (`0...570` bytes; p. 12-19, Fig. 12-7 p. 12-20).
    public var data: Data

    /// Initialize an ADSP Attention message.
    public init(code: UInt16, data: Data = Data()) {
        self.code = code
        self.data = data
    }
}

/// Complete decoded ADSP packet consisting of the 13-byte ``ADSPHeader`` and its
/// descriptor-matched ``Body`` (*Inside AppleTalk, Second Edition*, Ch. 12,
/// Figs. 12-2, 12-7, 12-11).
public struct ADSPPacket: Equatable, Sendable {
    /// Payload variant corresponding to ``ADSPHeader/descriptor``.
    public enum Body: Equatable, Sendable {
        /// Client data stream payload (`0...572` bytes; Fig. 12-2, p. 12-13).
        case data(Data)
        /// 8-byte open-connection parameter block for control codes `1...4` (Fig. 12-11, p. 12-29).
        case open(ADSPOpenParameters)
        /// Header-only control packet (codes `0`, `5`, `6`, `7`, `8`; p. 12-14).
        case control
        /// Client Attention message (`0x50`: 2-byte `AttnCode` + `0...570` bytes `AttnData`;
        /// Fig. 12-7, p. 12-20).
        case attention(ADSPAttentionMessage)
        /// Header-only Attention acknowledgment (`0x90`; p. 12-12, p. 12-22).
        case attentionAck
    }

    /// Fixed 13-byte ADSP packet header.
    public var header: ADSPHeader
    /// Strongly-typed packet payload.
    public var body: Body

    /// Initialize an ADSP packet from its header and body.
    public init(header: ADSPHeader, body: Body) {
        self.header = header
        self.body = body
    }

    // MARK: Convenience Builders

    /// Build a client Data packet (`0...572` bytes, optional `AckRequest` and `EOM`;
    /// "Packet format", pp. 12-12–12-13, Fig. 12-2 p. 12-13).
    public static func data(
        sourceConnID: UInt16,
        firstByteSeq: UInt32,
        nextRecvSeq: UInt32,
        recvWindow: UInt16,
        payload: Data,
        ackRequest: Bool = false,
        eom: Bool = false
    ) -> ADSPPacket {
        ADSPPacket(
            header: ADSPHeader(
                sourceConnID: sourceConnID,
                firstByteSeq: firstByteSeq,
                nextRecvSeq: nextRecvSeq,
                recvWindow: recvWindow,
                descriptor: .data(ackRequest: ackRequest, eom: eom)
            ),
            body: .data(payload)
        )
    }

    /// Build an Open Connection control packet (`0x81`, `0x82`, `0x83`, or `0x84`;
    /// "Open-connection Control packet format", pp. 12-27–12-29, Fig. 12-11 p. 12-29).
    public static func open(
        code: ADSPControlCode,
        sourceConnID: UInt16,
        firstByteSeq: UInt32,
        nextRecvSeq: UInt32,
        recvWindow: UInt16,
        parameters: ADSPOpenParameters
    ) -> ADSPPacket {
        ADSPPacket(
            header: ADSPHeader(
                sourceConnID: sourceConnID,
                firstByteSeq: firstByteSeq,
                nextRecvSeq: nextRecvSeq,
                recvWindow: recvWindow,
                descriptor: .control(code, ackRequest: false)
            ),
            body: .open(parameters)
        )
    }

    /// Build an Open Connection Denial packet (`0x84`) with `Source ConnID = 0` and
    /// `Destination ConnID = destinationConnID` (Fig. 12-10 p. 12-27, table p. 12-28).
    public static func openDenial(destinationConnID: UInt16, version: UInt16 = ADSPConstants.protocolVersion) -> ADSPPacket {
        ADSPPacket.open(
            code: .openDenial,
            sourceConnID: ADSPConstants.unknownConnID,
            firstByteSeq: 0,
            nextRecvSeq: 0,
            recvWindow: 0,
            parameters: ADSPOpenParameters(version: version, destinationConnID: destinationConnID, attnRecvSeq: 0)
        )
    }

    /// Build a header-only Control packet (`Probe`, `Ack`, `CloseAdvice`, `ForwardReset`,
    /// `ForwardResetAck`, or `RetransmitAdvice`; "Control packets", pp. 12-14–12-15).
    public static func control(
        _ code: ADSPControlCode,
        sourceConnID: UInt16,
        firstByteSeq: UInt32,
        nextRecvSeq: UInt32,
        recvWindow: UInt16,
        ackRequest: Bool = false
    ) -> ADSPPacket {
        ADSPPacket(
            header: ADSPHeader(
                sourceConnID: sourceConnID,
                firstByteSeq: firstByteSeq,
                nextRecvSeq: nextRecvSeq,
                recvWindow: recvWindow,
                descriptor: .control(code, ackRequest: ackRequest)
            ),
            body: .control
        )
    }

    /// Build an Attention Data packet (`0x50`) with `PktAttnRecvWdw = 0`
    /// ("Attention messages", pp. 12-19–12-21, Fig. 12-7 p. 12-20).
    public static func attention(
        sourceConnID: UInt16,
        attnSendSeq: UInt32,
        attnRecvSeq: UInt32,
        message: ADSPAttentionMessage
    ) -> ADSPPacket {
        ADSPPacket(
            header: ADSPHeader(
                sourceConnID: sourceConnID,
                firstByteSeq: attnSendSeq,
                nextRecvSeq: attnRecvSeq,
                recvWindow: 0,
                descriptor: .attentionData
            ),
            body: .attention(message)
        )
    }

    /// Build an Attention Acknowledgment packet (`0x90`) with `PktAttnRecvWdw = 0`
    /// ("Packet format", p. 12-12; "Attention messages", pp. 12-21–12-22).
    public static func attentionAck(
        sourceConnID: UInt16,
        attnSendSeq: UInt32,
        attnRecvSeq: UInt32
    ) -> ADSPPacket {
        ADSPPacket(
            header: ADSPHeader(
                sourceConnID: sourceConnID,
                firstByteSeq: attnSendSeq,
                nextRecvSeq: attnRecvSeq,
                recvWindow: 0,
                descriptor: .attentionAck
            ),
            body: .attentionAck
        )
    }
}

// MARK: - Wire Codec

/// Errors thrown while encoding or decoding ADSP packets on the wire.
public enum ADSPWireError: Error, Sendable, Equatable, CustomStringConvertible {
    /// DDP payload has fewer than ``ADSPConstants/headerSize`` (13) bytes.
    case truncatedHeader(Int)
    /// Descriptor byte violates Chapter 12 bit-combination or control-code rules (pp. 12-12, 12-14).
    case invalidDescriptor(UInt8)
    /// Payload byte count does not match the packet type's required size.
    case invalidPayloadLength(expected: String, actual: Int)
    /// ``ADSPPacket/body`` does not match ``ADSPHeader/descriptor`` during encoding.
    case bodyDescriptorMismatch
    /// Data or Attention payload exceeds the Chapter 12 maximum (572 data / 570 attention data).
    case payloadTooLarge(Int)
    /// Outbound Attention code falls in Apple's reserved range `0xF000...0xFFFF` (p. 12-19).
    case reservedAttentionCode(UInt16)
    /// Inbound Attention (`0x50`) or Attention Ack (`0x90`) packet had non-zero `PktAttnRecvWdw`
    /// (*Inside AppleTalk, 2nd Ed.* Ch. 12 Fig. 12-7 p. 12-20, p. 12-21; System 7.6.1 `.DSP`
    /// `DRVR:126` `FUN_0000185a`; Open Transport 1.1.2 `OTLib$adsp` `CD30:30` `FUN_10002c4c`).
    case nonZeroAttentionRecvWindow(UInt16)

    public var description: String {
        switch self {
        case .truncatedHeader(let count):
            "ADSP packet truncated: need at least \(ADSPConstants.headerSize) bytes, got \(count)"
        case .invalidDescriptor(let raw):
            "Invalid ADSP descriptor byte: 0x\(raw.hex(2))"
        case .invalidPayloadLength(let expected, let actual):
            "Invalid ADSP payload length: expected \(expected), got \(actual)"
        case .bodyDescriptorMismatch:
            "ADSP packet body does not match header descriptor"
        case .payloadTooLarge(let count):
            "ADSP payload too large: \(count) bytes"
        case .reservedAttentionCode(let code):
            "Reserved ADSP attention code: 0x\(code.hex(4)) (valid range 0x0000...0xEFFF)"
        case .nonZeroAttentionRecvWindow(let wdw):
            "Invalid ADSP Attention PktAttnRecvWdw: 0x\(wdw.hex(4)) (must be 0)"
        }
    }
}

#if !os(WASI)
extension ADSPWireError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

/// Stateless, slice-safe wire encoder and decoder for ADSP packets (DDP type 7) per
/// *Inside AppleTalk, Second Edition*, Chapter 12 ("Packet format", pp. 12-12–12-13,
/// Fig. 12-2; "Attention messages", Fig. 12-7 p. 12-20; "Open-connection Control
/// packet format", Fig. 12-11 p. 12-29).
public enum ADSPWire {
    /// Encode an ``ADSPPacket`` into raw DDP payload bytes.
    ///
    /// Enforces all Chapter 12 wire invariants before writing:
    /// - Valid descriptor bits and control code (`0...8`; pp. 12-12, 12-14)
    /// - Data payload `<= 572` bytes (p. 12-12)
    /// - Attention code `<= 0xEFFF`, attention data `<= 570` bytes, and `PktAttnRecvWdw = 0`
    ///   (pp. 12-19–12-21)
    public static func encode(_ packet: ADSPPacket) throws -> Data {
        let header = packet.header
        let desc = header.descriptor
        guard desc.isValid else {
            throw ADSPWireError.invalidDescriptor(desc.rawValue)
        }

        // Verify body matches descriptor and enforce Chapter 12 length / code bounds.
        var totalSize = ADSPConstants.headerSize
        var recvWindowToWrite = header.recvWindow

        switch packet.body {
        case .data(let payload):
            guard !desc.isControl, !desc.isAttention else {
                throw ADSPWireError.bodyDescriptorMismatch
            }
            guard payload.count <= ADSPConstants.maxDataPayloadSize else {
                throw ADSPWireError.payloadTooLarge(payload.count)
            }
            totalSize += payload.count

        case .open:
            guard let code = desc.controlCode, code.isOpenPacket else {
                throw ADSPWireError.bodyDescriptorMismatch
            }
            totalSize += ADSPConstants.openPayloadSize

        case .control:
            guard let code = desc.controlCode, !code.isOpenPacket else {
                throw ADSPWireError.bodyDescriptorMismatch
            }

        case .attention(let msg):
            guard desc == .attentionData else {
                throw ADSPWireError.bodyDescriptorMismatch
            }
            // Client attention codes must lie in 0x0000...0xEFFF (p. 12-19).
            guard msg.code <= ADSPConstants.maxAttentionCode else {
                throw ADSPWireError.reservedAttentionCode(msg.code)
            }
            guard msg.data.count <= ADSPConstants.maxAttentionDataSize else {
                throw ADSPWireError.payloadTooLarge(msg.data.count)
            }
            // PktAttnRecvWdw is unused and must always be transmitted as 0 (Fig. 12-7 p. 12-20, p. 12-21).
            recvWindowToWrite = 0
            totalSize += ADSPConstants.attentionCodeSize + msg.data.count

        case .attentionAck:
            guard desc == .attentionAck else {
                throw ADSPWireError.bodyDescriptorMismatch
            }
            // PktAttnRecvWdw must always be 0 on Attention control/ACK packets (p. 12-21).
            recvWindowToWrite = 0
        }

        var out = Data()
        out.reserveCapacity(totalSize)
        // 13-byte fixed ADSP header in big-endian byte order (Fig. 12-2, p. 12-13):
        // [0..1] Source ConnID, [2..5] PktFirstByteSeq / PktAttnSendSeq,
        // [6..9] PktNextRecvSeq / PktAttnRecvSeq, [10..11] PktRecvWdw / 0, [12] Descriptor.
        appendUInt16BE(&out, header.sourceConnID)
        appendUInt32BE(&out, header.firstByteSeq)
        appendUInt32BE(&out, header.nextRecvSeq)
        appendUInt16BE(&out, recvWindowToWrite)
        out.append(desc.rawValue)

        switch packet.body {
        case .data(let payload):
            out.append(payload)
        case .open(let params):
            // 8-byte open-connection parameter block (Fig. 12-11, p. 12-29):
            // [13..14] ADSP version, [15..16] Destination ConnID, [17..20] PktAttnRecvSeq.
            appendUInt16BE(&out, params.version)
            appendUInt16BE(&out, params.destinationConnID)
            appendUInt32BE(&out, params.attnRecvSeq)
        case .control, .attentionAck:
            break
        case .attention(let msg):
            // Attention payload (Fig. 12-7, p. 12-20): [13..14] AttnCode, [15..] AttnData.
            appendUInt16BE(&out, msg.code)
            out.append(msg.data)
        }

        return out
    }

    /// Decode an ``ADSPPacket`` from raw DDP payload bytes (handles non-zero `Data` slice
    /// indices safely).
    ///
    /// Note: On Attention Data packets (`0x50`), `decode` preserves any 16-bit `AttnCode`
    /// (including Apple-reserved `0xF000...0xFFFF`) so packet sniffers such as
    /// ``AppleTalkPacketDecoder`` can still dissect and flag reserved codes on the wire.
    public static func decode(_ data: Data) throws -> ADSPPacket {
        guard data.count >= ADSPConstants.headerSize else {
            throw ADSPWireError.truncatedHeader(data.count)
        }
        // Index relative to `data.startIndex` so arbitrary `Data` slices decode safely.
        let s = data.startIndex
        let sourceConnID = readUInt16BE(data, at: s)           // Bytes 0..1 (Fig. 12-2)
        let firstByteSeq = readUInt32BE(data, at: s + 2)       // Bytes 2..5
        let nextRecvSeq = readUInt32BE(data, at: s + 6)        // Bytes 6..9
        let recvWindow = readUInt16BE(data, at: s + 10)        // Bytes 10..11
        let descriptor = ADSPDescriptor(rawValue: data[s + 12]) // Byte 12

        guard descriptor.isValid else {
            throw ADSPWireError.invalidDescriptor(descriptor.rawValue)
        }

        let header = ADSPHeader(
            sourceConnID: sourceConnID,
            firstByteSeq: firstByteSeq,
            nextRecvSeq: nextRecvSeq,
            recvWindow: recvWindow,
            descriptor: descriptor
        )

        let bodyStart = s + ADSPConstants.headerSize
        let bodyCount = data.count - ADSPConstants.headerSize

        if descriptor.isAttention {
            // Classic .DSP (DRVR:126, FUN_0000185a) & Open Transport 1.1.2 OTLib$adsp
            // (CD30:30, FUN_10002c4c) both reject inbound Attention (0x50) and AttentionAck (0x90)
            // packets if PktAttnRecvWdw != 0 (Inside AppleTalk Ch. 12 Fig. 12-7 p. 12-20, p. 12-21).
            guard recvWindow == 0 else {
                throw ADSPWireError.nonZeroAttentionRecvWindow(recvWindow)
            }
            if descriptor.isControl {
                // Attention Ack (0x90) is header-only (13 bytes; p. 12-12, p. 12-22).
                guard bodyCount == 0 else {
                    throw ADSPWireError.invalidPayloadLength(expected: "0", actual: bodyCount)
                }
                return ADSPPacket(header: header, body: .attentionAck)
            } else {
                // Attention Data (0x50): 2-byte AttnCode + 0..570 bytes AttnData (Fig. 12-7, p. 12-20).
                guard bodyCount >= ADSPConstants.attentionCodeSize else {
                    throw ADSPWireError.invalidPayloadLength(expected: "2...\(ADSPConstants.maxDataPayloadSize)", actual: bodyCount)
                }
                guard bodyCount <= ADSPConstants.maxDataPayloadSize else {
                    throw ADSPWireError.payloadTooLarge(bodyCount)
                }
                let code = readUInt16BE(data, at: bodyStart)
                let attnData = bodyCount > ADSPConstants.attentionCodeSize
                    ? Data(data[(bodyStart + ADSPConstants.attentionCodeSize)..<data.endIndex])
                    : Data()
                return ADSPPacket(header: header, body: .attention(ADSPAttentionMessage(code: code, data: attnData)))
            }
        }

        if let code = descriptor.controlCode {
            if code.isOpenPacket {
                // Open Connection packets (codes 1..4) carry an exact 8-byte parameter block (Fig. 12-11, p. 12-29).
                guard bodyCount == ADSPConstants.openPayloadSize else {
                    throw ADSPWireError.invalidPayloadLength(expected: "\(ADSPConstants.openPayloadSize)", actual: bodyCount)
                }
                let version = readUInt16BE(data, at: bodyStart)          // Bytes 13..14
                let dstConnID = readUInt16BE(data, at: bodyStart + 2)    // Bytes 15..16
                let attnRecvSeq = readUInt32BE(data, at: bodyStart + 4)  // Bytes 17..20
                return ADSPPacket(
                    header: header,
                    body: .open(ADSPOpenParameters(version: version, destinationConnID: dstConnID, attnRecvSeq: attnRecvSeq))
                )
            } else {
                // Non-open Control packets (codes 0, 5, 6, 7, 8) carry no payload bytes (p. 12-14).
                guard bodyCount == 0 else {
                    throw ADSPWireError.invalidPayloadLength(expected: "0", actual: bodyCount)
                }
                return ADSPPacket(header: header, body: .control)
            }
        }

        // Client Data packet: 0..572 payload bytes (p. 12-12, Fig. 12-2 p. 12-13).
        guard bodyCount <= ADSPConstants.maxDataPayloadSize else {
            throw ADSPWireError.payloadTooLarge(bodyCount)
        }
        let payload = bodyCount > 0 ? Data(data[bodyStart..<data.endIndex]) : Data()
        return ADSPPacket(header: header, body: .data(payload))
    }

    // MARK: Binary Helpers

    @inline(__always)
    private static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    @inline(__always)
    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(truncatingIfNeeded: value >> 24))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    @inline(__always)
    private static func readUInt16BE(_ data: Data, at index: Data.Index) -> UInt16 {
        (UInt16(data[index]) << 8) | UInt16(data[index + 1])
    }

    @inline(__always)
    private static func readUInt32BE(_ data: Data, at index: Data.Index) -> UInt32 {
        (UInt32(data[index]) << 24)
            | (UInt32(data[index + 1]) << 16)
            | (UInt32(data[index + 2]) << 8)
            | UInt32(data[index + 3])
    }
}
