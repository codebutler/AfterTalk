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
public import FoundationEssentials
#else
public import Foundation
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
        if unsafe SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess {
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

    // MARK: - Server Operations

    /// Default 1024-bit safe prime (`p = 2q + 1`, 128 bytes): the Second Oakley Group of
    /// RFC 2409 section 6.2, the size Netatalk's `uams_dhx2` uses by default. The 512-bit prime
    /// used before could be broken for every session after one precomputation.
    public static let defaultServerPrimeBytes: [UInt8] = {
        let words: [UInt64] = [
            0xFFFF_FFFF_FFFF_FFFF, 0xC90F_DAA2_2168_C234,
            0xC4C6_628B_80DC_1CD1, 0x2902_4E08_8A67_CC74,
            0x020B_BEA6_3B13_9B22, 0x514A_0879_8E34_04DD,
            0xEF95_19B3_CD3A_431B, 0x302B_0A6D_F25F_1437,
            0x4FE1_356D_6D51_C245, 0xE485_B576_625E_7EC6,
            0xF44C_42E9_A637_ED6B, 0x0BFF_5CB6_F406_B7ED,
            0xEE38_6BFB_5A89_9FA5, 0xAE9F_2411_7C4B_1FE6,
            0x4928_6651_ECE6_5381, 0xFFFF_FFFF_FFFF_FFFF,
        ]
        var bytes: [UInt8] = []
        bytes.reserveCapacity(words.count * 8)
        for word in words {
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8((word >> shift) & 0xFF))
            }
        }
        return bytes
    }()

    /// Default generator (smallest primitive root mod ``defaultServerPrimeBytes``).
    public static let defaultServerGenerator: UInt32 = 5

    /// Exact Stage 2 encrypted client-nonce size (16 bytes).
    public static let stage2EncryptedNonceLength = DHXConstants.nonceLength

    /// Exact Stage 2 server reply size (`ID2(2) + CAST128-CBC(32)` = 34 bytes).
    public static let stage2ReplyLength = 2 + DHXConstants.nonceLength * 2

    /// Exact Login Stage 3 ciphertext size (`serverNonce+1[16] || password[256]` = 272 bytes).
    public static let loginStage3CiphertextLength = DHXConstants.nonceLength + DHXConstants.dhx2PasswordLength

    /// Exact `FPChangePassword` Stage 3 ciphertext size (`serverNonce+1[16] || newPwd[256] || oldPwd[256]` = 528 bytes).
    public static let changePasswordStage3CiphertextLength =
        DHXConstants.nonceLength + DHXConstants.dhx2PasswordLength * 2

    /// Ephemeral server state after Stage 1 (`FPLogin`/`FPLoginExt` or `FPChangePassword` RT 1).
    /// Holds the server's DH private exponent `Rb` and modulus `p` until Stage 2 arrives.
    public struct ServerStage1Session: Sendable {
        public let id: UInt16
        public let keyLength: Int
        public let primeBytes: [UInt8]
        var privateKey: BigUInt

        public mutating func zeroFill() {
            privateKey.zeroFill()
        }
    }

    /// Ephemeral server state after Stage 2 (`FPLoginCont` RT 1 or `FPChangePassword` RT 2).
    /// Holds the derived 16-byte CAST-128 key `K = MD5(Ma^Rb mod p)` and `serverNonce`.
    public struct ServerStage2Session: Sendable {
        public let id: UInt16
        public var sessionKey: [UInt8]
        public var serverNonce: [UInt8]

        public init(id: UInt16, sessionKey: [UInt8], serverNonce: [UInt8]) {
            self.id = id
            self.sessionKey = sessionKey
            self.serverNonce = serverNonce
        }

        public mutating func zeroFill() {
            sessionKey.zeroFill()
            serverNonce.zeroFill()
        }
    }

    /// Generate a DHX2 server Stage 1 challenge (`ID(2) | g(4) | len(2) | p(len) | Mb(len)`).
    ///
    /// Per *Apple Filing Protocol Reference* (AFP 3.1+ DHX2 UAM) and Netatalk `uams_dhx2`:
    /// - Selects a safe prime `p` (`keyLength` in `64...1024`) and generator `g`.
    /// - Computes `Mb = g^Rb mod p` left-zero-padded to `keyLength`.
    /// - Pass `serverPrivateKey` only for deterministic unit tests.
    public static func createServerChallenge(
        id: UInt16,
        primeBytes: [UInt8] = defaultServerPrimeBytes,
        generator: UInt32 = defaultServerGenerator,
        serverPrivateKey: [UInt8]? = nil
    ) throws -> (session: ServerStage1Session, replyPayload: Data) {
        let keyLength = primeBytes.count
        guard keyLength >= minKeyLength && keyLength <= maxKeyLength else {
            throw AFPError.protocolError("Invalid DHX2 server prime length \(keyLength)")
        }
        let p = BigUInt(bigEndianBytes: primeBytes)
        let g = BigUInt(UInt64(generator))
        guard p > BigUInt(2) && p.isOdd, g >= BigUInt(2) && g < p else {
            throw AFPError.protocolError("Invalid DHX2 prime or generator")
        }

        let rb: BigUInt
        if let serverPrivateKey {
            rb = BigUInt(bigEndianBytes: serverPrivateKey)
        } else {
            rb = DHXConstants.randomPrivateExponent(byteLength: keyLength, modulus: p)
        }

        let mb = g.modularPow(rb, modulus: p).bigEndianBytes(paddedTo: keyLength)

        var reply = Data(capacity: 8 + keyLength * 2)
        reply.append(UInt8((id >> 8) & 0xFF))
        reply.append(UInt8(id & 0xFF))
        reply.append(UInt8((generator >> 24) & 0xFF))
        reply.append(UInt8((generator >> 16) & 0xFF))
        reply.append(UInt8((generator >> 8) & 0xFF))
        reply.append(UInt8(generator & 0xFF))
        reply.append(UInt8((keyLength >> 8) & 0xFF))
        reply.append(UInt8(keyLength & 0xFF))
        reply.append(contentsOf: primeBytes)
        reply.append(contentsOf: mb)

        let session = ServerStage1Session(id: id, keyLength: keyLength, primeBytes: primeBytes, privateKey: rb)
        return (session: session, replyPayload: reply)
    }

    /// Process DHX2 client Stage 2 (`Ma(keyLen) | CAST128-CBC(K, C2SIV, clientNonce[16])`)
    /// and build the 34-byte Stage 2 reply (`ID2(2) | CAST128-CBC(K, S2CIV, (clientNonce+1)[16] || serverNonce[16])`).
    ///
    /// Per *Apple Filing Protocol Reference* (DHX2 UAM) and Netatalk `uams_dhx2`:
    /// - Validates `2 <= Ma < p - 1`.
    /// - Derives `K = MD5(Ma^Rb mod p padded to keyLength)`.
    /// - Increments `id` by 1 (`id2 = stage1.id &+ 1`).
    public static func processClientStage2(
        clientMa: [UInt8],
        encryptedClientNonce: [UInt8],
        stage1: ServerStage1Session,
        serverNonce: [UInt8]? = nil
    ) throws -> (session: ServerStage2Session, replyPayload: Data) {
        guard clientMa.count == stage1.keyLength,
              encryptedClientNonce.count == stage2EncryptedNonceLength else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        let p = BigUInt(bigEndianBytes: stage1.primeBytes)
        let ma = BigUInt(bigEndianBytes: clientMa)
        guard ma >= BigUInt(2) && ma < p.subtracting(BigUInt(1)) else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        var sharedInt = ma.modularPow(stage1.privateKey, modulus: p)
        var sharedBytes = sharedInt.bigEndianBytes(paddedTo: stage1.keyLength)
        defer {
            sharedInt.zeroFill()
            sharedBytes.zeroFill()
        }
        let sessionKey = MD5Hash.hash(sharedBytes)

        var clientNonce = try CAST128.decryptCBC(encryptedClientNonce, key: sessionKey, iv: DHXConstants.c2sIV)
        defer { clientNonce.zeroFill() }

        let clientNoncePlus1 = BigUInt.incrementBigEndian128(clientNonce)

        let nonce: [UInt8]
        if let serverNonce {
            guard serverNonce.count == DHXConstants.nonceLength else {
                throw AFPError.protocolError("Invalid DHX2 server nonce length \(serverNonce.count)")
            }
            nonce = serverNonce
        } else {
            var generated = DHXConstants.secureRandomBytes(count: DHXConstants.nonceLength)
            generated[0] &= 0x7F
            nonce = generated
        }

        var plaintext = [UInt8](repeating: 0, count: DHXConstants.nonceLength * 2)
        defer { plaintext.zeroFill() }
        for i in 0..<DHXConstants.nonceLength {
            plaintext[i] = clientNoncePlus1[i]
            plaintext[DHXConstants.nonceLength + i] = nonce[i]
        }

        let encryptedBlock = try CAST128.encryptCBC(plaintext, key: sessionKey, iv: DHXConstants.s2cIV)
        let id2 = stage1.id &+ 1

        var reply = Data(capacity: stage2ReplyLength)
        reply.append(UInt8((id2 >> 8) & 0xFF))
        reply.append(UInt8(id2 & 0xFF))
        reply.append(contentsOf: encryptedBlock)

        let session = ServerStage2Session(id: id2, sessionKey: sessionKey, serverNonce: nonce)
        return (session: session, replyPayload: reply)
    }

    /// Decrypt and verify DHX2 Login Stage 3 ciphertext (`272` bytes):
    /// `CAST128-CBC(K, C2SIV, (serverNonce+1)[16] || password[256])`.
    ///
    /// Returns the password bytes up to the first NUL byte. Throws `kFPUserNotAuth (-5023)`
    /// if the returned nonce does not match `serverNonce + 1`.
    public static func decryptClientLoginStage3(
        ciphertext: [UInt8],
        session: ServerStage2Session
    ) throws -> [UInt8] {
        guard ciphertext.count == loginStage3CiphertextLength else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        var decrypted = try CAST128.decryptCBC(ciphertext, key: session.sessionKey, iv: DHXConstants.c2sIV)
        defer { decrypted.zeroFill() }

        let expectedNoncePlus1 = BigUInt.incrementBigEndian128(session.serverNonce)
        let returnedNoncePlus1 = Array(decrypted[0..<DHXConstants.nonceLength])
        guard DHXConstants.constantTimeEqual(returnedNoncePlus1, expectedNoncePlus1) else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        let pwdSlice = decrypted[DHXConstants.nonceLength..<loginStage3CiphertextLength]
        let end = pwdSlice.firstIndex(of: 0) ?? pwdSlice.endIndex
        return Array(pwdSlice[pwdSlice.startIndex..<end])
    }

    /// Decrypt and verify DHX2 `FPChangePassword` Stage 3 ciphertext (`528` bytes):
    /// `CAST128-CBC(K, C2SIV, (serverNonce+1)[16] || newPassword[256] || oldPassword[256])`.
    ///
    /// Returns `(newPassword, oldPassword)` extracted up to the first NUL in each 256-byte slot.
    /// Throws `kFPUserNotAuth (-5023)` if the returned nonce does not match `serverNonce + 1`.
    public static func decryptClientChangePasswordStage3(
        ciphertext: [UInt8],
        session: ServerStage2Session
    ) throws -> (newPassword: [UInt8], oldPassword: [UInt8]) {
        guard ciphertext.count == changePasswordStage3CiphertextLength else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        var decrypted = try CAST128.decryptCBC(ciphertext, key: session.sessionKey, iv: DHXConstants.c2sIV)
        defer { decrypted.zeroFill() }

        let expectedNoncePlus1 = BigUInt.incrementBigEndian128(session.serverNonce)
        let returnedNoncePlus1 = Array(decrypted[0..<DHXConstants.nonceLength])
        guard DHXConstants.constantTimeEqual(returnedNoncePlus1, expectedNoncePlus1) else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        let newStart = DHXConstants.nonceLength
        let oldStart = newStart + DHXConstants.dhx2PasswordLength
        let newSlice = decrypted[newStart..<oldStart]
        let newEnd = newSlice.firstIndex(of: 0) ?? newSlice.endIndex
        let oldSlice = decrypted[oldStart..<changePasswordStage3CiphertextLength]
        let oldEnd = oldSlice.firstIndex(of: 0) ?? oldSlice.endIndex
        return (
            newPassword: Array(newSlice[newSlice.startIndex..<newEnd]),
            oldPassword: Array(oldSlice[oldSlice.startIndex..<oldEnd])
        )
    }
}

// MARK: - DHCAST128 Authentication ("DHCAST128")

/// Pure, testable cryptographic state machine for AFP `"DHCAST128"` (DHX) UAM
/// (both client and server sides, for `FPLogin`/`FPLoginCont` and 2-round-trip
/// `FPChangePassword` `0x24`).
///
/// Verified directly against Apple's original 68k binaries:
/// - Standalone `DHX UAM` (`uams/DHXU` → `uamc 0`, ASIP 6.2 CD): `DHXLogin @ 0xa78`,
///   `VerifyReply @ 0x1104`, `AppendNonce @ 0x1252`, `AppendMa @ 0x1362`, `GenerateKey @ 0x1734`,
///   `CAST_cbc_encrypt @ 0xb618`, constants `@ 0x19edc`/`0x19eea`/`0x1a0f6`.
/// - AppleShare Client 3.8.8 & 3.9.4 (`AppleShare` → `uamc -4096` `DHXUAM`, byte-identical):
///   `FUN_000007e2` (DHX Login), `FUN_00000ba2` (DHX `FPChangePassword` `0x24`),
///   `FUN_00000f58` (`VerifyReply`), `FUN_00001064` (`AppendNonce`), `FUN_00001158` (`AppendMa`),
///   `FUN_00001490` (`GenerateKey`).
///
/// Wire summary:
/// - Fixed 128-bit prime `p` (`DHXConstants.dhcast128PrimeBytes`) and generator `g = 7`.
/// - Raw 16-byte shared secret `K = Mb^Ra mod p = Ma^Rb mod p` used directly as CAST-128 key (NO MD5).
/// - Stage 1 reply (exact 50 bytes / `0x32`): `ID(2) | Mb(16) | CAST128-CBC(K, IV="CJalbert", serverNonce[16] || 0x00[16])`.
/// - Login Stage 2 (`FPLoginCont 0x13`): `ID(2) | CAST128-CBC(K, IV="LWallace", (serverNonce+1)[16] || password[64])` (80B ciphertext).
/// - ChangePassword RT 1 (`FPChangePassword 0x24`): `UserAuthInfo = ID(0x0000)[2] | Ma[16]` (18B).
/// - ChangePassword RT 2 (`FPChangePassword 0x24`): `UserAuthInfo = ID[2] | CAST128-CBC(K, IV="LWallace", (serverNonce+1)[16] || newPassword[64] || oldPassword[64])` (146B; **`newPassword` FIRST!**).
public enum DHCAST128Auth {
    /// Fixed DHCAST128 modulus/key size in bytes (128 bits = 16 bytes).
    public static let keyLength = 16

    /// Exact Stage 1 `kFPAuthContinue` reply size (`2 + 16 + 32 = 50` / `0x32` bytes),
    /// strictly enforced by `uamc -4096 :: FUN_000007e2` and `FUN_00000ba2`.
    public static let stage1ReplyLength = 50

    /// Login Stage 2 ciphertext size (`16 + 64 = 80` / `0x50` bytes).
    public static let loginStage2CiphertextLength = DHXConstants.nonceLength + DHXConstants.dhcast128PasswordLength

    /// `FPChangePassword` Round-Trip 2 ciphertext size (`16 + 64 + 64 = 144` / `0x90` bytes).
    public static let changePasswordStage2CiphertextLength =
        DHXConstants.nonceLength + DHXConstants.dhcast128PasswordLength * 2

    /// Expected 16-byte zero padding in decrypted Stage 1 reply bytes `16..<32`
    /// (`DHX UAM` `uamc 0 :: VerifyReply @ 0x1104`, `uamc -4096 :: FUN_00000f58`).
    private static let expectedZeroPad = [UInt8](repeating: 0, count: 16)

    /// Ephemeral client session state for a single DHCAST128 handshake.
    public struct Session: Sendable {
        var privateKey: BigUInt
        /// Client public key `Ma = 7^Ra mod p` (16 bytes big-endian, left-zero-padded).
        public let ma: [UInt8]

        public mutating func zeroFill() {
            privateKey.zeroFill()
        }
    }

    /// Ephemeral server session state for a single DHCAST128 login or password-change handshake.
    public struct ServerSession: Sendable {
        /// Continuation ID returned in Stage 1 and echoed by the client in Stage 2.
        public let id: UInt16
        /// Raw 16-byte CAST-128 session key `K = Ma^Rb mod p` (left-zero-padded, no MD5).
        public var sessionKey: [UInt8]
        /// 16-byte server nonce encrypted in Stage 1; client must return `serverNonce + 1` (BE128).
        public var serverNonce: [UInt8]

        public init(id: UInt16, sessionKey: [UInt8], serverNonce: [UInt8]) {
            self.id = id
            self.sessionKey = sessionKey
            self.serverNonce = serverNonce
        }

        public mutating func zeroFill() {
            sessionKey.zeroFill()
            serverNonce.zeroFill()
        }
    }

    /// Parsed server reply from Stage 1 (`FPLogin`/`FPLoginExt` or `FPChangePassword` RT 1 `kFPAuthContinue` reply).
    public struct Stage1Reply: Sendable, Equatable {
        public let id: UInt16
        /// Server public key `Mb = 7^Rb mod p` (16 bytes big-endian).
        public let mb: [UInt8]
        /// 32-byte ciphertext: `CAST128-CBC(K, IV="CJalbert", serverNonce[16] || 0x00[16])`.
        public let encryptedBlock: [UInt8]

        public init(id: UInt16, mb: [UInt8], encryptedBlock: [UInt8]) {
            self.id = id
            self.mb = mb
            self.encryptedBlock = encryptedBlock
        }
    }

    // MARK: - Client Operations

    /// Create a DHCAST128 client session with private exponent `Ra` and public key `Ma = 7^Ra mod p` (16 bytes).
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

        // Big-endian left-zero-padded to 16 bytes (uamc 0 :: AppendMa @ 0x1362 / uamc -4096 :: FUN_00001158)
        let ma = g.modularPow(ra, modulus: p).bigEndianBytes(paddedTo: keyLength)
        return Session(privateKey: ra, ma: ma)
    }

    /// Parse and validate a Stage 1 reply: exact 50 bytes (`ID(2) | Mb(16) | encryptedBlock(32)`).
    ///
    /// Verified from `AppleShare Client 3.8.8/3.9.4` `uamc -4096` (`FUN_000007e2` / `FUN_00000ba2`):
    /// client strictly requires `replyLen == 0x32` (50 bytes) and a non-trivial server public key `Mb`.
    public static func parseStage1Reply(_ payload: Data) throws -> Stage1Reply {
        guard payload.count == stage1ReplyLength else {
            throw AFPError.protocolError("Invalid DHCAST128 stage 1 reply (got \(payload.count) bytes, need exact \(stage1ReplyLength))")
        }
        let base = payload.startIndex
        let id = (UInt16(payload[base]) << 8) | UInt16(payload[base + 1])
        let mb = Array(payload[(base + 2)..<(base + 18)])
        let encryptedBlock = Array(payload[(base + 18)..<(base + 50)])

        let p = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let mbVal = BigUInt(bigEndianBytes: mb)
        // Reject trivial small-subgroup values Mb < 2 or Mb >= p - 1
        guard mbVal >= BigUInt(2) && mbVal < p.subtracting(BigUInt(1)) else {
            throw AFPError.protocolError("Invalid DHCAST128 server public key Mb")
        }

        return Stage1Reply(id: id, mb: mb, encryptedBlock: encryptedBlock)
    }

    /// Derive raw 16-byte shared key `K = Mb^Ra mod p`, decrypt Stage 1's 32-byte block with
    /// `CAST128-CBC(K, IV="CJalbert")`, and strictly verify `decrypted[16..<32] == 0x00 * 16`.
    ///
    /// Verified from `DHX UAM` (`uamc 0 :: VerifyReply @ 0x1104`) and `AppleShare 3.8.8/3.9.4`
    /// (`uamc -4096 :: FUN_00000f58 @ 0x0f58`): although `GetSig` reads a 16-byte signature buffer
    /// during `DHXOpen`, `VerifyReply` explicitly zeroes it (`bzero(param_4, 16)`) before comparing
    /// `decrypted[16..31]` against 16 zero bytes. Any non-zero byte aborts with `kFPUserNotAuth (-5023)`.
    private static func deriveKeyAndVerifyStage1(
        reply: Stage1Reply,
        session: Session
    ) throws -> (sessionKey: [UInt8], serverNonce: [UInt8]) {
        guard reply.encryptedBlock.count == 32 else {
            throw AFPError.protocolError("Invalid DHCAST128 encrypted block length \(reply.encryptedBlock.count)")
        }
        let p = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let mb = BigUInt(bigEndianBytes: reply.mb)

        // K = Mb^Ra mod p, big-endian left-zero-padded to 16 bytes, used directly (NO MD5 hash)
        var sharedInt = mb.modularPow(session.privateKey, modulus: p)
        var sessionKey = sharedInt.bigEndianBytes(paddedTo: keyLength)
        sharedInt.zeroFill()

        var decrypted = try CAST128.decryptCBC(reply.encryptedBlock, key: sessionKey, iv: DHXConstants.s2cIV)
        defer { decrypted.zeroFill() }

        // Strictly verify trailing 16 bytes are all zero in constant time (uamc 0 @ 0x1104 / uamc -4096 @ 0x0f58)
        let trailingPad = Array(decrypted[DHXConstants.nonceLength..<32])
        guard DHXConstants.constantTimeEqual(trailingPad, expectedZeroPad) else {
            sessionKey.zeroFill()
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        let serverNonce = Array(decrypted[0..<DHXConstants.nonceLength])
        return (sessionKey: sessionKey, serverNonce: serverNonce)
    }

    /// Derive `K = Mb^Ra mod p` (16 bytes, NOT MD5-hashed), decrypt and zero-verify the server's
    /// Stage 1 block (`VerifyReply`), and encrypt `(serverNonce+1)[16] || password[64]` (80 bytes)
    /// with `CAST128-CBC(K, IV="LWallace")` for Stage 2 `FPLoginCont`.
    ///
    /// Throws `AFPError.afpError(code: -5023)` (`kFPUserNotAuth`) if decrypted bytes `16..<32` are non-zero.
    public static func encryptStage2Credentials(
        reply: Stage1Reply,
        passwordBytes: [UInt8],
        session: Session
    ) throws -> [UInt8] {
        var (sessionKey, serverNonce) = try deriveKeyAndVerifyStage1(reply: reply, session: session)
        defer {
            sessionKey.zeroFill()
            serverNonce.zeroFill()
        }

        // Increment 128-bit big-endian serverNonce by +1 (uamc 0 :: AppendNonce @ 0x1252 / uamc -4096 @ 0x1064)
        let serverNoncePlus1 = BigUInt.incrementBigEndian128(serverNonce)

        // Plaintext (0x50 = 80 bytes): (serverNonce + 1)[16] || password[64] (NUL-padded)
        var plaintext = [UInt8](repeating: 0, count: loginStage2CiphertextLength)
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

    /// Derive `K = Mb^Ra mod p`, decrypt and zero-verify the RT 1 `FPChangePassword` reply (`VerifyReply`),
    /// and encrypt `(serverNonce+1)[16] || newPassword[64] || oldPassword[64]` (144 bytes / `0x90`)
    /// with `CAST128-CBC(K, IV="LWallace")` for Round-Trip 2 `FPChangePassword` (`0x24`).
    ///
    /// Verified from `AppleShare Client 3.8.8/3.9.4` `uamc -4096 :: FUN_00000ba2 @ 0x0d40..0x0d66`:
    /// **CRITICAL**: `newPassword[64]` is placed FIRST (bytes `16..<80`), followed by `oldPassword[64]`
    /// (bytes `80..<144`) — opposite the order used by `Cleartxt Passwrd`!
    /// Throws `AFPError.afpError(code: -5023)` (`kFPUserNotAuth`) if decrypted bytes `16..<32` are non-zero.
    public static func encryptChangePasswordStage2(
        reply: Stage1Reply,
        oldPasswordBytes: [UInt8],
        newPasswordBytes: [UInt8],
        session: Session
    ) throws -> [UInt8] {
        var (sessionKey, serverNonce) = try deriveKeyAndVerifyStage1(reply: reply, session: session)
        defer {
            sessionKey.zeroFill()
            serverNonce.zeroFill()
        }

        let serverNoncePlus1 = BigUInt.incrementBigEndian128(serverNonce)

        // Plaintext (0x90 = 144 bytes): (serverNonce + 1)[16] || newPassword[64] || oldPassword[64]
        var plaintext = [UInt8](repeating: 0, count: changePasswordStage2CiphertextLength)
        defer { plaintext.zeroFill() }

        for i in 0..<DHXConstants.nonceLength {
            plaintext[i] = serverNoncePlus1[i]
        }
        // Bytes 16..<80: newPassword (zero-padded to 64 bytes) — NEW PASSWORD FIRST per uamc -4096 @ 0x0d40!
        let newLen = min(newPasswordBytes.count, DHXConstants.dhcast128PasswordLength)
        for i in 0..<newLen {
            plaintext[DHXConstants.nonceLength + i] = newPasswordBytes[i]
        }
        // Bytes 80..<144: oldPassword (zero-padded to 64 bytes)
        let oldOffset = DHXConstants.nonceLength + DHXConstants.dhcast128PasswordLength
        let oldLen = min(oldPasswordBytes.count, DHXConstants.dhcast128PasswordLength)
        for i in 0..<oldLen {
            plaintext[oldOffset + i] = oldPasswordBytes[i]
        }

        return try CAST128.encryptCBC(plaintext, key: sessionKey, iv: DHXConstants.c2sIV)
    }

    // MARK: - Server Operations

    /// Validate client public key `Ma` (16 bytes), perform server-side DHCAST128 key agreement
    /// (`Mb = 7^Rb mod p`, raw 16-byte `K = Ma^Rb mod p`), and build the exact 50-byte Stage 1
    /// `kFPAuthContinue` reply (`ID[2] || Mb[16] || CAST128-CBC(K, IV="CJalbert", serverNonce[16] || 0x00[16])`).
    ///
    /// Verified against `AppleShare Client 3.8.8/3.9.4` `uamc -4096` (`FUN_000007e2`, `FUN_00000ba2`,
    /// `FUN_00000f58`): trailing 16 plaintext bytes MUST be `0x00` so authentic Classic Mac OS clients pass `VerifyReply`.
    /// Pass `serverPrivateKey` / `serverNonce` only for deterministic unit tests.
    public static func createServerChallenge(
        clientMa: [UInt8],
        id: UInt16,
        serverPrivateKey: [UInt8]? = nil,
        serverNonce: [UInt8]? = nil
    ) throws -> (session: ServerSession, replyPayload: Data) {
        guard clientMa.count == keyLength else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        let p = BigUInt(bigEndianBytes: DHXConstants.dhcast128PrimeBytes)
        let g = BigUInt(DHXConstants.dhcast128Generator)
        let ma = BigUInt(bigEndianBytes: clientMa)

        // Reject trivial small-subgroup Ma < 2 or Ma >= p - 1
        guard ma >= BigUInt(2) && ma < p.subtracting(BigUInt(1)) else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }

        var rb: BigUInt
        if let serverPrivateKey {
            rb = BigUInt(bigEndianBytes: serverPrivateKey)
        } else {
            rb = DHXConstants.randomPrivateExponent(byteLength: keyLength, modulus: p)
        }
        defer { rb.zeroFill() }

        let mb = g.modularPow(rb, modulus: p).bigEndianBytes(paddedTo: keyLength)

        // Raw 16-byte shared secret K = Ma^Rb mod p (NO MD5 hash for DHCAST128)
        var sharedInt = ma.modularPow(rb, modulus: p)
        let sessionKey = sharedInt.bigEndianBytes(paddedTo: keyLength)
        sharedInt.zeroFill()

        let nonce: [UInt8]
        if let serverNonce {
            guard serverNonce.count == DHXConstants.nonceLength else {
                throw AFPError.protocolError("Invalid DHCAST128 server nonce length \(serverNonce.count)")
            }
            nonce = serverNonce
        } else {
            var generated = DHXConstants.secureRandomBytes(count: DHXConstants.nonceLength)
            // Clear MSB to guarantee serverNonce + 1 never overflows 128 bits across clients
            generated[0] &= 0x7F
            nonce = generated
        }

        // Plaintext (32 bytes): serverNonce[16] || 0x00[16] (16 zero bytes required by uamc -4096 VerifyReply)
        var blockPlaintext = [UInt8](repeating: 0, count: 32)
        defer { blockPlaintext.zeroFill() }
        for i in 0..<DHXConstants.nonceLength {
            blockPlaintext[i] = nonce[i]
        }

        let encryptedBlock = try CAST128.encryptCBC(blockPlaintext, key: sessionKey, iv: DHXConstants.s2cIV)

        // Exact 50-byte reply: ID(BE16) || Mb(16) || encryptedBlock(32)
        var reply = Data(capacity: stage1ReplyLength)
        reply.append(UInt8((id >> 8) & 0xFF))
        reply.append(UInt8(id & 0xFF))
        reply.append(contentsOf: mb)
        reply.append(contentsOf: encryptedBlock)

        let session = ServerSession(id: id, sessionKey: sessionKey, serverNonce: nonce)
        return (session: session, replyPayload: reply)
    }

    /// Decrypt and verify a client's Stage 2 `FPLoginCont` DHCAST128 ciphertext (80 bytes).
    ///
    /// Decrypts with `CAST128-CBC(K, IV="LWallace")`, constant-time verifies `decrypted[0..<16] == serverNonce + 1`,
    /// and returns the password bytes extracted from `decrypted[16..<80]` up to the first NUL byte.
    /// Throws `AFPError.afpError(code: -5023)` (`kFPUserNotAuth`) on nonce mismatch.
    public static func decryptClientLoginStage2(
        ciphertext: [UInt8],
        session: ServerSession
    ) throws -> [UInt8] {
        guard ciphertext.count == loginStage2CiphertextLength else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        var decrypted = try CAST128.decryptCBC(ciphertext, key: session.sessionKey, iv: DHXConstants.c2sIV)
        defer { decrypted.zeroFill() }

        let expectedNoncePlus1 = BigUInt.incrementBigEndian128(session.serverNonce)
        let returnedNoncePlus1 = Array(decrypted[0..<DHXConstants.nonceLength])
        guard DHXConstants.constantTimeEqual(returnedNoncePlus1, expectedNoncePlus1) else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        let pwdSlice = decrypted[DHXConstants.nonceLength..<loginStage2CiphertextLength]
        let end = pwdSlice.firstIndex(of: 0) ?? pwdSlice.endIndex
        return Array(pwdSlice[pwdSlice.startIndex..<end])
    }

    /// Decrypt and verify a client's Round-Trip 2 `FPChangePassword` (`0x24`) DHCAST128 ciphertext (144 bytes).
    ///
    /// Verified from `AppleShare Client 3.8.8/3.9.4` `uamc -4096 :: FUN_00000ba2 @ 0x0d40..0x0d66`:
    /// decrypts with `CAST128-CBC(K, IV="LWallace")`, constant-time verifies `decrypted[0..<16] == serverNonce + 1`,
    /// and extracts **`newPassword`** from `decrypted[16..<80]` and **`oldPassword`** from `decrypted[80..<144]`.
    /// Throws `AFPError.afpError(code: -5023)` (`kFPUserNotAuth`) on nonce mismatch.
    public static func decryptClientChangePasswordStage2(
        ciphertext: [UInt8],
        session: ServerSession
    ) throws -> (newPassword: [UInt8], oldPassword: [UInt8]) {
        guard ciphertext.count == changePasswordStage2CiphertextLength else {
            throw AFPError.afpError(code: AFPResultCode.paramErr.rawValue)
        }
        var decrypted = try CAST128.decryptCBC(ciphertext, key: session.sessionKey, iv: DHXConstants.c2sIV)
        defer { decrypted.zeroFill() }

        let expectedNoncePlus1 = BigUInt.incrementBigEndian128(session.serverNonce)
        let returnedNoncePlus1 = Array(decrypted[0..<DHXConstants.nonceLength])
        guard DHXConstants.constantTimeEqual(returnedNoncePlus1, expectedNoncePlus1) else {
            throw AFPError.afpError(code: AFPResultCode.userNotAuth.rawValue)
        }

        // Bytes 16..<80: newPassword (FIRST per uamc -4096 @ 0x0d40)
        let newSlice = decrypted[DHXConstants.nonceLength..<(DHXConstants.nonceLength + DHXConstants.dhcast128PasswordLength)]
        let newEnd = newSlice.firstIndex(of: 0) ?? newSlice.endIndex
        let newPassword = Array(newSlice[newSlice.startIndex..<newEnd])

        // Bytes 80..<144: oldPassword (SECOND)
        let oldStart = DHXConstants.nonceLength + DHXConstants.dhcast128PasswordLength
        let oldSlice = decrypted[oldStart..<changePasswordStage2CiphertextLength]
        let oldEnd = oldSlice.firstIndex(of: 0) ?? oldSlice.endIndex
        let oldPassword = Array(oldSlice[oldSlice.startIndex..<oldEnd])

        return (newPassword: newPassword, oldPassword: oldPassword)
    }
}
