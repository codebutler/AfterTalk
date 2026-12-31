// PPPWire.swift
// ARAPServer
//
// Pure-Swift, WASI-safe wire codecs for PPP Link Control Protocol (LCP),
// Password Authentication Protocol (PAP), Challenge Handshake Authentication
// Protocol (CHAP-MD5), and IP Control Protocol (IPCP + DNS extensions).
//
// Authoritative Specifications:
// - IETF RFC 1661 ("The Point-to-Point Protocol (PPP)"), §§5–6:
//   - Control packet header `[Code: 1B][Identifier: 1B][Length: 2B BE][Data]`
//   - Configuration Option TLV `[Type: 1B][Length: 1B][Data]`
//   - LCP Options: MRU (1), ACCM (2), Auth-Protocol (3), Magic-Number (5),
//     PFC (7), ACFC (8).
// - IETF RFC 1334 ("PPP Authentication Protocols"), §2:
//   - PAP Authenticate-Request (1), Authenticate-Ack (2), Authenticate-Nak (3).
// - IETF RFC 1994 ("PPP Challenge Handshake Authentication Protocol (CHAP)"), §4:
//   - CHAP Challenge (1), Response (2), Success (3), Failure (4).
//   - MD5 algorithm (`0x05`): `MD5(Identifier || Secret || Challenge-Value)`.
// - IETF RFC 1332 ("The PPP Internet Protocol Control Protocol (IPCP)"), §3:
//   - Option 2: IP-Compression-Protocol (Van Jacobson `0x002D`), Option 3: IP-Address.
// - IETF RFC 1877 ("PPP IPCP Extensions for Name Server Addresses"), §1:
//   - Option 129 (`0x81`): Primary DNS Server Address.
//   - Option 131 (`0x83`): Secondary DNS Server Address.

public import Foundation
public import MacIPGateway
import Utilities

// MARK: - PPP Authentication Mode Policy

/// Authentication mechanism policy for PPP dial-in sessions.
public enum PPPAuthMode: String, Codable, CaseIterable, Equatable, Sendable {
    /// Automatic: omit authentication when Guest access is allowed; when authentication is
    /// required, propose CHAP-MD5 (`0xC223/0x05`) and gracefully fall back to PAP (`0xC023`)
    /// if a legacy MacPPP client responds with Configure-Nak proposing PAP.
    case auto = "auto"
    /// Require PAP (RFC 1334) username/password authentication.
    case pap = "pap"
    /// Require CHAP-MD5 (RFC 1994) challenge-response authentication.
    case chap = "chap"
    /// Require no PPP authentication (open Guest IPv4 dial-in).
    case none = "none"

    /// Parse a CLI/MCP token into a `PPPAuthMode`.
    public static func parse(_ raw: String) -> PPPAuthMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto": return .auto
        case "pap": return .pap
        case "chap", "chap-md5", "chap_md5": return .chap
        case "none", "guest", "off": return PPPAuthMode.none
        default: return nil
        }
    }
}

// MARK: - Generic LCP / IPCP Control Packet (RFC 1661 §5)

/// Control packet Code values shared by LCP (RFC 1661 §5) and IPCP (RFC 1332 §3).
public enum PPPControlCode: UInt8, Equatable, Sendable {
    /// RFC 1661 §5.1: Configure-Request (`1`).
    case configureRequest = 1
    /// RFC 1661 §5.2: Configure-Ack (`2`).
    case configureAck = 2
    /// RFC 1661 §5.3: Configure-Nak (`3`).
    case configureNak = 3
    /// RFC 1661 §5.4: Configure-Reject (`4`).
    case configureReject = 4
    /// RFC 1661 §5.5: Terminate-Request (`5`).
    case terminateRequest = 5
    /// RFC 1661 §5.6: Terminate-Ack (`6`).
    case terminateAck = 6
    /// RFC 1661 §5.7: Code-Reject (`7`).
    case codeReject = 7
    /// RFC 1661 §5.8: Protocol-Reject (`8`, LCP only).
    case protocolReject = 8
    /// RFC 1661 §5.8: Echo-Request (`9`, LCP only).
    case echoRequest = 9
    /// RFC 1661 §5.8: Echo-Reply (`10`, LCP only).
    case echoReply = 10
    /// RFC 1661 §5.9: Discard-Request (`11`, LCP only).
    case discardRequest = 11
}

/// Wire representation of a single Configuration Option TLV (`[Type: 1B][Length: 1B][Value]`)
/// used inside LCP and IPCP Configure-Request/Ack/Nak/Reject packets (RFC 1661 §5.1).
public struct PPPConfigOption: Equatable, Sendable {
    /// 1-byte option Type code.
    public let type: UInt8
    /// Option data bytes (wire Length field equals `2 + value.count`).
    public let value: Data

    public init(type: UInt8, value: Data = Data()) {
        self.type = type
        self.value = value
    }

    /// Wire length of this option (`2 + value.count`).
    public var wireLength: Int { 2 + value.count }

    /// Serialize this option as `[Type: 1B][Length: 1B][Value]`.
    public func encode() -> Data {
        var out = Data(capacity: 2 + value.count)
        out.append(type)
        out.append(UInt8(clamping: 2 + value.count))
        out.append(value)
        return out
    }

    /// Encode an ordered array of Configuration Options back-to-back.
    public static func encodeList(_ options: [PPPConfigOption]) -> Data {
        var out = Data()
        for opt in options {
            out.append(opt.encode())
        }
        return out
    }

    /// Strictly decode a Configuration Option TLV sequence from `data` (RFC 1661 §5.1).
    /// Returns `nil` if any option has `length < 2` or extends past `data.count`.
    public static func decodeList(_ data: Data) -> [PPPConfigOption]? {
        let bytes = Array(data)
        var options: [PPPConfigOption] = []
        var cursor = 0
        while cursor < bytes.count {
            guard cursor + 2 <= bytes.count else { return nil }
            let optType = bytes[cursor]
            let optLen = Int(bytes[cursor + 1])
            guard optLen >= 2, cursor + optLen <= bytes.count else { return nil }
            let val = Data(bytes[(cursor + 2)..<(cursor + optLen)])
            options.append(PPPConfigOption(type: optType, value: val))
            cursor += optLen
        }
        return options
    }
}

/// Wire representation of a PPP LCP or IPCP control packet per RFC 1661 §5:
/// `[Code: 1B][Identifier: 1B][Length: 2B BE][Data: Length - 4 bytes]`.
public struct PPPControlPacket: Equatable, Sendable {
    /// Raw 1-byte Code field (allows representing unknown codes for Code-Reject).
    public let rawCode: UInt8
    /// 1-byte Identifier matching requests to replies.
    public let identifier: UInt8
    /// Packet data body (`Length - 4` octets).
    public let data: Data

    /// Typed `PPPControlCode` if `rawCode` is a recognized RFC 1661 code.
    public var code: PPPControlCode? {
        PPPControlCode(rawValue: rawCode)
    }

    public init(code: PPPControlCode, identifier: UInt8, data: Data = Data()) {
        self.rawCode = code.rawValue
        self.identifier = identifier
        self.data = data
    }

    public init(rawCode: UInt8, identifier: UInt8, data: Data = Data()) {
        self.rawCode = rawCode
        self.identifier = identifier
        self.data = data
    }

    /// Serialize to `[Code: 1B][Identifier: 1B][Length: 2B BE][Data]`.
    public func encode() -> Data {
        let totalLen = UInt16(clamping: 4 + data.count)
        var out = Data(capacity: Int(totalLen))
        out.append(rawCode)
        out.append(identifier)
        out.append(UInt8((totalLen >> 8) & 0xFF))
        out.append(UInt8(totalLen & 0xFF))
        out.append(data)
        return out
    }

    /// Decode a control packet from PPP frame information bytes.
    ///
    /// Per RFC 1661 §5, octets beyond `Length` are treated as link padding and ignored;
    /// packets shorter than `4` or with `Length > raw.count` are discarded (`nil`).
    public static func decode(_ raw: Data) -> PPPControlPacket? {
        guard raw.count >= 4 else { return nil }
        let base = raw.startIndex
        let rawCode = raw[base]
        let identifier = raw[base + 1]
        let length = (Int(raw[base + 2]) << 8) | Int(raw[base + 3])
        guard length >= 4, length <= raw.count else { return nil }
        let body = Data(raw[(base + 4)..<(base + length)])
        return PPPControlPacket(rawCode: rawCode, identifier: identifier, data: body)
    }

    /// Build an LCP Protocol-Reject packet (RFC 1661 §5.8):
    /// `[Code=8][ID][Len][Rejected-Protocol: 2B BE][Rejected-Information]`.
    public static func protocolReject(
        identifier: UInt8,
        rejectedProtocol: UInt16,
        rejectedInformation: Data,
        maxBytes: Int = 1490
    ) -> PPPControlPacket {
        var body = Data(capacity: 2 + min(rejectedInformation.count, maxBytes))
        body.append(UInt8((rejectedProtocol >> 8) & 0xFF))
        body.append(UInt8(rejectedProtocol & 0xFF))
        if !rejectedInformation.isEmpty {
            body.append(rejectedInformation.prefix(maxBytes))
        }
        return PPPControlPacket(code: .protocolReject, identifier: identifier, data: body)
    }

    /// Build an LCP Echo-Request or Echo-Reply packet (RFC 1661 §5.8):
    /// `[Code=9/10][ID][Len][Magic-Number: 4B BE][Optional Echo Data]`.
    public static func echo(
        isReply: Bool,
        identifier: UInt8,
        magicNumber: UInt32,
        payload: Data = Data()
    ) -> PPPControlPacket {
        var body = Data(capacity: 4 + payload.count)
        body.append(UInt8((magicNumber >> 24) & 0xFF))
        body.append(UInt8((magicNumber >> 16) & 0xFF))
        body.append(UInt8((magicNumber >> 8) & 0xFF))
        body.append(UInt8(magicNumber & 0xFF))
        body.append(payload)
        return PPPControlPacket(
            code: isReply ? .echoReply : .echoRequest,
            identifier: identifier,
            data: body
        )
    }
}

// MARK: - LCP Configuration Options (RFC 1661 §6 & RFC 1662 §7.1)

/// LCP Configuration Option Type codes (RFC 1661 §6 & RFC 1662 §7.1).
public enum LCPOptionType: UInt8, Sendable {
    /// RFC 1661 §6.1: Maximum-Receive-Unit (length 4, `UInt16` BE).
    case mru = 1
    /// RFC 1662 §7.1: Async-Control-Character-Map (length 6, `UInt32` BE).
    case accm = 2
    /// RFC 1661 §6.2: Authentication-Protocol (length >= 4, `UInt16` BE + optional algorithm).
    case authenticationProtocol = 3
    /// RFC 1661 §6.4: Magic-Number (length 6, `UInt32` BE).
    case magicNumber = 5
    /// RFC 1661 §6.5: Protocol-Field-Compression (length 2, no value).
    case protocolFieldCompression = 7
    /// RFC 1661 §6.6: Address-and-Control-Field-Compression (length 2, no value).
    case addressControlFieldCompression = 8
}

/// Typed LCP Authentication-Protocol values (RFC 1661 §6.2, RFC 1334, RFC 1994).
public enum LCPAuthProtocol: Equatable, Sendable {
    /// Password Authentication Protocol (`0xC023`, RFC 1334).
    case pap
    /// Challenge Handshake Authentication Protocol with MD5 (`0xC223`, algorithm `0x05`, RFC 1994).
    case chapMD5
    /// Any other / unsupported auth protocol proposal.
    case other(protocolID: UInt16, extra: Data)

    /// Encode into an LCP Option 3 `PPPConfigOption`.
    public func toConfigOption() -> PPPConfigOption {
        var val = Data()
        switch self {
        case .pap:
            val.append(UInt8((PPPProtocol.pap >> 8) & 0xFF))
            val.append(UInt8(PPPProtocol.pap & 0xFF))
        case .chapMD5:
            val.append(UInt8((PPPProtocol.chap >> 8) & 0xFF))
            val.append(UInt8(PPPProtocol.chap & 0xFF))
            val.append(0x05) // RFC 1994 §3.1: Algorithm 5 = CHAP with MD5.
        case .other(let proto, let extra):
            val.append(UInt8((proto >> 8) & 0xFF))
            val.append(UInt8(proto & 0xFF))
            val.append(extra)
        }
        return PPPConfigOption(type: LCPOptionType.authenticationProtocol.rawValue, value: val)
    }

    /// Decode an LCP Option 3 value payload.
    public static func decode(value: Data) -> LCPAuthProtocol? {
        guard value.count >= 2 else { return nil }
        let base = value.startIndex
        let proto = (UInt16(value[base]) << 8) | UInt16(value[base + 1])
        let extra = value.count > 2 ? Data(value[(base + 2)...]) : Data()
        if proto == PPPProtocol.pap && extra.isEmpty {
            return .pap
        }
        if proto == PPPProtocol.chap && extra.count == 1 && extra[extra.startIndex] == 0x05 {
            return .chapMD5
        }
        return .other(protocolID: proto, extra: extra)
    }
}

/// Typed helpers for encoding and decoding standard LCP Configuration Options (RFC 1661 §6).
public enum LCPOptionCodec {
    /// Encode LCP Option 1 (MRU, RFC 1661 §6.1).
    public static func mru(_ value: UInt16) -> PPPConfigOption {
        PPPConfigOption(
            type: LCPOptionType.mru.rawValue,
            value: Data([UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
        )
    }

    /// Encode LCP Option 2 (ACCM, RFC 1662 §7.1).
    public static func accm(_ map: UInt32) -> PPPConfigOption {
        PPPConfigOption(
            type: LCPOptionType.accm.rawValue,
            value: Data([
                UInt8((map >> 24) & 0xFF),
                UInt8((map >> 16) & 0xFF),
                UInt8((map >> 8) & 0xFF),
                UInt8(map & 0xFF),
            ])
        )
    }

    /// Encode LCP Option 5 (Magic-Number, RFC 1661 §6.4).
    public static func magicNumber(_ magic: UInt32) -> PPPConfigOption {
        PPPConfigOption(
            type: LCPOptionType.magicNumber.rawValue,
            value: Data([
                UInt8((magic >> 24) & 0xFF),
                UInt8((magic >> 16) & 0xFF),
                UInt8((magic >> 8) & 0xFF),
                UInt8(magic & 0xFF),
            ])
        )
    }

    /// Encode LCP Option 7 (Protocol-Field-Compression, RFC 1661 §6.5).
    public static func pfc() -> PPPConfigOption {
        PPPConfigOption(type: LCPOptionType.protocolFieldCompression.rawValue)
    }

    /// Encode LCP Option 8 (Address-and-Control-Field-Compression, RFC 1661 §6.6).
    public static func acfc() -> PPPConfigOption {
        PPPConfigOption(type: LCPOptionType.addressControlFieldCompression.rawValue)
    }

    /// Read a big-endian `UInt16` from a 2-byte option value.
    public static func decodeUInt16(_ data: Data) -> UInt16? {
        guard data.count == 2 else { return nil }
        let b = data.startIndex
        return (UInt16(data[b]) << 8) | UInt16(data[b + 1])
    }

    /// Read a big-endian `UInt32` from a 4-byte option value.
    public static func decodeUInt32(_ data: Data) -> UInt32? {
        guard data.count == 4 else { return nil }
        let b = data.startIndex
        return (UInt32(data[b]) << 24)
            | (UInt32(data[b + 1]) << 16)
            | (UInt32(data[b + 2]) << 8)
            | UInt32(data[b + 3])
    }
}

// MARK: - PAP Wire Codec (RFC 1334 §2)

/// Password Authentication Protocol (PAP) packet wire codec per RFC 1334 §2.
public enum PAPPacket: Equatable, Sendable {
    /// Code 1: Authenticate-Request carrying cleartext Peer-ID and Password (RFC 1334 §2.2.1).
    case authenticateRequest(identifier: UInt8, peerID: String, password: String)
    /// Code 2: Authenticate-Ack accepting the peer (RFC 1334 §2.2.2).
    case authenticateAck(identifier: UInt8, message: String)
    /// Code 3: Authenticate-Nak rejecting the peer (RFC 1334 §2.2.3).
    case authenticateNak(identifier: UInt8, message: String)

    /// Serialize this PAP packet into PPP `0xC023` information bytes.
    public func encode() -> Data {
        switch self {
        case .authenticateRequest(let id, let peerID, let password):
            let userBytes = Array(peerID.utf8.prefix(255))
            let passBytes = Array(password.utf8.prefix(255))
            var body = Data(capacity: 2 + userBytes.count + passBytes.count)
            body.append(UInt8(userBytes.count))
            body.append(contentsOf: userBytes)
            body.append(UInt8(passBytes.count))
            body.append(contentsOf: passBytes)
            return PPPControlPacket(rawCode: 1, identifier: id, data: body).encode()

        case .authenticateAck(let id, let message):
            let msgBytes = Array(message.utf8.prefix(255))
            var body = Data(capacity: 1 + msgBytes.count)
            body.append(UInt8(msgBytes.count))
            body.append(contentsOf: msgBytes)
            return PPPControlPacket(rawCode: 2, identifier: id, data: body).encode()

        case .authenticateNak(let id, let message):
            let msgBytes = Array(message.utf8.prefix(255))
            var body = Data(capacity: 1 + msgBytes.count)
            body.append(UInt8(msgBytes.count))
            body.append(contentsOf: msgBytes)
            return PPPControlPacket(rawCode: 3, identifier: id, data: body).encode()
        }
    }

    /// Decode a PAP packet from PPP `0xC023` frame information bytes (RFC 1334 §2.2).
    public static func decode(_ raw: Data) -> PAPPacket? {
        guard let pkt = PPPControlPacket.decode(raw) else { return nil }
        let bytes = Array(pkt.data)
        switch pkt.rawCode {
        case 1:
            guard bytes.count >= 2 else { return nil }
            let peerLen = Int(bytes[0])
            guard 1 + peerLen + 1 <= bytes.count else { return nil }
            let peerStr = PPPLoginText.decode(bytes[1..<(1 + peerLen)])
            let passLenOffset = 1 + peerLen
            let passLen = Int(bytes[passLenOffset])
            guard passLenOffset + 1 + passLen <= bytes.count else { return nil }
            let passStr = PPPLoginText.decode(bytes[(passLenOffset + 1)..<(passLenOffset + 1 + passLen)])
            return .authenticateRequest(identifier: pkt.identifier, peerID: peerStr, password: passStr)

        case 2, 3:
            let message: String
            if bytes.isEmpty {
                message = ""
            } else {
                let msgLen = Int(bytes[0])
                guard 1 + msgLen <= bytes.count else { return nil }
                message = String(decoding: bytes[1..<(1 + msgLen)], as: UTF8.self)
            }
            return pkt.rawCode == 2
                ? .authenticateAck(identifier: pkt.identifier, message: message)
                : .authenticateNak(identifier: pkt.identifier, message: message)

        default:
            return nil
        }
    }
}

// MARK: - CHAP-MD5 Wire Codec & Crypto (RFC 1994 §4)

/// Challenge Handshake Authentication Protocol (CHAP-MD5) packet wire codec per RFC 1994 §4.
public enum CHAPPacket: Equatable, Sendable {
    /// Code 1: Challenge sent by authenticator (`[Value-Size: 1B][Value][Name]`, RFC 1994 §4.1).
    case challenge(identifier: UInt8, value: Data, name: String)
    /// Code 2: Response sent by peer (`[Value-Size: 1B][16B MD5 Value][Name]`, RFC 1994 §4.1).
    case response(identifier: UInt8, value: Data, name: String)
    /// Code 3: Success (`[Message]`, RFC 1994 §4.2).
    case success(identifier: UInt8, message: String)
    /// Code 4: Failure (`[Message]`, RFC 1994 §4.2).
    case failure(identifier: UInt8, message: String)

    /// Serialize this CHAP packet into PPP `0xC223` information bytes.
    public func encode() -> Data {
        switch self {
        case .challenge(let id, let value, let name):
            let valBytes = Array(value.prefix(255))
            let nameBytes = Array(name.utf8)
            var body = Data(capacity: 1 + valBytes.count + nameBytes.count)
            body.append(UInt8(valBytes.count))
            body.append(contentsOf: valBytes)
            body.append(contentsOf: nameBytes)
            return PPPControlPacket(rawCode: 1, identifier: id, data: body).encode()

        case .response(let id, let value, let name):
            let valBytes = Array(value.prefix(255))
            let nameBytes = Array(name.utf8)
            var body = Data(capacity: 1 + valBytes.count + nameBytes.count)
            body.append(UInt8(valBytes.count))
            body.append(contentsOf: valBytes)
            body.append(contentsOf: nameBytes)
            return PPPControlPacket(rawCode: 2, identifier: id, data: body).encode()

        case .success(let id, let message):
            return PPPControlPacket(rawCode: 3, identifier: id, data: Data(message.utf8)).encode()

        case .failure(let id, let message):
            return PPPControlPacket(rawCode: 4, identifier: id, data: Data(message.utf8)).encode()
        }
    }

    /// Decode a CHAP packet from PPP `0xC223` frame information bytes (RFC 1994 §4).
    public static func decode(_ raw: Data) -> CHAPPacket? {
        guard let pkt = PPPControlPacket.decode(raw) else { return nil }
        let bytes = Array(pkt.data)
        switch pkt.rawCode {
        case 1, 2:
            guard !bytes.isEmpty else { return nil }
            let valueSize = Int(bytes[0])
            guard 1 + valueSize <= bytes.count else { return nil }
            let value = Data(bytes[1..<(1 + valueSize)])
            let name = PPPLoginText.decode(bytes[(1 + valueSize)...])
            return pkt.rawCode == 1
                ? .challenge(identifier: pkt.identifier, value: value, name: name)
                : .response(identifier: pkt.identifier, value: value, name: name)

        case 3:
            let msg = String(decoding: bytes, as: UTF8.self)
            return .success(identifier: pkt.identifier, message: msg)

        case 4:
            let msg = String(decoding: bytes, as: UTF8.self)
            return .failure(identifier: pkt.identifier, message: msg)

        default:
            return nil
        }
    }
}

/// The text of names and passwords in PPP logins.
///
/// RFC 1334 §2.2.1 and RFC 1994 §4.1 define them as plain octets. A Classic Mac sends MacRoman, as it
/// does everywhere, and other systems send UTF-8.
enum PPPLoginText {
    /// Reads UTF-8, or MacRoman if the bytes are not valid UTF-8. MacRoman text with accented
    /// letters practically never is.
    static func decode(_ bytes: ArraySlice<UInt8>) -> String {
        String(validating: bytes, as: UTF8.self) ?? MacRomanCodec.decode(Array(bytes)) ?? String(decoding: bytes, as: UTF8.self)
    }

    /// The octets that a caller may send, or hash, for `text`.
    static func encodings(of text: String) -> [[UInt8]] {
        let utf8 = Array(text.utf8)
        guard let macRoman = MacRomanCodec.encode(text).map(Array.init), macRoman != utf8 else { return [utf8] }
        return [utf8, macRoman]
    }
}

/// Pure-Swift RFC 1994 §4.1 CHAP-MD5 digest calculation backed by `MD5Hash`.
public enum CHAPMD5 {
    /// Compute the 16-byte CHAP-MD5 response value per RFC 1994 §4.1:
    /// `MD5(Identifier (1B) || Secret || Challenge-Value)`.
    public static func computeResponse(identifier: UInt8, secret: String, challenge: Data) -> Data {
        computeResponse(identifier: identifier, secretBytes: Array(secret.utf8), challenge: challenge)
    }

    static func computeResponse(identifier: UInt8, secretBytes: [UInt8], challenge: Data) -> Data {
        var input: [UInt8] = []
        input.reserveCapacity(1 + secretBytes.count + challenge.count)
        input.append(identifier)
        input.append(contentsOf: secretBytes)
        input.append(contentsOf: challenge)
        return Data(MD5Hash.hash(input))
    }

    /// Constant-time verification of a peer's 16-byte CHAP-MD5 response, which may be made from the
    /// UTF-8 or, by a Classic Mac, the MacRoman form of `secret`.
    public static func verify(
        response: Data,
        identifier: UInt8,
        secret: String,
        challenge: Data
    ) -> Bool {
        var matches = false
        for secretBytes in PPPLoginText.encodings(of: secret) {
            let expected = computeResponse(identifier: identifier, secretBytes: secretBytes, challenge: challenge)
            guard response.count == expected.count else { return false }
            var diff: UInt8 = 0
            for (a, b) in zip(response, expected) {
                diff |= (a ^ b)
            }
            if diff == 0 { matches = true }
        }
        return matches
    }
}

// MARK: - IPCP Configuration Options (RFC 1332 §3 & RFC 1877 §1)

/// IPCP Configuration Option Type codes per RFC 1332 §3 and RFC 1877 §1.
public enum IPCPOptionType: UInt8, Sendable {
    /// RFC 1332 §3.2: IP-Compression-Protocol (Van Jacobson `0x002D`) — rejected by server.
    case ipCompressionProtocol = 2
    /// RFC 1332 §3.3: IP-Address (length 6, 4-byte IPv4 address).
    case ipAddress = 3
    /// RFC 1877 §1.1: Primary DNS Server Address (length 6, 4-byte IPv4 address).
    case primaryDNS = 129
    /// RFC 1877 §1.2: Primary NBNS (WINS) Server Address (rejected).
    case primaryNBNS = 130
    /// RFC 1877 §1.3: Secondary DNS Server Address (length 6, 4-byte IPv4 address).
    case secondaryDNS = 131
    /// RFC 1877 §1.4: Secondary NBNS (WINS) Server Address (rejected).
    case secondaryNBNS = 132
}

/// Typed helpers for encoding and decoding IPCP IPv4 & DNS Configuration Options
/// (RFC 1332 §3.3 & RFC 1877 §§1.1, 1.3).
public enum IPCPOptionCodec {
    /// Encode IPCP Option 3 (IP-Address, RFC 1332 §3.3).
    public static func ipAddress(_ address: IPv4Address) -> PPPConfigOption {
        PPPConfigOption(type: IPCPOptionType.ipAddress.rawValue, value: address.bigEndianData)
    }

    /// Encode IPCP Option 129 (Primary DNS Server Address, RFC 1877 §1.1).
    public static func primaryDNS(_ address: IPv4Address) -> PPPConfigOption {
        PPPConfigOption(type: IPCPOptionType.primaryDNS.rawValue, value: address.bigEndianData)
    }

    /// Encode IPCP Option 131 (Secondary DNS Server Address, RFC 1877 §1.3).
    public static func secondaryDNS(_ address: IPv4Address) -> PPPConfigOption {
        PPPConfigOption(type: IPCPOptionType.secondaryDNS.rawValue, value: address.bigEndianData)
    }

    /// Decode a 4-byte IPv4 option value.
    public static func decodeIPv4(_ data: Data) -> IPv4Address? {
        guard data.count == 4 else { return nil }
        return IPv4Address(bigEndianBytes: data, at: 0)
    }
}
