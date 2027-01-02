// DHCAST128Auth.swift
// AFPProtocol
//
// The DHCAST128 login, which AppleShare Client 3.8 and later prefer.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
#if canImport(Security)
import Security
#endif
import Utilities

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
        guard constantTimeEqual(trailingPad, expectedZeroPad) else {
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
        guard constantTimeEqual(returnedNoncePlus1, expectedNoncePlus1) else {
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
        guard constantTimeEqual(returnedNoncePlus1, expectedNoncePlus1) else {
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
