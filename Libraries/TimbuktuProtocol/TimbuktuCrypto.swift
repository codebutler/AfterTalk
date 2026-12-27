// TimbuktuCrypto.swift
// TimbuktuProtocol
//
// Pure-Swift, WASI-compatible implementations of Farallon / Netopia Timbuktu Pro's
// authentic cryptographic & obfuscation primitives, verified byte-for-byte against
// `pef_2_TimbuktuHost.ppc.pef` (`Documentation/ReverseEngineering/11-timbuktu.md` §4):
//
// 1. Legacy XOR/LCG Pascal string scrambler (`FUN_1000a8d8 @ 0x1000a8d8`)
// 2. 16-byte polynomial + bit-extraction password hash (`FUN_1000aaa4 @ 0x1000aaa4` + `DAT_10024c54`)
// 3. Standard FIPS 46-3 DES ECB block encryption (`FUN_10014938..0x100167fc`)
// 4. Double-pass DES challenge-response with the verified `keyPstr[7..14]` / `keyPstr[0..7]`
//    overlap quirk (`FUN_1000bf8c @ 0x1000bf8c`).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

/// Authentic Timbuktu Pro password hashing, scrambling, and DES challenge-response engine.
///
/// All methods are pure-Swift with zero platform crypto dependencies so they run identically
/// on macOS, Linux, and WASI (`AfterTalkEmbed`).
///
/// Citations: `Documentation/ReverseEngineering/11-timbuktu.md` §4;
/// `pef_2_TimbuktuHost.ppc.pef` (`SHA-256: ef4bf652731678b92bc6e1711e19f151a63989b8ef9dc28fe7476ae6fbb3f58d`).
public enum TimbuktuCrypto {
    // MARK: - Verified Constants from `pef_2_TimbuktuHost.ppc.pef`

    /// 16 polynomial multipliers used by `FUN_1000aaa4` (`0x1000aa20`).
    private static let hashMultipliers: [UInt16] = [
        0x03F3, 0x00C9, 0x05B1, 0x009D, 0x0309, 0x00D5, 0x0083, 0x0881,
        0x012D, 0x0035, 0x069D, 0x0535, 0x07B5, 0x029B, 0x0937, 0x0115,
    ]

    /// 128-byte bit-position table extracted verbatim from `pef_2_TimbuktuHost.ppc.pef`
    /// `PackedData + 0x17B4` (`DAT_10024c54`, used in `FUN_1000a91c`).
    private static let hashBitTable: [UInt8] = [
        0x02, 0x0F, 0x04, 0x03, 0x06, 0x05, 0x08, 0x07, 0x0A, 0x0E, 0x0B, 0x02, 0x0C, 0x03, 0x0D, 0x04,
        0x05, 0x0A, 0x06, 0x0B, 0x07, 0x0C, 0x08, 0x0D, 0x0E, 0x09, 0x0A, 0x01, 0x06, 0x0E, 0x0C, 0x05,
        0x02, 0x01, 0x0A, 0x03, 0x0C, 0x0B, 0x0F, 0x09, 0x0C, 0x0F, 0x06, 0x0D, 0x02, 0x08, 0x06, 0x0A,
        0x0F, 0x04, 0x0E, 0x05, 0x06, 0x0C, 0x0B, 0x08, 0x0A, 0x07, 0x08, 0x0F, 0x02, 0x06, 0x0D, 0x05,
        0x0E, 0x0D, 0x0B, 0x0A, 0x05, 0x08, 0x03, 0x01, 0x05, 0x06, 0x06, 0x04, 0x04, 0x05, 0x0E, 0x0A,
        0x0B, 0x0D, 0x08, 0x0F, 0x07, 0x03, 0x0A, 0x0A, 0x02, 0x01, 0x09, 0x03, 0x07, 0x08, 0x0A, 0x0F,
        0x0C, 0x0C, 0x05, 0x0A, 0x0B, 0x09, 0x0D, 0x08, 0x0B, 0x06, 0x09, 0x0E, 0x0A, 0x08, 0x02, 0x0F,
        0x0F, 0x0E, 0x04, 0x08, 0x0F, 0x07, 0x0A, 0x08, 0x02, 0x03, 0x0C, 0x01, 0x0A, 0x0B, 0x09, 0x0F,
    ]

    // MARK: - 1. Legacy XOR/LCG Scrambler (`FUN_1000a8d8`)

    /// Symmetrically scrambles or descrambles a Mac Pascal string (`[len, bytes...]`)
    /// using Timbuktu's LCG XOR stream (`k = 0x43`, `k = (k * 0x25 + 3) & 0xFF`).
    ///
    /// Used in `authMethod == 1` (`0x0020` legacy auth) and `0x0020 / 0x06` Change Password.
    ///
    /// Citation: `pef_2_TimbuktuHost.ppc.pef` `FUN_1000a8d8 @ 0x1000a8d8`.
    public static func scramblePascalString(_ pstr: [UInt8]) -> [UInt8] {
        guard !pstr.isEmpty else { return [] }
        var out = pstr
        let count = min(Int(out[0]), out.count - 1)
        var k: UInt8 = 0x43
        if count > 0 {
            for i in 1...count {
                out[i] ^= k
                // Wrapping 8-bit LCG: k = (k * 37 + 3) mod 256 (`mulli 0x25; addi 3`).
                k = k &* 0x25 &+ 3
            }
        }
        return out
    }

    /// Convenience helper encoding a Swift `String` as a MacRoman `Str15` (16 bytes, zero-padded)
    /// and applying `scramblePascalString`.
    public static func encodeScrambledPassword(_ password: String) -> [UInt8] {
        let raw = Array(MacRomanCodec.encodeWithReplacement(password).prefix(15))
        var buf = [UInt8](repeating: 0, count: 16)
        buf[0] = UInt8(raw.count)
        for (idx, b) in raw.enumerated() {
            buf[1 + idx] = b
        }
        return scramblePascalString(buf)
    }

    // MARK: - 2. Timbuktu 16-Byte Password Hash (`FUN_1000aaa4`)

    /// Computes Timbuktu's 16-byte Pascal password hash (`[0x0F, 15 hash bytes]`, or `[0x00, 0...0]`
    /// for an empty password).
    ///
    /// Algorithm verified directly from `pef_2_TimbuktuHost.ppc.pef` `FUN_1000aaa4 @ 0x1000aaa4`,
    /// `FUN_1000aa20`, `FUN_1000a974`, `FUN_1000a91c`, and `DAT_10024c54`:
    /// - Spaces (`0x20`) pad `p[len + 1 ..< 16]`.
    /// - For each output byte `i` (`0..<16`), sums 16 extracted bytes across `j` (`0..<16`),
    ///   where `v = (M[i] ^ p[j]) mod 65536 + 0x0457` and bit `bit` of the contribution is
    ///   taken from bit `((hashBitTable[j*8 + bit] - 1) ^ 8)` of `v`.
    /// - Overwrites `out[0]` with `0x0F` (Pascal length 15).
    public static func hashPassword(_ password: String) -> [UInt8] {
        let macBytes = Array(MacRomanCodec.encodeWithReplacement(password).prefix(15))
        return hashPasswordBytes(macBytes)
    }

    /// Computes Timbuktu's 16-byte Pascal password hash directly from raw MacRoman password bytes
    /// (max 15 bytes).
    public static func hashPasswordBytes(_ rawPassword: [UInt8]) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 16)
        let len = min(rawPassword.count, 15)
        if len == 0 {
            // Empty password stays length 0 (`if (p[0] == 0) return;` in `FUN_1000aaa4`).
            return p
        }
        p[0] = UInt8(len)
        for i in 0..<len {
            p[1 + i] = rawPassword[i]
        }
        // Pad remaining bytes up to index 15 with ASCII space (0x20).
        if len + 1 < 16 {
            for idx in (len + 1)..<16 {
                p[idx] = 0x20
            }
        }

        var out = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 {
            let mult = hashMultipliers[i]
            var acc: UInt8 = 0
            for j in 0..<16 {
                // Compute v = (mult ^ p[j]) mod 65536 + 0x0457 via repeated wrapping UInt16 multiply.
                var v: UInt16 = 1
                let exp = Int(p[j])
                if exp > 0 {
                    for _ in 0..<exp {
                        v = v &* mult
                    }
                }
                v = v &+ 0x0457

                // FUN_1000a91c: extract 8 bits from v using hashBitTable[j*8 ..< j*8+8].
                var b: UInt8 = 0
                let tblBase = j * 8
                for bit in 0..<8 {
                    let pos = (hashBitTable[tblBase + bit] &- 1) ^ 8
                    if (v & (UInt16(1) << (pos & 0x0F))) != 0 {
                        b |= (UInt8(1) << bit)
                    }
                }
                acc = acc &+ b
            }
            out[i] = acc
        }
        // FUN_1000aaa4 unconditionally sets out[0] = 0x0F (Pascal length 15).
        out[0] = 0x0F
        return out
    }

    // MARK: - 3. Double-Pass DES Challenge-Response (`FUN_1000bf8c`)

    /// Computes Timbuktu's 8-byte DES challenge-response for a **Registered User** (`authKind = 2`)
    /// by first hashing `password` via `hashPassword(_:)` and then running `desChallengeResponse`.
    ///
    /// Citation: `pef_2_TimbuktuHost.ppc.pef` `FUN_1000c570 @ 0x1000c570`, `FUN_1000bf8c @ 0x1000bf8c`.
    public static func registeredUserResponse(challenge: Data, password: String) -> Data {
        let keyPstr = hashPassword(password)
        return desChallengeResponse(challenge: challenge, keyPascalBytes: keyPstr)
    }

    /// Computes Timbuktu's 8-byte DES challenge-response for **TB2 Old Guest** (`authKind = 4`)
    /// directly using the raw Pascal `Str15` password (NOT run through `FUN_1000aaa4`).
    ///
    /// Citation: `pef_2_TimbuktuHost.ppc.pef` `FUN_1000c72c @ 0x1000c72c`, `FUN_1000bf8c @ 0x1000bf8c`.
    public static func oldGuestResponse(challenge: Data, password: String) -> Data {
        let raw = Array(MacRomanCodec.encodeWithReplacement(password).prefix(15))
        var keyPstr = [UInt8](repeating: 0, count: 16)
        keyPstr[0] = UInt8(raw.count)
        for (i, b) in raw.enumerated() {
            keyPstr[1 + i] = b
        }
        return desChallengeResponse(challenge: challenge, keyPascalBytes: keyPstr)
    }

    /// Core double-pass DES ECB encryption matching `pef_2_TimbuktuHost.ppc.pef` `FUN_1000bf8c @ 0x1000bf8c`.
    ///
    /// **Verified Binary Quirk (`0x1000bfb0..0x1000bfe4`):**
    /// - `totalLen = Int(keyPascalBytes[0]) + 1` (includes leading Pascal length byte!).
    /// - If `totalLen > 8`: Pass 1 encrypts with `keyPascalBytes[7 ..< 7 + (totalLen - 8)]`
    ///   zero-padded to 8 bytes (`addi r5, r31, 0x7; subi r6, r6, 0x8`). For a 15-byte hash
    ///   (`totalLen == 16`), Pass 1 uses bytes `7...14` (byte `15` is unused; byte `7` is shared
    ///   with Pass 2!).
    /// - Pass 2 (or sole pass when `totalLen <= 8`) encrypts with `keyPascalBytes[0 ..< min(totalLen, 8)]`
    ///   zero-padded to 8 bytes (starting with the Pascal length byte `keyPascalBytes[0]`).
    public static func desChallengeResponse(challenge: Data, keyPascalBytes: [UInt8]) -> Data {
        var block = [UInt8](repeating: 0, count: 8)
        for i in 0..<min(8, challenge.count) {
            block[i] = challenge[challenge.startIndex + i]
        }
        guard !keyPascalBytes.isEmpty else {
            return Data(desECBEncryptBlock(block, key: [UInt8](repeating: 0, count: 8)))
        }

        var totalLen = min(Int(keyPascalBytes[0]) + 1, keyPascalBytes.count)
        if totalLen > 8 {
            // Pass 1: keyPascalBytes[7 ..< 7 + (totalLen - 8)], zero-padded to 8 bytes.
            var k1 = [UInt8](repeating: 0, count: 8)
            let pass1Count = min(totalLen - 8, 8)
            for i in 0..<pass1Count where (7 + i) < keyPascalBytes.count {
                k1[i] = keyPascalBytes[7 + i]
            }
            block = desECBEncryptBlock(block, key: k1)
            totalLen = 8
        }

        // Pass 2 (or sole pass): keyPascalBytes[0 ..< totalLen], zero-padded to 8 bytes.
        var k2 = [UInt8](repeating: 0, count: 8)
        for i in 0..<min(totalLen, 8) {
            k2[i] = keyPascalBytes[i]
        }
        block = desECBEncryptBlock(block, key: k2)
        return Data(block)
    }

    // MARK: - 4. Standard FIPS 46-3 DES ECB (Verified Against `PackedData` Tables)

    // Tables verified byte-for-byte against `pef_2_TimbuktuHost.ppc.pef`:
    // IP (`r2+0x1f28`), FP (`r2+0x1f68`), PC1 (`0x10025448`), Shifts (`0x10025480`),
    // PC2 (`0x10025490`), S-boxes (`0x100254c0`), P (`0x100256c0`).

    private static let desIP: [Int] = [
        58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
        62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
        57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
        61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
    ]

    private static let desFP: [Int] = [
        40, 8, 48, 16, 56, 24, 64, 32, 39, 7, 47, 15, 55, 23, 63, 31,
        38, 6, 46, 14, 54, 22, 62, 30, 37, 5, 45, 13, 53, 21, 61, 29,
        36, 4, 44, 12, 52, 20, 60, 28, 35, 3, 43, 11, 51, 19, 59, 27,
        34, 2, 42, 10, 50, 18, 58, 26, 33, 1, 41, 9, 49, 17, 57, 25,
    ]

    private static let desPC1: [Int] = [
        57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18,
        10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36,
        63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22,
        14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4,
    ]

    private static let desPC2: [Int] = [
        14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10,
        23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2,
        41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48,
        44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
    ]

    private static let desShifts: [Int] = [
        1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1,
    ]

    private static let desE: [Int] = [
        32, 1, 2, 3, 4, 5, 4, 5, 6, 7, 8, 9,
        8, 9, 10, 11, 12, 13, 12, 13, 14, 15, 16, 17,
        16, 17, 18, 19, 20, 21, 20, 21, 22, 23, 24, 25,
        24, 25, 26, 27, 28, 29, 28, 29, 30, 31, 32, 1,
    ]

    private static let desP: [Int] = [
        16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
        2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25,
    ]

    private static let desSBoxes: [[UInt8]] = [
        [
            14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
            0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
            4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
            15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13,
        ],
        [
            15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
            3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5,
            0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
            13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9,
        ],
        [
            10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
            13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
            13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
            1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12,
        ],
        [
            7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
            13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
            10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
            3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14,
        ],
        [
            2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
            14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
            4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
            11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3,
        ],
        [
            12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
            10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
            9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
            4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13,
        ],
        [
            4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
            13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
            1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
            6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12,
        ],
        [
            13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
            1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
            7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
            2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11,
        ],
    ]

    /// Pure-Swift single-block FIPS 46-3 DES ECB encryption (8-byte block, 8-byte key).
    ///
    /// Verified identical to `pef_2_TimbuktuHost.ppc.pef` `FUN_10014938..0x100167fc`
    /// (MSB-first bit numbering 1..64, 16 Feistel rounds).
    public static func desECBEncryptBlock(_ plaintext: [UInt8], key: [UInt8]) -> [UInt8] {
        precondition(plaintext.count == 8 && key.count == 8)

        let key64 = bytesToUInt64BE(key)
        let subkeys = generateSubkeys(key64)

        let plain64 = bytesToUInt64BE(plaintext)
        let permuted = permute(plain64, table: desIP, inputBits: 64)
        var left = UInt32(permuted >> 32)
        var right = UInt32(permuted & 0xFFFF_FFFF)

        for round in 0..<16 {
            let expanded = permute(UInt64(right), table: desE, inputBits: 32)
            let xored = expanded ^ subkeys[round]
            var sOut: UInt32 = 0
            for s in 0..<8 {
                let shift = 42 - s * 6
                let sixBits = Int((xored >> shift) & 0x3F)
                let row = ((sixBits & 0x20) >> 4) | (sixBits & 0x01)
                let col = (sixBits >> 1) & 0x0F
                let nibble = UInt32(desSBoxes[s][row * 16 + col])
                sOut = (sOut << 4) | nibble
            }
            let fVal = UInt32(permute(UInt64(sOut), table: desP, inputBits: 32))
            let nextRight = left ^ fVal
            left = right
            right = nextRight
        }

        // Pre-output swap (R16 || L16) followed by Final Permutation (FP).
        let combined = (UInt64(right) << 32) | UInt64(left)
        let cipher64 = permute(combined, table: desFP, inputBits: 64)
        return uint64BEToBytes(cipher64)
    }

    private static func generateSubkeys(_ key64: UInt64) -> [UInt64] {
        let k56 = permute(key64, table: desPC1, inputBits: 64)
        var c = UInt32((k56 >> 28) & 0x0FFF_FFFF)
        var d = UInt32(k56 & 0x0FFF_FFFF)
        var keys = [UInt64]()
        keys.reserveCapacity(16)
        for shift in desShifts {
            c = ((c << shift) | (c >> (28 - shift))) & 0x0FFF_FFFF
            d = ((d << shift) | (d >> (28 - shift))) & 0x0FFF_FFFF
            let cd = (UInt64(c) << 28) | UInt64(d)
            keys.append(permute(cd, table: desPC2, inputBits: 56))
        }
        return keys
    }

    private static func permute(_ value: UInt64, table: [Int], inputBits: Int) -> UInt64 {
        var result: UInt64 = 0
        for pos in table {
            result <<= 1
            let bitIndex = inputBits - pos
            if (value >> bitIndex) & 1 != 0 {
                result |= 1
            }
        }
        return result
    }

    private static func bytesToUInt64BE(_ bytes: [UInt8]) -> UInt64 {
        var v: UInt64 = 0
        for b in bytes {
            v = (v << 8) | UInt64(b)
        }
        return v
    }

    private static func uint64BEToBytes(_ value: UInt64) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 8)
        for i in 0..<8 {
            out[i] = UInt8((value >> ((7 - i) * 8)) & 0xFF)
        }
        return out
    }
}
