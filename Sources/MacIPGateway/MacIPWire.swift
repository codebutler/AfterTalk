// MacIPWire.swift
// MacIPGateway
//
// MacIP / KIP control-plane wire definitions verified against:
// - IETF draft-ietf-appleip-MacIP-02 (MacIP-1) & Netatalk `macipgw`
// - Inside AppleTalk, Second Edition (1990), Chapter 9 (ATP, Fig. 9-7 p. 9-14)
// - Apple MacTCP 2.0.6 (`iplp 128 Atalk LAP`: `Atlk_configure @ 0x07da`,
//   `kipGetIPAddr @ 0x0712`, `kipGetDNSAddr @ 0x0776`, `ATPsend @ 0x06c0`,
//   `Atlk_write @ 0x054e`, `Atlk_read_ph @ 0x0350`)
// - Apple IP Gateway 1.0 (`DRVR 69 .MacIP`: socket 72 listener `0x3a2e..0x3b98`,
//   `FUN_00001706` IPGP_ASSIGN reply, `FUN_00001982` IPGP_SERVER reply)
// - docs/reverse-engineering/02-timelord-interpoll-macip.md §4

public import Foundation
import AppleTalkCore

// MARK: - MacIP Constants

/// Wire constants for MacIP / KIP encapsulation and NBP discovery over AppleTalk.
///
/// Verified against IETF `draft-ietf-appleip-MacIP-02`, Apple `MacTCP 2.0.6` (`iplp 128`
/// `Atlk_write @ 0x054e`, `Atlk_register @ 0x0934`), and `Apple IP Gateway 1.0` (`DRVR 69`
/// `FUN_00001eb8`, `FUN_000023fa @ 0x2456`).
public enum MacIPConstants {
    /// DDP protocol type 22 (`0x16`) for raw IPv4 datagrams over AppleTalk
    /// (`MacTCP 2.0.6` `iplp 128` `Atlk_write @ 0x054e`, `Apple IP Gateway 1.0` `DRVR 69 @ 0x2456`).
    public static let ddpProtocolIP: UInt8 = DDPConstants.protocolIP
    /// Static DDP socket 72 (`0x48`) used for both MacIP ATP control and DDP type 22 data
    /// (`MacTCP 2.0.6` `iplp 128 @ 0x05f2, 0x0934`; `Apple IP Gateway 1.0` `DRVR 69 @ 0x08fe, 0x2456`).
    public static let defaultSocket: UInt8 = 72
    /// NBP entity type advertised by MacIP gateways (`<gatewayIP>:IPGATEWAY@<zone>`,
    /// `Apple IP Gateway 1.0` `DRVR 69` `FUN_00001eb8`, `MacTCP 2.0.6` `findKIP @ 0x09c8`).
    public static let nbpGatewayType = "IPGATEWAY"
    /// NBP entity type registered by MacIP hosts (`<ip>:IPADDRESS@<zone>`) and proxied by gateways
    /// for off-subnet NBP ARP (`MacTCP 2.0.6` `Atlk_probe @ 0x0834`, `Atlk_register @ 0x08e2`,
    /// `getAtlkAddr @ 0x0e88`).
    public static let nbpAddressType = "IPADDRESS"
    /// MacIPGP version placed in ATP user bytes `0..1` (`0x00010000` in `Apple IP Gateway 1.0`
    /// `DRVR 69` `FUN_00001706` / `FUN_00001982` and Netatalk `mipr_version = 1`).
    public static let protocolVersion: UInt16 = 1
    /// The ATP user bytes of every request and reply: the version, then two zero bytes.
    public static let atpUserBytes = UInt32(protocolVersion) << 16
}

// MARK: - KIP / MacIPGP Opcodes

/// MacIP / KIP control operations carried as a big-endian `Int32` at offset `+0` of ATP data.
///
/// Authentic opcode numbering verified against:
/// - `MacTCP 2.0.6` (`iplp 128` `Atlk_configure @ 0x07da..0x0820`): sends `1` (`kipGetIPAddr @ 0x0712`)
///   followed immediately by `3` (`kipGetDNSAddr @ 0x0776`) to obtain primary DNS at reply offset `+8`.
/// - `Apple IP Gateway 1.0` (`DRVR 69 @ 0x3a98`): dispatches `1` (`IPGP_ASSIGN` -> `FUN_00001820` /
///   `FUN_00001706`) and `3` (`IPGP_SERVER` -> `FUN_00001982`, returning DNS without releasing any lease).
/// - IETF `draft-ietf-appleip-MacIP-02` & Netatalk `macipgw`: `1=ASSIGN`, `2=NAME`, `3=SERVER`,
///   `4=STATIC`, `5=RELEASE`, `6=BROADCAST`, `-1=ERROR`.
public enum KIPOpcode: Int32, Sendable, Equatable {
    /// `IPGP_ASSIGN` (`1`): allocate or renew a dynamic IPv4 lease (`MacTCP 2.0.6` `kipGetIPAddr @ 0x0712`;
    /// `Apple IP Gateway 1.0` `DRVR 69` `FUN_00001820` -> `FUN_00001706`).
    case ipAssign = 1
    /// `IPGP_NAME` (`2`): legacy KIP hostname-to-IPv4 lookup (`draft-ietf-appleip-MacIP-02`).
    case ipName = 2
    /// `IPGP_SERVER` (`3`): query gateway/DNS server IPv4 info (`MacTCP 2.0.6` `kipGetDNSAddr @ 0x0776`
    /// reads primary DNS at reply offset `+8`; `Apple IP Gateway 1.0` `DRVR 69 @ 0x3a98` -> `FUN_00001982`).
    /// Must NEVER release an active client lease.
    case ipServer = 3
    /// `IPGP_STATIC` (`4`): confirm/register a statically configured client IPv4 address.
    case ipStatic = 4
    /// `IPGP_RELEASE` (`5`): explicitly release an active client IPv4 lease
    /// (`draft-ietf-appleip-MacIP-02` & Netatalk `macipgw`).
    case ipRelease = 5
    /// `IPGP_BROADCAST` (`6`): query subnet broadcast IPv4 address (`draft-ietf-appleip-MacIP-02`).
    case ipBroadcast = 6
    /// `IPGP_ERROR` (`-1` / `0xFFFFFFFF`): gateway error reply (`Apple IP Gateway 1.0` `FUN_00001706`).
    case ipError = -1
}

// MARK: - KIP / MacIPGP Control Message

/// Wire payload inside an ATP MacIP control packet (immediately after the 8-byte ATP header).
///
/// Exact byte layout verified against IETF `draft-ietf-appleip-MacIP-02` Fig. 7, Netatalk `macipgw`
/// (`struct macip_req`), `MacTCP 2.0.6` (`iplp 128` `kipGetIPAddr @ 0x0712` & `kipGetDNSAddr @ 0x0776`),
/// and `Apple IP Gateway 1.0` (`DRVR 69` `FUN_00001706` & `FUN_00001982`):
/// ```
/// Offset  Size  Field
/// 0       4     opcode (Int32 BE: 1=IPASSIGN, 2=IPNAME, 3=IPSERVER, 4=IPSTATIC, 5=IPRELEASE, 6=IPBROADCAST, -1=ERROR)
/// 4       4     ipAddress (UInt32 BE: assigned / requested / resolved / gateway IP)
/// 8       4     nameServer (UInt32 BE: primary DNS server IP; read by MacTCP 2.0.6 kipGetDNSAddr @ 0x0776)
/// 12      4     broadcast (UInt32 BE: subnet broadcast IP)
/// 16      4     gatewayIP (UInt32 BE: gateway / file server IP)
/// 20      4     subnetMask (UInt32 BE: subnet mask, Netatalk `mipr_subnet` / Apple IP Gateway `globals + 0x60`)
/// 24      4     secondaryNameServer (UInt32 BE: secondary DNS IP or 0)
/// 28      4     leaseDurationSeconds (UInt32 BE: lease TTL in seconds or 0)
/// 32      4     reserved (UInt32 BE: 0)
/// 36      var   text (NUL-terminated ASCII/UTF-8 error message or hostname; >= 1 NUL byte)
/// ```
public struct KIPControlMessage: Sendable, Equatable {
    /// Fixed binary header size before the NUL-terminated text field (`36` bytes).
    public static let fixedHeaderSize = 36

    /// Big-endian `Int32` KIP / MacIPGP opcode at offset `+0` (see ``KIPOpcode``).
    public var opcode: Int32
    /// IPv4 address at offset `+4` (assigned client IP in `IPGP_ASSIGN`, resolved IP in `IPGP_NAME`, etc.).
    public var ipAddress: IPv4Address
    /// Primary DNS server IPv4 address at offset `+8` (read by `MacTCP 2.0.6` `kipGetDNSAddr @ 0x0776`).
    public var nameServer: IPv4Address
    /// Subnet broadcast IPv4 address at offset `+12` (`Apple IP Gateway 1.0` `globals + 0x64`).
    public var broadcast: IPv4Address
    /// Gateway / file server IPv4 address at offset `+16`.
    public var gatewayIP: IPv4Address
    /// Subnet mask at offset `+20` (`Apple IP Gateway 1.0` `globals + 0x60`; Netatalk `mipr_subnet`).
    public var subnetMask: IPv4Address
    /// Optional secondary DNS server IPv4 address at offset `+24` (`0.0.0.0` if unset).
    public var secondaryNameServer: IPv4Address
    /// Dynamic lease duration in seconds at offset `+28` (`0` if unspecified).
    public var leaseDurationSeconds: UInt32
    /// Reserved 32-bit field at offset `+32` (always `0`).
    public var reserved: UInt32
    /// Optional NUL-terminated ASCII/UTF-8 error message or hostname starting at offset `+36`.
    public var text: String

    /// Create a KIP / MacIPGP control message payload.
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

    /// Typed ``KIPOpcode`` for ``opcode``, or `nil` if unrecognized.
    public var knownOpcode: KIPOpcode? {
        KIPOpcode(rawValue: opcode)
    }

    /// Parse an incoming KIP / MacIPGP request or response from the ATP data payload.
    ///
    /// Tolerates compact 4-byte requests (`IPGP_ASSIGN`, `IPGP_SERVER`), 8-byte requests
    /// (`IPGP_STATIC`, `IPGP_RELEASE`), classic KIP `IPGP_NAME` (hostname at offset `+4` or `+36`),
    /// 40-byte `Apple IP Gateway 1.0` replies (`FUN_00001706`/`FUN_00001982`), and 164-byte (`0xA4`)
    /// `MacTCP 2.0.6` (`kipGetIPAddr @ 0x0712` / `kipGetDNSAddr @ 0x0776`) requests.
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
