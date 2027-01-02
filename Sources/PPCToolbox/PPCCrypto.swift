// PPCCrypto.swift
// PPCToolbox
//
// The hashes and encryption of Program Linking: SHA-1, HMAC, PBKDF2 and DES.

public import Foundation
import Utilities

// MARK: - Pure-Swift WASI-Safe Cryptography (SHA-1, HMAC-SHA1, PBKDF2-HMAC-SHA1, DES-Randnum)

/// Pure-Swift, WASI-safe cryptographic primitives for PPC Toolbox Users & Groups
/// authentication and Mac OS 9 `eppc://` v0 integrity framing:
/// - Classic Mac OS Users & Groups DES-ECB challenge-response (zero-padded 8-byte password key).
/// - `eppc://` v0 key derivation: `PBKDF2-HMAC-SHA1(password_8B_zero_padded, salt_8B, 1000, 20)`
///   where `key[0..<8]` encrypts the 8-byte `'ACNT'` challenge via DES-ECB and `key[0..<20]`
///   authenticates subsequent COBS frames via chained `HMAC-SHA1(key, msg || prevDigest)`.
/// - Standard algorithms per RFC 3174 (SHA-1), RFC 2104 (HMAC), RFC 2898 (PBKDF2).
public enum PPCCrypto {
    /// Compute the 20-byte HMAC-SHA1 tag of `message` using `key` (standard RFC 2104).
    public static func hmacSHA1(key: Data, message: Data) -> Data {
        hmacSHA1Internal(key: key, message: message, innerDigestLength: 20)
    }

    /// Compute Mac OS 9.2.2's authentic truncated-inner HMAC-SHA1 (`nlib -20987 PPCToolbox`
    /// `FUN_1000c41c @ 0x1000c4a0`: `li r5, 0x10`!).
    ///
    /// Authentic Apple bug verified directly from PowerPC disassembly of Mac OS 9.2.2 `System`
    /// -> `nlib` ID `-20987` (`PPCToolbox`, PEF `Joy!peff`):
    /// ```
    /// 1000c488  addi  r4, r29, 0x40   ; k_opad (64 bytes)
    /// 1000c48c  li    r5, 0x40
    /// 1000c490  bl    0x1000e108      ; SHA1_Update(ctx, k_opad, 64)
    /// 1000c49c  or    r4, r30, r30    ; inner SHA-1 digest (20 bytes)
    /// 1000c4a0  li    r5, 0x10        ; <--- 16 BYTES (0x10), NOT 20 (0x14)!!
    /// 1000c4a4  bl    0x1000e108      ; SHA1_Update(ctx, inner_digest, 16)
    /// 1000c4b4  bl    0x1000e208      ; SHA1_Final(out_digest_20B, ctx)
    /// ```
    /// `HMAC_MacOS9(key, msg) = SHA1((key ^ 0x5c*64) || SHA1((key ^ 0x36*64) || msg)[0..<16])`,
    /// outputting the full 20-byte outer SHA-1 digest. Used by Mac OS 9.2.2 in **both**
    /// `PBKDF2` key derivation (`FUN_100022c8` -> `FUN_1000c41c`) and post-`'SAPT'` chained
    /// COBS frame MACs (`FUN_10002c9c`/`FUN_10002df0` -> `FUN_1000c41c`).
    public static func macOS9HMACSHA1(key: Data, message: Data) -> Data {
        hmacSHA1Internal(key: key, message: message, innerDigestLength: 16)
    }

    private static func hmacSHA1Internal(key: Data, message: Data, innerDigestLength: Int) -> Data {
        let blockSize = 64
        var keyBytes = Array(key)
        if keyBytes.count > blockSize {
            keyBytes = Array(SHA1Hash.hash(key))
        }
        if keyBytes.count < blockSize {
            keyBytes.append(contentsOf: repeatElement(UInt8(0), count: blockSize - keyBytes.count))
        }

        var oKeyPad = Data(capacity: blockSize + innerDigestLength)
        var iKeyPad = Data(capacity: blockSize + message.count)
        for byte in keyBytes {
            oKeyPad.append(byte ^ 0x5C)
            iKeyPad.append(byte ^ 0x36)
        }
        iKeyPad.append(message)
        let innerHash = SHA1Hash.hash(iKeyPad)
        // Standard RFC 2104 feeds all 20 bytes; Mac OS 9.2.2 FUN_1000c41c feeds only 16 bytes!
        oKeyPad.append(innerHash.prefix(innerDigestLength))
        return SHA1Hash.hash(oKeyPad)
    }

    /// Derive `keyLength` bytes using standard PBKDF2-HMAC-SHA1 (RFC 2898 §5.2).
    public static func pbkdf2HMACSHA1(
        password: Data,
        salt: Data,
        iterations: Int,
        keyLength: Int
    ) -> Data {
        pbkdf2Internal(
            password: password,
            salt: salt,
            iterations: iterations,
            keyLength: keyLength,
            prf: hmacSHA1
        )
    }

    /// Derive `keyLength` bytes using Mac OS 9.2.2's authentic PBKDF2 (`nlib -20987`
    /// `FUN_1000236c` -> `FUN_1000e4a0` -> `FUN_1000e378` -> `FUN_100022c8` -> `FUN_1000c41c`),
    /// which uses ``macOS9HMACSHA1(key:message:)`` (16-byte inner SHA-1 digest truncation) as its PRF.
    public static func macOS9PBKDF2HMACSHA1(
        password: Data,
        salt: Data,
        iterations: Int,
        keyLength: Int
    ) -> Data {
        pbkdf2Internal(
            password: password,
            salt: salt,
            iterations: iterations,
            keyLength: keyLength,
            prf: macOS9HMACSHA1
        )
    }

    private static func pbkdf2Internal(
        password: Data,
        salt: Data,
        iterations: Int,
        keyLength: Int,
        prf: (Data, Data) -> Data
    ) -> Data {
        guard iterations > 0, keyLength > 0 else { return Data() }
        let blockCount = (keyLength + 19) / 20
        var derived = Data()
        derived.reserveCapacity(blockCount * 20)

        for blockIndex in 1...blockCount {
            var saltPlusIndex = salt
            AEDescCodec.appendBE32(&saltPlusIndex, UInt32(blockIndex))
            var u = prf(password, saltPlusIndex)
            var t = Array(u)
            if iterations > 1 {
                for _ in 2...iterations {
                    u = prf(password, u)
                    let uBytes = Array(u)
                    for j in 0..<20 {
                        t[j] ^= uBytes[j]
                    }
                }
            }
            derived.append(contentsOf: t)
        }
        return Data(derived.prefix(keyLength))
    }

    /// Prepare an 8-byte Classic Mac OS zero-padded MacRoman password block (max 8 bytes).
    public static func classicPasswordBlock(_ password: String) -> Data {
        let encoded = MacRomanCodec.encodeWithReplacement(password)
        var block = Data(encoded.prefix(8))
        if block.count < 8 {
            block.append(contentsOf: repeatElement(UInt8(0), count: 8 - block.count))
        }
        return block
    }

    /// Classic PPC Users & Groups DES-ECB challenge response: encrypts the 8-byte challenge
    /// with the 8-byte zero-padded password key (standard FIPS-46 DES, NO 1-bit key shift;
    /// verified in System 7.6.1 `lpch 31 @ 0x27d3c` and Mac OS 9.2.2 `nlib -20987` `FUN_100005e8`
    /// with `mode = 1`).
    public static func classicDESResponse(challenge: Data, password: String) throws -> Data {
        guard challenge.count == 8 else {
            throw PPCError.protocolError("Auth challenge must be exactly 8 bytes")
        }
        let key = classicPasswordBlock(password)
        return try DESEncryptor.encrypt(challenge, key: key)
    }

    /// Mac OS 9.2.2 `eppc://` v0 key derivation & challenge response (`nlib -20987` `FUN_10001384`,
    /// `FUN_100014d0`, `FUN_1000236c`, `FUN_1000c41c @ 0x1000c4a0`):
    /// - Derives a 20-byte session key via `PBKDF2_HMAC_MacOS9(password_8B, challenge_8B, 1000, 20)`
    ///   (using Mac OS 9.2.2's authentic 16-byte inner SHA-1 truncation quirk!).
    /// - Encrypts `challenge_8B` with standard DES-ECB (`mode = 1`, no key shift) using
    ///   `derivedKey[0..<8]` to produce the 8-byte `'ARSP'` payload.
    public static func eppcV0Auth(
        challenge: Data,
        password: String
    ) throws -> (response: Data, sessionKey: Data) {
        guard challenge.count == 8 else {
            throw PPCError.protocolError("EPPC challenge must be exactly 8 bytes")
        }
        let pwBlock = classicPasswordBlock(password)
        let sessionKey = macOS9PBKDF2HMACSHA1(password: pwBlock, salt: challenge, iterations: 1000, keyLength: 20)
        let desKey = Data(sessionKey.prefix(8))
        let encrypted = try DESEncryptor.encrypt(challenge, key: desKey)
        return (response: encrypted, sessionKey: sessionKey)
    }

    /// Compute the chained 20-byte Mac OS 9.2.2 HMAC-SHA1 trailer used on `eppc://` v0 frames
    /// after `'SAPT'` (`nlib -20987` `FUN_10002c9c`, `FUN_10002df0`, `FUN_1000c41c @ 0x1000c4a0`):
    /// `HMAC_MacOS9(sessionKey20, message || previousDigest20)` where `MAC_0 = 20 zero bytes`.
    public static func eppcV0ChainedMAC(
        sessionKey: Data,
        message: Data,
        previousDigest: Data
    ) -> Data {
        var input = Data(capacity: message.count + previousDigest.count)
        input.append(message)
        input.append(previousDigest)
        return macOS9HMACSHA1(key: sessionKey, message: input)
    }

    /// Generate 8 random non-zero bytes for a PPC `'ACNT'` challenge.
    public static func randomChallenge() -> Data {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 8)
        for i in 0..<8 {
            var b = UInt8.random(in: 1...255, using: &rng)
            if b == 0 { b = 1 }
            bytes[i] = b
        }
        return Data(bytes)
    }
}
