// MacIPWire.swift
// MacIPGateway
//
// MacIP / KIP control-plane wire definitions (IETF draft-ietf-appleip-MacIP-02,
// Netatalk macipgw, and classic KIP ATP transactions over DDP socket 72).

import Foundation
import AppleTalkCore

// MARK: - MacIP Constants

public enum MacIPConstants {
    /// DDP protocol type 22 (0x16) for raw IPv4 datagrams over AppleTalk.
    public static let ddpProtocolIP: UInt8 = DDPConstants.protocolIP
    /// Conventional static DDP socket 72 (0x48) for MacIP control (ATP) and data (DDP 22).
    public static let defaultSocket: UInt8 = 72
    /// NBP type advertised by MacIP gateways.
    public static let nbpGatewayType = "IPGATEWAY"
    /// NBP type registered by MacIP hosts and proxied by gateways for NBP ARP.
    public static let nbpAddressType = "IPADDRESS"
    /// MacIPGP version placed in ATP user bytes 0..1 (matches Netatalk `mipr_version = 1`).
    public static let protocolVersion: UInt16 = 1
}

// MARK: - KIP / MacIPGP Opcodes

/// MacIP / KIP control operations carried as big-endian `Int32` at the start of ATP data.
public enum KIPOpcode: Int32, Sendable, Equatable {
    case ipAssign = 1
    case ipName = 2
    case ipRelease = 3
    case ipStatic = 4
    case ipServer = 5
    case ipBroadcast = 6
    case ipError = -1
}

// MARK: - Lightweight ATP Header (Inside AppleTalk Ch. 9)

/// Minimal, exact 8-byte ATP header parser/builder for MacIP control transactions.
public struct KIPATPHeader: Sendable, Equatable {
    public static let headerSize = 8
    public static let funcMask: UInt8 = 0xC0
    public static let funcTReq: UInt8 = 0x40
    public static let funcTResp: UInt8 = 0x80
    public static let funcTRel: UInt8 = 0xC0
    public static let flagXO: UInt8 = 0x20
    public static let flagEOM: UInt8 = 0x10
    public static let flagSTS: UInt8 = 0x08

    public let controlInfo: UInt8
    public let bitmapOrSeq: UInt8
    public let transactionID: UInt16
    public let userBytes: (UInt8, UInt8, UInt8, UInt8)
    public let data: Data

    public var function: UInt8 { controlInfo & Self.funcMask }
    public var isRequest: Bool { function == Self.funcTReq }
    public var isResponse: Bool { function == Self.funcTResp }
    public var isRelease: Bool { function == Self.funcTRel }
    public var isXO: Bool { (controlInfo & Self.flagXO) != 0 }
    public var isEOM: Bool { (controlInfo & Self.flagEOM) != 0 }

    public var versionFromUserBytes: UInt16 {
        (UInt16(userBytes.0) << 8) | UInt16(userBytes.1)
    }

    public static func == (lhs: KIPATPHeader, rhs: KIPATPHeader) -> Bool {
        lhs.controlInfo == rhs.controlInfo
            && lhs.bitmapOrSeq == rhs.bitmapOrSeq
            && lhs.transactionID == rhs.transactionID
            && lhs.userBytes.0 == rhs.userBytes.0
            && lhs.userBytes.1 == rhs.userBytes.1
            && lhs.userBytes.2 == rhs.userBytes.2
            && lhs.userBytes.3 == rhs.userBytes.3
            && lhs.data == rhs.data
    }

    public static func parse(_ payload: Data) -> KIPATPHeader? {
        guard payload.count >= headerSize else { return nil }
        let base = payload.startIndex
        let ctrl = payload[base]
        let bitmapOrSeq = payload[base + 1]
        let tid = (UInt16(payload[base + 2]) << 8) | UInt16(payload[base + 3])
        let u0 = payload[base + 4]
        let u1 = payload[base + 5]
        let u2 = payload[base + 6]
        let u3 = payload[base + 7]
        let body = Data(payload[(base + headerSize)...])
        return KIPATPHeader(
            controlInfo: ctrl,
            bitmapOrSeq: bitmapOrSeq,
            transactionID: tid,
            userBytes: (u0, u1, u2, u3),
            data: body
        )
    }

    /// Build an ATP TReq packet (EOM is never set on TReq per Inside AppleTalk Ch. 9).
    public static func buildRequest(
        transactionID: UInt16,
        xo: Bool = false,
        bitmap: UInt8 = 0x01,
        userBytes: (UInt8, UInt8, UInt8, UInt8) = (0x00, 0x01, 0x00, 0x00),
        data: Data
    ) -> Data {
        var out = Data(capacity: headerSize + data.count)
        out.append(funcTReq | (xo ? flagXO : 0))
        out.append(bitmap)
        out.append(UInt8((transactionID >> 8) & 0xFF))
        out.append(UInt8(transactionID & 0xFF))
        out.append(userBytes.0)
        out.append(userBytes.1)
        out.append(userBytes.2)
        out.append(userBytes.3)
        out.append(data)
        return out
    }

    /// Build a single-packet ATP TResp (`TResp | EOM = 0x90`, seq = 0).
    public static func buildResponse(
        transactionID: UInt16,
        sequenceNumber: UInt8 = 0,
        eom: Bool = true,
        userBytes: (UInt8, UInt8, UInt8, UInt8) = (0x00, 0x01, 0x00, 0x00),
        data: Data
    ) -> Data {
        var out = Data(capacity: headerSize + data.count)
        out.append(funcTResp | (eom ? flagEOM : 0))
        out.append(sequenceNumber)
        out.append(UInt8((transactionID >> 8) & 0xFF))
        out.append(UInt8(transactionID & 0xFF))
        out.append(userBytes.0)
        out.append(userBytes.1)
        out.append(userBytes.2)
        out.append(userBytes.3)
        out.append(data)
        return out
    }

    /// Build an ATP TRel packet to release an XO transaction.
    public static func buildRelease(transactionID: UInt16) -> Data {
        Data([
            funcTRel,
            0x00,
            UInt8((transactionID >> 8) & 0xFF),
            UInt8(transactionID & 0xFF),
            0x00, 0x00, 0x00, 0x00,
        ])
    }
}

// MARK: - KIP / MacIPGP Control Message

/// Wire payload inside an ATP MacIP control packet (immediately after the 8-byte ATP header).
///
/// Exact byte layout (matches IETF MacIP-1 Fig. 7 and Netatalk `struct macip_req`):
/// ```
/// Offset  Size  Field
/// 0       4     opcode (Int32 BE: 1=IPASSIGN, 2=IPNAME, 3=IPRELEASE, 4=IPSTATIC, 5=IPSERVER, 6=IPBROADCAST, -1=ERROR)
/// 4       4     ipAddress (UInt32 BE: assigned / requested / resolved / gateway IP)
/// 8       4     nameServer (UInt32 BE: primary DNS server IP)
/// 12      4     broadcast (UInt32 BE: subnet broadcast IP)
/// 16      4     gatewayIP (UInt32 BE: gateway / file server IP)
/// 20      4     subnetMask (UInt32 BE: subnet mask, Netatalk `mipr_subnet`)
/// 24      4     secondaryNameServer (UInt32 BE: secondary DNS IP or 0)
/// 28      4     leaseDurationSeconds (UInt32 BE: lease TTL in seconds or 0)
/// 32      4     reserved (UInt32 BE: 0)
/// 36      var   text (NUL-terminated ASCII/UTF-8 error message or hostname; >= 1 NUL byte)
/// ```
public struct KIPControlMessage: Sendable, Equatable {
    public static let fixedHeaderSize = 36

    public var opcode: Int32
    public var ipAddress: IPv4Address
    public var nameServer: IPv4Address
    public var broadcast: IPv4Address
    public var gatewayIP: IPv4Address
    public var subnetMask: IPv4Address
    public var secondaryNameServer: IPv4Address
    public var leaseDurationSeconds: UInt32
    public var reserved: UInt32
    public var text: String

    public init(
        opcode: Int32,
        ipAddress: IPv4Address = .zero,
        nameServer: IPv4Address = .zero,
        broadcast: IPv4Address = .zero,
        gatewayIP: IPv4Address = .zero,
        subnetMask: IPv4Address = .zero,
        secondaryNameServer: IPv4Address = .zero,
        leaseDurationSeconds: UInt32 = 0,
        reserved: UInt32 = 0,
        text: String = ""
    ) {
        self.opcode = opcode
        self.ipAddress = ipAddress
        self.nameServer = nameServer
        self.broadcast = broadcast
        self.gatewayIP = gatewayIP
        self.subnetMask = subnetMask
        self.secondaryNameServer = secondaryNameServer
        self.leaseDurationSeconds = leaseDurationSeconds
        self.reserved = reserved
        self.text = text
    }

    public var knownOpcode: KIPOpcode? {
        KIPOpcode(rawValue: opcode)
    }

    /// Parse an incoming KIP / MacIPGP request from the ATP data payload.
    /// Tolerates compact 4-byte requests (`IPASSIGN`), 8-byte requests (`IPSTATIC`/`IPRELEASE`),
    /// classic KIP `IPNAME` (hostname at offset 4 or offset 36), and full 36+ byte structs.
    public static func parse(_ data: Data) -> KIPControlMessage? {
        guard data.count >= 4 else { return nil }
        let base = data.startIndex
        let rawOp = (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
        let opcode = Int32(bitPattern: rawOp)

        func readU32(at offset: Int) -> UInt32 {
            guard offset + 4 <= data.count else { return 0 }
            let i = base + offset
            return (UInt32(data[i]) << 24)
                | (UInt32(data[i + 1]) << 16)
                | (UInt32(data[i + 2]) << 8)
                | UInt32(data[i + 3])
        }

        func readCString(from offset: Int) -> String {
            guard offset < data.count else { return "" }
            let slice = data[(base + offset)...]
            if let nul = slice.firstIndex(of: 0) {
                return String(decoding: slice[..<nul], as: UTF8.self)
            }
            return String(decoding: slice, as: UTF8.self)
        }

        // For IPNAME (op 2), classic KIP places the NUL-terminated hostname right at offset 4,
        // while full-struct requests place it at offset 36. Support both cleanly.
        if opcode == KIPOpcode.ipName.rawValue {
            var ip = IPv4Address(rawValue: readU32(at: 4))
            let ns = IPv4Address(rawValue: readU32(at: 8))
            let bcast = IPv4Address(rawValue: readU32(at: 12))
            let gw = IPv4Address(rawValue: readU32(at: 16))
            let mask = IPv4Address(rawValue: readU32(at: 20))
            let ns2 = IPv4Address(rawValue: readU32(at: 24))
            let lease = readU32(at: 28)
            let res = readU32(at: 32)

            var text = readCString(from: 36)
            if text.isEmpty && data.count > 4 {
                let candidate = readCString(from: 4)
                let looksLikeHostname = !candidate.isEmpty
                    && candidate.utf8.allSatisfy { b in
                        (b >= 0x30 && b <= 0x39)
                            || (b >= 0x41 && b <= 0x5A)
                            || (b >= 0x61 && b <= 0x7A)
                            || b == 0x2D || b == 0x2E || b == 0x5F
                    }
                if looksLikeHostname {
                    text = candidate
                    ip = .zero
                }
            }

            return KIPControlMessage(
                opcode: opcode,
                ipAddress: ip,
                nameServer: ns,
                broadcast: bcast,
                gatewayIP: gw,
                subnetMask: mask,
                secondaryNameServer: ns2,
                leaseDurationSeconds: lease,
                reserved: res,
                text: text
            )
        }

        return KIPControlMessage(
            opcode: opcode,
            ipAddress: IPv4Address(rawValue: readU32(at: 4)),
            nameServer: IPv4Address(rawValue: readU32(at: 8)),
            broadcast: IPv4Address(rawValue: readU32(at: 12)),
            gatewayIP: IPv4Address(rawValue: readU32(at: 16)),
            subnetMask: IPv4Address(rawValue: readU32(at: 20)),
            secondaryNameServer: IPv4Address(rawValue: readU32(at: 24)),
            leaseDurationSeconds: readU32(at: 28),
            reserved: readU32(at: 32),
            text: readCString(from: 36)
        )
    }

    /// Encode this control message as ATP data (36 fixed bytes + NUL-terminated text,
    /// capped to fit inside a single 578-byte ATP packet).
    public func encode() -> Data {
        var out = Data(capacity: Self.fixedHeaderSize + text.utf8.count + 1)
        func appendU32(_ v: UInt32) {
            out.append(UInt8((v >> 24) & 0xFF))
            out.append(UInt8((v >> 16) & 0xFF))
            out.append(UInt8((v >> 8) & 0xFF))
            out.append(UInt8(v & 0xFF))
        }

        appendU32(UInt32(bitPattern: opcode))
        appendU32(ipAddress.rawValue)
        appendU32(nameServer.rawValue)
        appendU32(broadcast.rawValue)
        appendU32(gatewayIP.rawValue)
        appendU32(subnetMask.rawValue)
        appendU32(secondaryNameServer.rawValue)
        appendU32(leaseDurationSeconds)
        appendU32(reserved)

        // Cap error/text string to 127 bytes + NUL (per IETF MacIP-1 §3.8.8.6).
        let textBytes = Array(text.utf8.prefix(127))
        out.append(contentsOf: textBytes)
        out.append(0x00)
        return out
    }

    /// Build a compact request payload for tests/clients.
    public static func encodeRequest(opcode: KIPOpcode, ipAddress: IPv4Address = .zero, hostname: String = "") -> Data {
        switch opcode {
        case .ipName:
            var out = Data()
            let op = UInt32(bitPattern: opcode.rawValue)
            out.append(contentsOf: [UInt8((op >> 24) & 0xFF), UInt8((op >> 16) & 0xFF), UInt8((op >> 8) & 0xFF), UInt8(op & 0xFF)])
            out.append(contentsOf: hostname.utf8)
            out.append(0x00)
            return out
        default:
            return KIPControlMessage(opcode: opcode.rawValue, ipAddress: ipAddress, text: hostname).encode()
        }
    }
}
