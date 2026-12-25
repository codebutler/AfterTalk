// ADSPWire.swift
// AppleTalkCore
//
// Wire-format codec, descriptor validation, and 32-bit modular sequence
// arithmetic for the AppleTalk Data Stream Protocol (ADSP, DDP type 7) per
// Inside AppleTalk, Second Edition, Chapter 12.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

// MARK: - Protocol Constants

/// Constants defined by Inside AppleTalk, Second Edition, Chapter 12 (ADSP).
public enum ADSPConstants {
    /// DDP protocol type for ADSP (p. 12-12, Fig. 12-2).
    public static let ddpType: UInt8 = DDPConstants.protocolADSP // 0x07

    /// Fixed size of the ADSP header in bytes (p. 12-12).
    public static let headerSize = 13

    /// Size of the open-connection parameter payload following the header (Fig. 12-11).
    public static let openPayloadSize = 8

    /// Total size of an open-connection control packet (`13 + 8 = 21` bytes).
    public static let openPacketSize = headerSize + openPayloadSize

    /// Maximum client data payload bytes in a single ADSP data packet (p. 12-12).
    public static let maxDataPayloadSize = 572

    /// Size of the big-endian 16-bit attention code preceding attention data (Fig. 12-7).
    public static let attentionCodeSize = 2

    /// Maximum client data bytes in a single ADSP attention packet (`572 - 2 = 570`, p. 12-19).
    public static let maxAttentionDataSize = 570

    /// Maximum valid client attention code (`0x0000...0xEFFF`; `0xF000...0xFFFF` reserved by Apple).
    public static let maxAttentionCode: UInt16 = 0xEFFF

    /// ADSP protocol version 1.0 (`0x0100`, p. 12-28).
    public static let protocolVersion: UInt16 = 0x0100

    /// Reserved connection ID meaning "unknown" (p. 12-6).
    public static let unknownConnID: UInt16 = 0

    // Descriptor byte bit masks (Inside AppleTalk Fig. 12-2, p. 12-13):
    //   Bit 7 (0x80): Control
    //   Bit 6 (0x40): AckRequest
    //   Bit 5 (0x20): EOM
    //   Bit 4 (0x10): Attention
    //   Bits 3..0 (0x0F): Control code
    public static let controlBit: UInt8 = 0x80
    public static let ackRequestBit: UInt8 = 0x40
    public static let eomBit: UInt8 = 0x20
    public static let attentionBit: UInt8 = 0x10
    public static let controlCodeMask: UInt8 = 0x0F
}

// MARK: - 32-Bit Modular Sequence Arithmetic

/// 32-bit unsigned modular sequence number comparison helpers per Inside AppleTalk Ch. 12.
///
/// Sequence numbers wrap from `0xFFFFFFFF` to `0x00000000`. Because ADSP's
/// maximum window is `0xFFFF` (`65535 << 2^31`), signed 32-bit subtraction
/// unambiguously orders any two sequence numbers within a live window.
public enum ADSPSequence {
    /// Returns `true` if `a` strictly precedes `b` in modulo-`2^32` space.
    @inline(__always)
    public static func lessThan(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) < 0
    }

    /// Returns `true` if `a` precedes or equals `b` in modulo-`2^32` space.
    @inline(__always)
    public static func lessThanOrEqual(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) <= 0
    }

    /// Returns `true` if `a` strictly follows `b` in modulo-`2^32` space.
    @inline(__always)
    public static func greaterThan(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) > 0
    }

    /// Returns `true` if `a` follows or equals `b` in modulo-`2^32` space.
    @inline(__always)
    public static func greaterThanOrEqual(_ a: UInt32, _ b: UInt32) -> Bool {
        Int32(bitPattern: a &- b) >= 0
    }

    /// Signed modular distance `b - a` (`> 0` when `b` is ahead of `a`).
    @inline(__always)
    public static func distance(from a: UInt32, to b: UInt32) -> Int32 {
        Int32(bitPattern: b &- a)
    }

    /// Returns `true` if `value` lies within the closed modular interval `[lower, upper]`
    /// (requires `lower <= upper` in modulo-`2^32` order).
    @inline(__always)
    public static func inClosedRange(_ value: UInt32, from lower: UInt32, to upper: UInt32) -> Bool {
        guard lessThanOrEqual(lower, upper) else { return false }
        return (value &- lower) <= (upper &- lower)
    }
}

// MARK: - Control Codes & Descriptor

/// ADSP control packet codes (bits 3..0 of descriptor when `Control = 1, Attention = 0`, p. 12-14).
public enum ADSPControlCode: UInt8, Sendable, Equatable, Hashable, CaseIterable, CustomStringConvertible {
    /// Probe (when `AckRequest = 1`, `0xC0`) or Acknowledgment (when `AckRequest = 0`, `0x80`).
    case probeOrAck = 0
    /// Open Connection Request (`0x81`).
    case openRequest = 1
    /// Open Connection Acknowledgment (`0x82`).
    case openAck = 2
    /// Open Connection Request and Acknowledgment (`0x83`).
    case openRequestAndAck = 3
    /// Open Connection Denial (`0x84`).
    case openDenial = 4
    /// Close Connection Advice (`0x85`).
    case closeAdvice = 5
    /// Forward Reset (`0x86`).
    case forwardReset = 6
    /// Forward Reset Acknowledgment (`0x87`).
    case forwardResetAck = 7
    /// Retransmit Advice (`0x88`).
    case retransmitAdvice = 8

    /// Whether this control code carries the 8-byte open-connection parameter payload.
    public var isOpenPacket: Bool {
        switch self {
        case .openRequest, .openAck, .openRequestAndAck, .openDenial:
            return true
        case .probeOrAck, .closeAdvice, .forwardReset, .forwardResetAck, .retransmitAdvice:
            return false
        }
    }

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

/// ADSP packet descriptor byte (byte 12 of the 13-byte header, Fig. 12-2).
public struct ADSPDescriptor: Equatable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Bit 7 (`0x80`): `true` for control packets, `false` for client data / attention data.
    public var isControl: Bool { (rawValue & ADSPConstants.controlBit) != 0 }

    /// Bit 6 (`0x40`): receiver must immediately reply with an acknowledgment.
    public var isAckRequest: Bool { (rawValue & ADSPConstants.ackRequestBit) != 0 }

    /// Bit 5 (`0x20`): End-of-Message marker (valid ONLY on client data packets).
    public var isEOM: Bool { (rawValue & ADSPConstants.eomBit) != 0 }

    /// Bit 4 (`0x10`): Attention packet (data when `isControl == false`, ack when `isControl == true`).
    public var isAttention: Bool { (rawValue & ADSPConstants.attentionBit) != 0 }

    /// Raw 4-bit control code field (bits 3..0).
    public var controlCodeRaw: UInt8 { rawValue & ADSPConstants.controlCodeMask }

    /// Typed control code when `isControl && !isAttention`.
    public var controlCode: ADSPControlCode? {
        guard isControl, !isAttention else { return nil }
        return ADSPControlCode(rawValue: controlCodeRaw)
    }

    /// Whether this descriptor obeys all bit-combination rules in Inside AppleTalk Ch. 12 pp. 12-12 – 12-14.
    public var isValid: Bool {
        // EOM is valid only on non-control, non-attention data packets (p. 12-12).
        if isEOM && (isControl || isAttention) {
            return false
        }
        if isAttention {
            // Control code must be 0 on all attention packets (p. 12-12).
            guard controlCodeRaw == 0 else { return false }
            // AckRequest must be 0 on Attention Ack (0x90) and 1 on Attention Data (0x50) (p. 12-12).
            if isControl {
                return !isAckRequest
            } else {
                return isAckRequest
            }
        }
        if isControl {
            // Control codes 9..15 are reserved and must be rejected (p. 12-14).
            return ADSPControlCode(rawValue: controlCodeRaw) != nil
        } else {
            // Data packets must have control code 0.
            return controlCodeRaw == 0
        }
    }

    // MARK: Factories

    public static func data(ackRequest: Bool = false, eom: Bool = false) -> ADSPDescriptor {
        var value: UInt8 = 0
        if ackRequest { value |= ADSPConstants.ackRequestBit }
        if eom { value |= ADSPConstants.eomBit }
        return ADSPDescriptor(rawValue: value)
    }

    public static func control(_ code: ADSPControlCode, ackRequest: Bool = false) -> ADSPDescriptor {
        var value = ADSPConstants.controlBit | code.rawValue
        if ackRequest { value |= ADSPConstants.ackRequestBit }
        return ADSPDescriptor(rawValue: value)
    }

    /// Probe packet (`0xC0`: Control | AckRequest | code 0).
    public static let probe = ADSPDescriptor(rawValue: ADSPConstants.controlBit | ADSPConstants.ackRequestBit)

    /// Acknowledgment packet (`0x80`: Control | code 0).
    public static let ack = ADSPDescriptor(rawValue: ADSPConstants.controlBit)

    /// Attention message packet (`0x50`: AckRequest | Attention).
    public static let attentionData = ADSPDescriptor(rawValue: ADSPConstants.ackRequestBit | ADSPConstants.attentionBit)

    /// Attention acknowledgment packet (`0x90`: Control | Attention).
    public static let attentionAck = ADSPDescriptor(rawValue: ADSPConstants.controlBit | ADSPConstants.attentionBit)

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

/// 13-byte fixed ADSP header (Inside AppleTalk Fig. 12-2 & Fig. 12-7).
public struct ADSPHeader: Equatable, Sendable {
    public var sourceConnID: UInt16
    /// `PktFirstByteSeq` for data/control packets; `PktAttnSendSeq` for attention packets.
    public var firstByteSeq: UInt32
    /// `PktNextRecvSeq` for data/control packets; `PktAttnRecvSeq` for attention packets.
    public var nextRecvSeq: UInt32
    /// `PktRecvWdw` for data/control packets; `0` (`PktAttnRecvWdw`) for attention packets.
    public var recvWindow: UInt16
    public var descriptor: ADSPDescriptor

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

/// 8-byte open-connection parameter payload (Inside AppleTalk Fig. 12-11, p. 12-29).
public struct ADSPOpenParameters: Equatable, Sendable {
    public var version: UInt16
    public var destinationConnID: UInt16
    public var attnRecvSeq: UInt32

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

/// Out-of-band ADSP attention message (2-byte big-endian code + 0..570 bytes of data).
public struct ADSPAttentionMessage: Equatable, Sendable {
    /// Client attention code (`0x0000...0xEFFF`; `0xF000...0xFFFF` reserved by Apple).
    public var code: UInt16
    /// Optional client attention data (`0...570` bytes).
    public var data: Data

    public init(code: UInt16, data: Data = Data()) {
        self.code = code
        self.data = data
    }
}

/// Decoded ADSP packet (header + strongly-typed body).
public struct ADSPPacket: Equatable, Sendable {
    public enum Body: Equatable, Sendable {
        /// Client data stream payload (`0...572` bytes).
        case data(Data)
        /// Open-connection parameters (`OpenReq`, `OpenAck`, `OpenReqAck`, `OpenDenial`).
        case open(ADSPOpenParameters)
        /// Header-only control packet (`Probe`, `Ack`, `CloseAdvice`, `ForwardReset`, `ForwardResetAck`, `RetransmitAdvice`).
        case control
        /// Client attention message (`0x50`).
        case attention(ADSPAttentionMessage)
        /// Attention acknowledgment (`0x90`, header-only).
        case attentionAck
    }

    public var header: ADSPHeader
    public var body: Body

    public init(header: ADSPHeader, body: Body) {
        self.header = header
        self.body = body
    }

    // MARK: Convenience Builders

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

/// Errors thrown while encoding or decoding ADSP wire packets.
public enum ADSPWireError: Error, Sendable, Equatable, CustomStringConvertible {
    case truncatedHeader(Int)
    case invalidDescriptor(UInt8)
    case invalidPayloadLength(expected: String, actual: Int)
    case bodyDescriptorMismatch
    case payloadTooLarge(Int)
    case reservedAttentionCode(UInt16)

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
        }
    }
}

#if !os(WASI)
extension ADSPWireError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

/// Stateless ADSP wire encoder and decoder (slice-safe on `Data`).
public enum ADSPWire {
    /// Encode an `ADSPPacket` into DDP payload bytes.
    public static func encode(_ packet: ADSPPacket) throws -> Data {
        let header = packet.header
        let desc = header.descriptor
        guard desc.isValid else {
            throw ADSPWireError.invalidDescriptor(desc.rawValue)
        }

        // Verify body matches descriptor and enforce length / code bounds.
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

        case .open(let params):
            guard let code = desc.controlCode, code.isOpenPacket else {
                throw ADSPWireError.bodyDescriptorMismatch
            }
            _ = params
            totalSize += ADSPConstants.openPayloadSize

        case .control:
            guard let code = desc.controlCode, !code.isOpenPacket else {
                throw ADSPWireError.bodyDescriptorMismatch
            }

        case .attention(let msg):
            guard desc == .attentionData else {
                throw ADSPWireError.bodyDescriptorMismatch
            }
            guard msg.code <= ADSPConstants.maxAttentionCode else {
                throw ADSPWireError.reservedAttentionCode(msg.code)
            }
            guard msg.data.count <= ADSPConstants.maxAttentionDataSize else {
                throw ADSPWireError.payloadTooLarge(msg.data.count)
            }
            recvWindowToWrite = 0
            totalSize += ADSPConstants.attentionCodeSize + msg.data.count

        case .attentionAck:
            guard desc == .attentionAck else {
                throw ADSPWireError.bodyDescriptorMismatch
            }
            recvWindowToWrite = 0
        }

        var out = Data()
        out.reserveCapacity(totalSize)
        appendUInt16BE(&out, header.sourceConnID)
        appendUInt32BE(&out, header.firstByteSeq)
        appendUInt32BE(&out, header.nextRecvSeq)
        appendUInt16BE(&out, recvWindowToWrite)
        out.append(desc.rawValue)

        switch packet.body {
        case .data(let payload):
            out.append(payload)
        case .open(let params):
            appendUInt16BE(&out, params.version)
            appendUInt16BE(&out, params.destinationConnID)
            appendUInt32BE(&out, params.attnRecvSeq)
        case .control, .attentionAck:
            break
        case .attention(let msg):
            appendUInt16BE(&out, msg.code)
            out.append(msg.data)
        }

        return out
    }

    /// Decode an ADSP packet from DDP payload bytes (handles `Data` slices safely).
    public static func decode(_ data: Data) throws -> ADSPPacket {
        guard data.count >= ADSPConstants.headerSize else {
            throw ADSPWireError.truncatedHeader(data.count)
        }
        let s = data.startIndex
        let sourceConnID = readUInt16BE(data, at: s)
        let firstByteSeq = readUInt32BE(data, at: s + 2)
        let nextRecvSeq = readUInt32BE(data, at: s + 6)
        let recvWindow = readUInt16BE(data, at: s + 10)
        let descriptor = ADSPDescriptor(rawValue: data[s + 12])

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
            if descriptor.isControl {
                guard bodyCount == 0 else {
                    throw ADSPWireError.invalidPayloadLength(expected: "0", actual: bodyCount)
                }
                return ADSPPacket(header: header, body: .attentionAck)
            } else {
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
                guard bodyCount == ADSPConstants.openPayloadSize else {
                    throw ADSPWireError.invalidPayloadLength(expected: "\(ADSPConstants.openPayloadSize)", actual: bodyCount)
                }
                let version = readUInt16BE(data, at: bodyStart)
                let dstConnID = readUInt16BE(data, at: bodyStart + 2)
                let attnRecvSeq = readUInt32BE(data, at: bodyStart + 4)
                return ADSPPacket(
                    header: header,
                    body: .open(ADSPOpenParameters(version: version, destinationConnID: dstConnID, attnRecvSeq: attnRecvSeq))
                )
            } else {
                guard bodyCount == 0 else {
                    throw ADSPWireError.invalidPayloadLength(expected: "0", actual: bodyCount)
                }
                return ADSPPacket(header: header, body: .control)
            }
        }

        // Data packet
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
