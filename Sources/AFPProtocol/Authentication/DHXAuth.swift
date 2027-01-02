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
        guard constantTimeEqual(returnedClientNoncePlus1, expectedClientNoncePlus1) else {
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
        guard constantTimeEqual(returnedNoncePlus1, expectedNoncePlus1) else {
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
        guard constantTimeEqual(returnedNoncePlus1, expectedNoncePlus1) else {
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
