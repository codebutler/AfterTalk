// DHXAuth.swift
// AFPProtocol
//
// Diffie-Hellman Exchange 2 (DHX2) and DHCAST128 (DHX) User Authentication Methods
// per Apple Filing Protocol 3.x specification and Netatalk uams_dhx2_pam.c / uams_dhx_pam.c.
//
// Both UAMs use CAST-128 (CAST5) in CBC mode with Apple's fixed 8-byte IVs:
//   - Client -> Server (C2SIV): "LWallace" (4C 57 61 6C 6C 61 63 65)
//   - Server -> Client (S2CIV): "CJalbert" (43 4A 61 6C 62 65 72 74)

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

#if canImport(Security)
import Security
#endif

import Utilities

/// Shared constants and cryptographic helpers for DHX2 and DHCAST128.
public enum DHXConstants {
    /// Client-to-server CAST-128-CBC initialization vector: `"LWallace"` (8 bytes).
    public static let c2sIV: [UInt8] = [0x4C, 0x57, 0x61, 0x6C, 0x6C, 0x61, 0x63, 0x65]

    /// Server-to-client CAST-128-CBC initialization vector: `"CJalbert"` (8 bytes).
    public static let s2cIV: [UInt8] = [0x43, 0x4A, 0x61, 0x6C, 0x62, 0x65, 0x72, 0x74]

    /// Fixed 128-bit Sophie Germain prime `p` for DHCAST128 (Apple AFP Security spec / Netatalk).
    public static let dhcast128PrimeBytes: [UInt8] = [
        0xBA, 0x28, 0x73, 0xDF, 0xB0, 0x60, 0x57, 0xD4,
        0x3F, 0x20, 0x24, 0x74, 0x4C, 0xEE, 0xE7, 0x5B,
    ]

    /// Fixed generator `g = 7` for DHCAST128.
    public static let dhcast128Generator: UInt64 = 7

    /// DHX2 password field length (256 bytes, NUL-terminated and zero-padded).
    public static let dhx2PasswordLength = 256

    /// DHCAST128 password field length (64 bytes, zero-padded).
    public static let dhcast128PasswordLength = 64

    /// Nonce length in bytes (16 bytes / 128 bits).
    public static let nonceLength = 16

    /// Generate `count` cryptographically secure random bytes.
    static func secureRandomBytes(count: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var filled = false
        #if canImport(Security)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess {
            filled = true
        }
        #endif
        if !filled {
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices {
                bytes[i] = rng.next()
            }
        }
        return bytes
    }

    /// Generate a random private exponent `Ra` in `[2, p - 2]` of `byteLength` bytes.
    static func randomPrivateExponent(byteLength: Int, modulus p: BigUInt) -> BigUInt {
        let two = BigUInt(2)
        let pMinusTwo = p.subtracting(two)
        for _ in 0..<16 {
            var raw = secureRandomBytes(count: byteLength)
            defer { raw.zeroFill() }
            // Clear top bit to stay strictly below p for full-bit-width primes while retaining high entropy
            if !raw.isEmpty {
                raw[0] &= 0x7F
            }
            let candidate = BigUInt(bigEndianBytes: raw).remainder(dividingBy: pMinusTwo)
            if candidate >= two {
                return candidate
            }
        }
        return two
    }

    /// Constant-time equality comparison for equal-length byte arrays.
    static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[i] ^ rhs[i]
        }
        return diff == 0
    }

    /// Encode a password string to bytes for DHX2/DHCAST128.
    /// Uses UTF-8 for AFP 3.x and MacRoman (with UTF-8 fallback) for AFP 2.x.
    public static func encodePasswordBytes(_ password: String, useUTF8: Bool) -> [UInt8] {
        if useUTF8 {
            return Array(password.utf8)
        }
        if let macRoman = MacRomanCodec.encode(password) {
            return Array(macRoman)
        }
        return Array(password.utf8)
    }
}

// MARK: - DHX2 Authentication ("DHX2")

/// Pure, testable cryptographic state machine for AFP `"DHX2"` UAM.
public enum DHX2Auth {
    /// Minimum accepted prime size in bytes (512 bits per Apple AFP 3.x spec).
    public static let minKeyLength = 64
    /// Maximum accepted prime size in bytes (8192 bits) to bound memory/CPU on untrusted input.
    public static let maxKeyLength = 1024

    /// Parsed server challenge from Stage 1 (`FPLogin` / `FPLoginExt` authContinue reply).
    public struct Stage1Challenge: Sendable, Equatable {
        public let id: UInt16
        public let g: UInt32
        public let keyLength: Int
        public let p: [UInt8]
        public let mb: [UInt8]

        public init(id: UInt16, g: UInt32, keyLength: Int, p: [UInt8], mb: [UInt8]) {
            self.id = id
            self.g = g
            self.keyLength = keyLength
            self.p = p
            self.mb = mb
        }
    }

    /// Ephemeral client session state for a single DHX2 handshake.
    public struct Session: Sendable {
        public let id: UInt16
        public let keyLength: Int
        public let ma: [UInt8]
        public var sessionKey: [UInt8]   // 16-byte K = MD5(Mb^Ra mod p padded to keyLength)
        public let clientNonce: [UInt8]  // 16 bytes

        public mutating func zeroFill() {
            sessionKey.zeroFill()
        }
    }

    /// Parse and validate Stage 1 reply: `ID(2) | g(4) | len(2) | p(len) | Mb(len)`.
    public static func parseStage1Reply(_ payload: Data) throws -> Stage1Challenge {
        guard payload.count >= 8 else {
            throw AFPError.protocolError("Invalid DHX2 stage 1 reply (got \(payload.count) bytes, need at least 8)")
        }
        let base = payload.startIndex
        let id = (UInt16(payload[base]) << 8) | UInt16(payload[base + 1])
        let g =
            (UInt32(payload[base + 2]) << 24) |
            (UInt32(payload[base + 3]) << 16) |
            (UInt32(payload[base + 4]) << 8) |
            UInt32(payload[base + 5])
        let keyLength = Int((UInt16(payload[base + 6]) << 8) | UInt16(payload[base + 7]))

        guard keyLength >= minKeyLength && keyLength <= maxKeyLength else {
            throw AFPError.protocolError("Invalid DHX2 prime length \(keyLength) bytes (expected \(minKeyLength)...\(maxKeyLength))")
        }

        let required = 8 + keyLength * 2
        guard payload.count >= required else {
            throw AFPError.protocolError("Truncated DHX2 stage 1 reply (got \(payload.count) bytes, need \(required))")
        }

        let pStart = base + 8
        let mbStart = pStart + keyLength
        let pBytes = Array(payload[pStart..<mbStart])
        let mbBytes = Array(payload[mbStart..<(mbStart + keyLength)])

        let p = BigUInt(bigEndianBytes: pBytes)
        let gVal = BigUInt(UInt64(g))
        let mb = BigUInt(bigEndianBytes: mbBytes)
        let two = BigUInt(2)

        guard p > two && p.isOdd else {
            throw AFPError.protocolError("Invalid DHX2 prime modulus p")
        }
        guard gVal >= two && gVal < p else {
            throw AFPError.protocolError("Invalid DHX2 generator g=\(g)")
        }
        let pMinusOne = p.subtracting(BigUInt(1))
        guard mb >= two && mb < pMinusOne else {
            throw AFPError.protocolError("Invalid DHX2 server public key Mb")
        }

        return Stage1Challenge(id: id, g: g, keyLength: keyLength, p: pBytes, mb: mbBytes)
    }

    /// Perform Diffie-Hellman key agreement and derive `K = MD5(Mb^Ra mod p)` (zero-padded to `keyLength`).
    /// Pass `privateKey` / `clientNonce` only for deterministic tests; production callers omit them.
    public static func createSession(
        from challenge: Stage1Challenge,
        privateKey: [UInt8]? = nil,
        clientNonce: [UInt8]? = nil
    ) throws -> Session {
        let p = BigUInt(bigEndianBytes: challenge.p)
        let g = BigUInt(UInt64(challenge.g))
        let mb = BigUInt(bigEndianBytes: challenge.mb)

        var ra: BigUInt
        if let privateKey {
            ra = BigUInt(bigEndianBytes: privateKey)
        } else {
            ra = DHXConstants.randomPrivateExponent(byteLength: challenge.keyLength, modulus: p)
        }
        defer { ra.zeroFill() }

        let ma = g.modularPow(ra, modulus: p).bigEndianBytes(paddedTo: challenge.keyLength)

        var sharedInt = mb.modularPow(ra, modulus: p)
        var sharedBytes = sharedInt.bigEndianBytes(paddedTo: challenge.keyLength)
        defer {
            sharedInt.zeroFill()
            sharedBytes.zeroFill()
        }

        let sessionKey = MD5Hash.hash(sharedBytes)

        let nonce: [UInt8]
        if let clientNonce {
            guard clientNonce.count == DHXConstants.nonceLength else {
                throw AFPError.protocolError("Invalid DHX2 client nonce length \(clientNonce.count)")
            }
            nonce = clientNonce
        } else {
            var generated = DHXConstants.secureRandomBytes(count: DHXConstants.nonceLength)
            // Avoid 0xFFFF...FFFF carry overflow in servers using unsigned MPI print for nonce+1
            generated[0] &= 0x7F
            nonce = generated
        }

        return Session(
            id: challenge.id,
            keyLength: challenge.keyLength,
            ma: ma,
            sessionKey: sessionKey,
            clientNonce: nonce
        )
    }

    /// Build Stage 2 encrypted client nonce: `CAST-128-CBC(K, C2SIV, clientNonce)`.
    public static func encryptClientNonce(for session: Session) throws -> [UInt8] {
        try CAST128.encryptCBC(session.clientNonce, key: session.sessionKey, iv: DHXConstants.c2sIV)
    }

    /// Decrypt and verify Stage 2 reply: `ID2(2) | CAST-128-CBC(K, S2CIV, clientNonce+1[16] || serverNonce[16])`.
    /// Returns `(id2, serverNonce)` if verification succeeds; throws `AFPError.authenticationFailed` on mismatch.
    public static func processStage2Reply(
        _ payload: Data,
        session: Session
    ) throws -> (id: UInt16, serverNonce: [UInt8]) {
        guard payload.count >= 34 else {
            throw AFPError.protocolError("Invalid DHX2 stage 2 reply (got \(payload.count) bytes, need 34)")
        }
        let base = payload.startIndex
        let id2 = (UInt16(payload[base]) << 8) | UInt16(payload[base + 1])
        let expectedID2 = session.id &+ 1
        guard id2 == expectedID2 else {
            throw AFPError.authenticationFailed("DHX2 continuation ID mismatch (got \(id2), expected \(expectedID2))")
        }

        let ciphertext = Array(payload[(base + 2)..<(base + 34)])
        var decrypted = try CAST128.decryptCBC(ciphertext, key: session.sessionKey, iv: DHXConstants.s2cIV)
        defer { decrypted.zeroFill() }

        let returnedClientNoncePlus1 = Array(decrypted[0..<16])
        let expectedClientNoncePlus1 = BigUInt.incrementBigEndian128(session.clientNonce)
        guard DHXConstants.constantTimeEqual(returnedClientNoncePlus1, expectedClientNoncePlus1) else {
            throw AFPError.authenticationFailed("DHX2 server failed client nonce verification")
        }

        let serverNonce = Array(decrypted[16..<32])
        return (id: id2, serverNonce: serverNonce)
    }

    /// Build Stage 3 encrypted credentials: `CAST-128-CBC(K, C2SIV, serverNonce+1[16] || password[256])`.
    /// Password is NUL-terminated and zero-padded to 256 bytes (at most 255 password bytes per Netatalk/Apple spec).
    public static func encryptCredentials(
        serverNonce: [UInt8],
        passwordBytes: [UInt8],
        session: Session
    ) throws -> [UInt8] {
        guard serverNonce.count == DHXConstants.nonceLength else {
            throw AFPError.protocolError("Invalid DHX2 server nonce length \(serverNonce.count)")
        }

        var plaintext = [UInt8](repeating: 0, count: DHXConstants.nonceLength + DHXConstants.dhx2PasswordLength)
        defer { plaintext.zeroFill() }

        let serverNoncePlus1 = BigUInt.incrementBigEndian128(serverNonce)
        for i in 0..<DHXConstants.nonceLength {
            plaintext[i] = serverNoncePlus1[i]
        }

        // Netatalk requires a NUL byte within the 256-byte buffer (memchr(..., '\0', 256))
        let copyLen = min(passwordBytes.count, DHXConstants.dhx2PasswordLength - 1)
        for i in 0..<copyLen {
            plaintext[DHXConstants.nonceLength + i] = passwordBytes[i]
        }

        return try CAST128.encryptCBC(plaintext, key: session.sessionKey, iv: DHXConstants.c2sIV)
    }
}

// MARK: - DHCAST128 Authentication ("DHCAST128")

/// Pure, testable cryptographic state machine for AFP `"DHCAST128"` (DHX) UAM.
public enum DHCAST128Auth {
    public static let keyLength = 16

    /// Ephemeral client session state for a single DHCAST128 handshake.
    public struct Session: Sendable {
        var privateKey: BigUInt
        public let ma: [UInt8]  // 16 bytes

        public mutating func zeroFill() {
            privateKey.zeroFill()
        }
    }

    /// Parsed server reply from Stage 1 (`FPLogin` / `FPLoginExt` authContinue reply).
    public struct Stage1Reply: Sendable, Equatable {
        public let id: UInt16
        public let mb: [UInt8]              // 16 bytes
        public let encryptedBlock: [UInt8]  // 32 bytes: CAST-128-CBC(K, S2CIV, serverNonce[16] || serverSig[16])

        public init(id: UInt16, mb: [UInt8], encryptedBlock: [UInt8]) {
            self.id = id
            self.mb = mb
            self.encryptedBlock = encryptedBlock
        }
    }

    /// Create a DHCAST128 client session with `Ra` and public key `Ma = 7^Ra mod p` (16 bytes).
    /// Pass `privateKey` only for deterministic tests; production callers omit it.
    public static func createSession(privateKey: [UInt8]? = nil) -> Session {
        let p = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let g = BigUInt(DHXConstants.dhcast128Generator)

        let ra: BigUInt
        if let privateKey {
            ra = BigUInt(bigEndianBytes: privateKey)
        } else {
            ra = DHXConstants.randomPrivateExponent(byteLength: keyLength, modulus: p)
        }

        let ma = g.modularPow(ra, modulus: p).bigEndianBytes(paddedTo: keyLength)
        return Session(privateKey: ra, ma: ma)
    }

    /// Parse Stage 1 reply: `ID(2) | Mb(16) | encryptedBlock(32)`.
    public static func parseStage1Reply(_ payload: Data) throws -> Stage1Reply {
        guard payload.count >= 50 else {
            throw AFPError.protocolError("Invalid DHCAST128 stage 1 reply (got \(payload.count) bytes, need 50)")
        }
        let base = payload.startIndex
        let id = (UInt16(payload[base]) << 8) | UInt16(payload[base + 1])
        let mb = Array(payload[(base + 2)..<(base + 18)])
        let encryptedBlock = Array(payload[(base + 18)..<(base + 50)])

        let p = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let mbVal = BigUInt(bigEndianBytes: mb)
        guard mbVal >= BigUInt(2) && mbVal < p.subtracting(BigUInt(1)) else {
            throw AFPError.protocolError("Invalid DHCAST128 server public key Mb")
        }

        return Stage1Reply(id: id, mb: mb, encryptedBlock: encryptedBlock)
    }

    /// Derive `K = Mb^Ra mod p` (16 bytes, NOT MD5-hashed), decrypt the server's nonce,
    /// and encrypt `serverNonce+1[16] || password[64]` (80 bytes) for Stage 2 `FPLoginCont`.
    public static func encryptStage2Credentials(
        reply: Stage1Reply,
        passwordBytes: [UInt8],
        session: Session
    ) throws -> [UInt8] {
        let p = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let mb = BigUInt(bigEndianBytes: reply.mb)

        var sharedInt = mb.modularPow(session.privateKey, modulus: p)
        var sessionKey = sharedInt.bigEndianBytes(paddedTo: keyLength)
        defer {
            sharedInt.zeroFill()
            sessionKey.zeroFill()
        }

        var decrypted = try CAST128.decryptCBC(reply.encryptedBlock, key: sessionKey, iv: DHXConstants.s2cIV)
        defer { decrypted.zeroFill() }

        let serverNonce = Array(decrypted[0..<DHXConstants.nonceLength])
        let serverNoncePlus1 = BigUInt.incrementBigEndian128(serverNonce)

        var plaintext = [UInt8](repeating: 0, count: DHXConstants.nonceLength + DHXConstants.dhcast128PasswordLength)
        defer { plaintext.zeroFill() }

        for i in 0..<DHXConstants.nonceLength {
            plaintext[i] = serverNoncePlus1[i]
        }
        let copyLen = min(passwordBytes.count, DHXConstants.dhcast128PasswordLength)
        for i in 0..<copyLen {
            plaintext[DHXConstants.nonceLength + i] = passwordBytes[i]
        }

        return try CAST128.encryptCBC(plaintext, key: sessionKey, iv: DHXConstants.c2sIV)
    }
}
