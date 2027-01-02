// ANAWire+Login.swift
// AppleNetworkAssistant
//
// Login wire format: challenge (`0x7D01`), login (`0x7D00`) and logout (`0x7D02`).
// Sources and binary offsets: see `ANAWire.swift` and `docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`.

public import Foundation
public import AppleTalkCore
import Utilities

// MARK: - Authentication Handshake Types (`0x7D01`, `0x7D00`, `0x7D02`)

/// The ways to log in that the two ends agree on with `0x7D01` and `0x7D00`.
///
/// From `Remote Desktop` `FUN_0000b08c @ 0x0000b08c`, `ARD Agent` `FUN_0000584c` and `PROC_600.bin`
/// `FUN_10001888`.
public enum ANAAuthTier: String, Sendable, Equatable, CaseIterable, CustomStringConvertible {
    /// Tier 1 (`0x012D` / `"DHEX"`): ARD 1.2 OS X 512-bit DH + MD5 + AES-128-ECB (also encrypts `0x20` input).
    case ard12DHEX
    /// Tier 2 (`0x006E`): ARD 1.0 OS X UNIX `crypt()` + 8-byte challenge + SHA-1.
    case ard10CryptSHA1
    /// Tier 3 (`0x0001` → `100`): ANA 4.0 & Classic Mac OS 8.1–9.2 ARD 1.0–1.2 `Hash32` + `"Mike"` trailer (68 B).
    case classicANA4
    /// Tier 4 (`0x0001` → `1`): ANA 3.x `Hash32` without `"Mike"` trailer (64 B).
    case classicANA3

    public var description: String {
        switch self {
        case .ard12DHEX: return "ARD 1.2 DHEX (512-bit DH + AES-128-ECB)"
        case .ard10CryptSHA1: return "ARD 1.0 (crypt + SHA-1)"
        case .classicANA4: return "ANA 4.0 / Classic ARD (Hash32 + Mike)"
        case .classicANA3: return "ANA 3.x (Hash32)"
        }
    }
}

/// Decoded `0x7D01` authentication challenge request received by an agent
/// (`ARD Agent` `FUN_0000584c`, `PROC_600.bin` `FUN_10001888`).
public enum ANAAuthChallengeRequest: Sendable, Equatable {
    /// Tier 1 (`0x012D` `"DHEX"`, `24` bytes).
    case dhex
    /// Tier 2 (`0x006E`, `34` bytes carrying null-terminated `username`).
    case ard10(username: String)
    /// Tier 3/4 (`0x0001`, `2` bytes for Classic ANA 3.x / 4.0 / Classic ARD).
    case classic
}

/// Decoded `0x7D01` authentication challenge reply from an agent (body inside `0x0000` reply).
public enum ANAAuthChallengeReply: Sendable, Equatable {
    /// Tier 1 (`0x012D` `"DHEX"`, `88`-byte body): generator `g` (`23`) + 64-byte server DH public key `Mb`.
    case dhex(generator: UInt32, serverPublicKey: Data)
    /// Tier 2 (`0x006E`, `12`-byte body): 2-byte `crypt()` salt + 8-byte challenge.
    case ard10(salt: [UInt8], challenge: Data)
    /// Tier 3/4 (`6`-byte body): `protocolVersion` (`100` for ANA 4.0/Classic ARD or `1` for ANA 3.x) + 32-bit challenge.
    case classic(version: UInt16, challenge: UInt32)
    /// Error status (e.g. `-6411` unsupported auth tier, `-6410` locked out / no password set).
    case error(ANAStatusCode)
}

/// Decoded `0x7D00` login request payload across all 4 authentication tiers.
public enum ANAAuthLoginRequest: Sendable, Equatable {
    /// Tier 1 ARD 1.2 `"DHEX"` (`226` bytes = `0xE2`): 64 B `Ma`, 128 B AES-128-ECB(user[64]+pass[64]), 32 B Pascal admin name.
    case dhex(clientPublicKey: Data, encryptedCredentials: Data, adminName: String)
    /// Tier 2 ARD 1.0 (`100` bytes = `0x64`): Pascal user, 20 B SHA-1, Pascal admin name, AT/IP addrs.
    case ard10(username: String, sha1Digest: Data, adminName: String, adminAppleTalk: UInt32, adminIPv4: UInt32)
    /// Tier 3/4 Classic (`68` bytes with `"Mike"` or `64` bytes without): 4 candidate `Hash32` responses + admin info.
    case classic(
        candidateHashes: [UInt32],
        adminName: String,
        adminAppleTalk: UInt32,
        adminIPv4: UInt32,
        hasMikeTrailer: Bool
    )
}

/// The Mac's answer to a login, the same for all four ways to log in.
///
/// It has 56 bytes and answers `0x7D00` inside a `0x0000` reply (`ARD Agent` `FUN_0000584c`, `PROC_600.bin`
/// `FUN_10001888`).
public struct ANALoginReply: Sendable, Equatable {
    /// Status code (`0x0000` = OK; non-zero = rejection).
    public let status: ANAStatusCode
    /// Winning candidate `Hash32` response echoed back in Classic tiers (`0` in DHEX).
    public let matchedAuthHash: UInt32
    /// Client AppleTalk address (`network`, `node`, `socket = 0x27`; `0.0.39` on OS X IP-only).
    public let appleTalkAddress: AppleTalkAddress
    /// Client IPv4 address (`UInt32` BE).
    public let ipv4Address: UInt32
    /// Client 6-byte Ethernet MAC address.
    public let macAddress: [UInt8]
    /// Client AppleTalk zone name (Pascal `Str31`, empty on single-zone/OS X).
    public let zoneName: String
    /// Raw 16-bit capability flags (bit 0: AT/config, bit 1: IP capable, bit 2: WoL/prefs,
    /// bit 3: Power Manager, bit 4: OS X 10.2+, bits 11..15: IPv4 subnet host-bit count).
    public let capabilityFlags: UInt16

    public init(
        status: ANAStatusCode = .ok,
        matchedAuthHash: UInt32 = 0,
        appleTalkAddress: AppleTalkAddress = AppleTalkAddress(network: 0, node: 0, socket: ANAConstants.ddpSocket),
        ipv4Address: UInt32 = 0,
        macAddress: [UInt8] = [0, 0, 0, 0, 0, 0],
        zoneName: String = "",
        capabilityFlags: UInt16 = 0x0003
    ) {
        self.status = status
        self.matchedAuthHash = matchedAuthHash
        self.appleTalkAddress = appleTalkAddress
        self.ipv4Address = ipv4Address
        self.macAddress = macAddress
        self.zoneName = zoneName
        self.capabilityFlags = capabilityFlags
    }

    /// Whether the workstation reports IP/UDP capability (bit 1).
    public var supportsIP: Bool { (capabilityFlags & 0x0002) != 0 }
    /// Whether the workstation reports Power Manager / Wake support (bit 3).
    public var supportsPowerManager: Bool { (capabilityFlags & 0x0008) != 0 }
    /// Whether the workstation reports Mac OS X 10.2+ ARD 1.2 (bit 4).
    public var isMacOSX: Bool { (capabilityFlags & 0x0010) != 0 }
    /// IPv4 subnet host-bit count encoded in bits `11..15` (`capabilityFlags >> 11`).
    public var subnetHostBits: Int { Int((capabilityFlags >> 11) & 0x1F) }
}

// MARK: - Codec

extension ANAWireCodec {

    // MARK: - Authentication Handshake (`0x7D01` & `0x7D00`)

    /// Encode a `0x7D01` authentication challenge request for any tier
    /// (`Remote Desktop` `FUN_0000b08c @ 0x0000b08c`).
    public static func encodeAuthChallengeRequest(_ request: ANAAuthChallengeRequest) -> Data {
        switch request {
        case .dhex:
            // Tier 1 ARD 1.2: 24 B = [0x01, 0x2D] + "DHEX" + 18 zero bytes.
            var out = Data(repeating: 0, count: 24)
            out[0] = 0x01
            out[1] = 0x2D
            out.replaceSubrange(2..<6, with: ANAConstants.dhexTag)
            return out

        case .ard10(let username):
            // Tier 2 ARD 1.0: 34 B = [0x00, 0x6E] + 32 B null-padded C-string username.
            var out = Data(repeating: 0, count: 34)
            out[0] = 0x00
            out[1] = 0x6E
            writeCString(username, into: &out, at: 2, maxLength: 32)
            return out

        case .classic:
            // Tier 3/4 Classic ANA 3.x/4.0 & Classic ARD: 2 B = [0x00, 0x01].
            return Data([0x00, 0x01])
        }
    }

    /// Decode a `0x7D01` reply body (after stripping the 2-byte `echoedOpcode` from `0x0000`).
    public static func decodeAuthChallengeReply(_ body: Data, requested: ANAAuthChallengeRequest) throws -> ANAAuthChallengeReply {
        guard body.count >= 2 else {
            throw ANAWireError.truncatedData(expected: 2, available: body.count)
        }
        let firstWord = readBE16(body, at: 0)
        let signedFirst = Int16(bitPattern: firstWord)
        if body.count == 2 || signedFirst < 0 {
            return .error(ANAStatusCode(rawValue: signedFirst))
        }

        switch requested {
        case .dhex:
            guard body.count >= 70 else {
                throw ANAWireError.truncatedData(expected: 70, available: body.count)
            }
            guard firstWord == 0 else {
                return .error(ANAStatusCode(rawValue: signedFirst))
            }
            let g = readBE32(body, at: 2)
            let pub = Data(body[(body.startIndex + 6)..<(body.startIndex + 70)])
            return .dhex(generator: g, serverPublicKey: pub)

        case .ard10:
            guard body.count >= 12 else {
                throw ANAWireError.truncatedData(expected: 12, available: body.count)
            }
            guard firstWord == 0x006E else {
                return .error(ANAStatusCode(rawValue: signedFirst))
            }
            let salt = [body[body.startIndex + 2], body[body.startIndex + 3]]
            let ch = Data(body[(body.startIndex + 4)..<(body.startIndex + 12)])
            return .ard10(salt: salt, challenge: ch)

        case .classic:
            guard body.count >= 6 else {
                throw ANAWireError.truncatedData(expected: 6, available: body.count)
            }
            guard firstWord == 100 || firstWord == 1 else {
                return .error(ANAStatusCode(rawValue: signedFirst))
            }
            let challenge = readBE32(body, at: 2)
            return .classic(version: firstWord, challenge: challenge)
        }
    }

    /// Build the 128-byte plaintext credential block (`username[64] || password[64]`, null-padded)
    /// and encrypt it in AES-128-ECB (8 × 16-byte blocks) for ARD 1.2 `0x7D00` (`FUN_0000b08c`).
    public static func encryptDHEXCredentials(
        username: String,
        password: String,
        cipher: ANACrypto.AES128ECB
    ) throws -> Data {
        var plain = Data(repeating: 0, count: 128)
        writeCString(username, into: &plain, at: 0, maxLength: 64)
        writeCString(password, into: &plain, at: 64, maxLength: 64)
        guard let encrypted = cipher.encryptECB(plain) else {
            throw ANAWireError.cryptoError("AES-128-ECB encryption of DHEX credentials failed")
        }
        return encrypted
    }

    /// Encode a `0x7D00` login request across all 4 authentication tiers
    /// (`Remote Desktop` `FUN_0000b08c`, `PROC_600.bin` `FUN_10001888`).
    public static func encodeAuthLoginRequest(_ request: ANAAuthLoginRequest) -> Data {
        switch request {
        case .dhex(let clientPub, let encCreds, let adminName):
            // 226 B (`0xE2`): [0..63] Ma, [64..65] 0, [66..193] 128 B AES-128-ECB, [194..225] Str31 adminName.
            var out = Data(repeating: 0, count: 226)
            let pub = [UInt8](clientPub.prefix(64))
            let pad = 64 - pub.count
            for i in 0..<pub.count { out[pad + i] = pub[i] }
            let credBytes = [UInt8](encCreds.prefix(128))
            for i in 0..<credBytes.count { out[66 + i] = credBytes[i] }
            writePascalStr31(adminName, into: &out, at: 194)
            return out

        case .ard10(let username, let sha1Digest, let adminName, let atAddr, let ipAddr):
            // 100 B (`0x64`): [0..31] Str31 user, [32..51] 20 B SHA-1, [52..83] Str31 admin, [84..87] AT, [88..91] IP, [92..99] 0.
            var out = Data(repeating: 0, count: 100)
            writePascalStr31(username, into: &out, at: 0)
            let digestBytes = [UInt8](sha1Digest.prefix(20))
            for i in 0..<digestBytes.count { out[32 + i] = digestBytes[i] }
            writePascalStr31(adminName, into: &out, at: 52)
            writeBE32(&out, at: 84, atAddr)
            writeBE32(&out, at: 88, ipAddr)
            return out

        case .classic(let candidates, let adminName, let atAddr, let ipAddr, let hasMike):
            // 68 B (`0x44`) with "Mike" trailer for v100, or 64 B (`0x40`) for ANA 3.x v1.
            var out = Data(repeating: 0, count: hasMike ? 68 : 64)
            for i in 0..<min(4, candidates.count) {
                writeBE32(&out, at: i * 4, candidates[i])
            }
            writePascalStr31(adminName, into: &out, at: 16)
            writeBE32(&out, at: 48, atAddr)
            writeBE32(&out, at: 52, ipAddr)
            if hasMike {
                out.replaceSubrange(64..<68, with: ANAConstants.classicV100Trailer)
            }
            return out
        }
    }

    /// Decode the 56-byte (`0x38`) `0x7D00` login reply body (or 2-byte error status).
    public static func decodeLoginReply(_ body: Data) throws -> ANALoginReply {
        guard body.count >= 2 else {
            throw ANAWireError.truncatedData(expected: 2, available: body.count)
        }
        let status = ANAStatusCode(rawValue: Int16(bitPattern: readBE16(body, at: 0)))
        if body.count < 56 {
            return ANALoginReply(status: status)
        }
        let matched = readBE32(body, at: 2)
        let atNet = readBE16(body, at: 6)
        let atNode = body[body.startIndex + 8]
        let atSock = body[body.startIndex + 9]
        let ipv4 = readBE32(body, at: 10)
        let mac = Array(body[(body.startIndex + 14)..<(body.startIndex + 20)])
        let zone = readPascalStr31(body, at: 22)
        let caps = readBE16(body, at: 54)
        return ANALoginReply(
            status: status,
            matchedAuthHash: matched,
            appleTalkAddress: AppleTalkAddress(network: atNet, node: atNode, socket: atSock),
            ipv4Address: ipv4,
            macAddress: mac,
            zoneName: zone,
            capabilityFlags: caps
        )
    }
}
