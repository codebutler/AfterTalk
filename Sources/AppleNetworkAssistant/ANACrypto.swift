// ANACrypto.swift
// AppleNetworkAssistant
//
// Pure-Swift, cross-platform (macOS / Linux / WASI-safe) cryptographic primitives for
// the authentic Apple Network Assistant (ANA 3.6–4.0) and Apple Remote Desktop
// (ARD 1.0–1.2) `NetCommander` authentication & input-encryption schemes.
//
// Authoritative reverse-engineered specifications (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`):
// - Classic ANA 3.x / 4.0 & Classic ARD 1.0–1.2 `Hash32`:
//   - `Remote Desktop Startup` (`PROC` ID `600`, PPC PEF) `FUN_10006554 @ 0x10006554`
//   - `Remote Desktop.app/Contents/MacOS/Remote Desktop` (ARD 1.2 GM) `FUN_0001729c @ 0x0001729c`
//   - Exact 32-bit PowerPC `slw` register-shift semantics (shifts >= 32 produce 0).
// - ARD 1.2 OS X `"DHEX"` (`0x012D`) 512-bit Diffie-Hellman + MD5 + AES-128-ECB:
//   - Hardcoded 512-bit prime `P`: `ARD Agent @ 0x0004e67c` & `Remote Desktop @ 0x000865f0`
//   - Generator `g = 23` (`0x00000017`): `ARD Agent` `FUN_00011124` & `Remote Desktop` `FUN_0000b08c`
//   - Shared key derivation `AES_key = MD5(BN_bn2bin(S) zero-padded to 64 B)`:
//     `Remote Desktop` `FUN_00016f6c @ 0x00016f6c` & `ARD Agent` `FUN_0001137c @ 0x0001137c`
//   - Rijndael AES-128-ECB (Paulo Barreto & Vincent Rijmen reference implementation):
//     `Remote Desktop` `FUN_0000ff0c` / `FUN_0001716c`; `ARD Agent` `FUN_00042444` / `FUN_000449d4`
// - ARD 1.0 OS X (`0x006E`) UNIX `crypt()` + SHA-1:
//   - `Remote Desktop` `FUN_0000b08c @ 0x0000b08c` & `FUN_0007e698` (SHA-1)
// - Standards:
//   - RFC 1321 (The MD5 Message-Digest Algorithm)
//   - FIPS PUB 180-4 (SHA-1)
//   - FIPS PUB 197 (Advanced Encryption Standard — AES-128)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities
#if canImport(CBigIntMath)
import CBigIntMath
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Authentic NetCommander Cryptographic Primitives

/// Pure-Swift cryptographic primitives matching the exact binary algorithms of
/// Apple Network Assistant 3.6–4.0 and Apple Remote Desktop 1.0–1.2 (`NetCommander`).
public enum ANACrypto {

    // MARK: - Classic ANA 3.x/4.0 & Classic ARD 1.0–1.2 `Hash32`

    /// Initial seed and degenerate-output replacement constant (`0x797531E5`) used by
    /// `Hash32` in `Remote Desktop Startup` (`PROC 600` `FUN_10006554 @ 0x10006554`) and
    /// `Remote Desktop.app` (`FUN_0001729c @ 0x0001729c`).
    public static let hash32Seed: UInt32 = 0x7975_31E5

    /// 32-bit PowerPC `slw` (Shift Left Word) helper.
    ///
    /// Per the PowerPC Architecture specification and verified in `PROC_600.bin`
    /// `FUN_10006554 @ 0x10006554` (lifted with `& 0x3fU`), `slw` examines the low 6 bits
    /// of the shift count and yields `0` whenever `(shift & 0x3F) >= 32`.
    @inline(__always)
    private static func ppcSLW(_ value: UInt32, _ shift: UInt32) -> UInt32 {
        let n = shift & 0x3F
        return n >= 32 ? 0 : (value << n)
    }

    /// Compute the authentic 32-bit `NetCommander` `Hash32` over raw bytes.
    ///
    /// Verified instruction-for-instruction against `Remote Desktop Startup` (`PROC` ID `600`,
    /// `FUN_10006554 @ 0x10006554`) and `Remote Desktop.app` (`FUN_0001729c @ 0x0001729c`):
    /// - Returns `0` for empty input (`data.isEmpty`).
    /// - Forward pass (`0 ..< count`) mixes each byte with PPC `slw` (`& 0x3F`), 32-bit
    ///   logical right shift by 1 (`srwi`), bit-0 rotation to bit 31, and `(i + 4) & 0x1F` shift.
    /// - Reverse pass (`count - 1` down to `1`, intentionally skipping index `0`) mixes via
    ///   32-bit right shift by 3, low nibble shifted left 27, `ppcSLW(0xF8, i) & b` subtraction,
    ///   and `(b ^ 0x29) << ((27 - i) & 0x1F)`.
    /// - Degenerate outputs `0` and `1` are remapped to `0x797531E5` because `0` represents an
    ///   unset Classic password slot and `1` represents a locked-out slot (`PROC_600.bin`
    ///   `FUN_10003c4c`).
    public static func hash32(_ data: [UInt8]) -> UInt32 {
        let len = data.count
        if len == 0 {
            return 0
        }

        var h: UInt32 = hash32Seed

        // Forward pass: i = 0 ..< len (`PROC_600.bin` FUN_10006554 loop 1).
        for i in 0..<len {
            let b = UInt32(data[i])
            let ui = UInt32(truncatingIfNeeded: i)
            let partA = (ui &+ (b & 0x0F)) & 0x1F
            // PPC `slw` for `(b & 0x1F) << (i & 0x3F)`, then bitwise NOT.
            let partB = ~ppcSLW(b & 0x1F, ui)
            let shift1 = (partA &+ partB &+ b) & 0x3F
            // Bit 5 of `shift1` is frequently set due to `~(...)`, making `ppcSLW` zero.
            let lhs = (h &+ ppcSLW(b, shift1)) >> 1
            let rhs = ((b & 1) << 31) &+ (b << ((ui &+ 4) & 0x1F))
            h = lhs | rhs
        }

        // Reverse pass: i = len - 1 down to 1 (index 0 is skipped per `0 < param_2` in FUN_10006554).
        if len > 1 {
            var i = len - 1
            while i > 0 {
                let b = UInt32(data[i])
                let ui = UInt32(truncatingIfNeeded: i)
                let t1 = h >> 3
                let t2 = (b & 0x0F) << 27 // `(b & 0x0F) * 0x08000000`
                let t3 = ppcSLW(0xF8, ui) & b
                let shift2 = (UInt32(27) &- ui) & 0x1F
                let t4 = (b ^ 0x29) << shift2
                h = ((t1 &+ t2) &- t3) &+ t4
                i -= 1
            }
        }

        // Slots 0 (disabled) and 1 (locked out after >250 failures) are reserved sentinel values.
        return (h == 0 || h == 1) ? hash32Seed : h
    }

    /// Convenience overload computing `Hash32` over a `Data` buffer.
    public static func hash32(_ data: Data) -> UInt32 {
        hash32([UInt8](data))
    }

    /// Compute the stored Classic ANA/ARD password hash `Hash32(MacRoman(password))`
    /// (`PROC_600.bin` `FUN_10001888`; `Remote Desktop` `FUN_0000b08c`).
    ///
    /// Classic Mac OS ANA 3.6–4.0 and ARD 1.0–1.2 encode passwords in MacRoman (default
    /// out-of-box password `"xyzzy"`).
    public static func classicPasswordHash(_ password: String) -> UInt32 {
        let macBytes = MacRomanCodec.encodeWithReplacement(password)
        return hash32(macBytes)
    }

    /// Compute the Classic ANA/ARD `0x7D00` challenge response `Hash32(be32(challenge ^ pwHash))`
    /// (`PROC_600.bin` `FUN_10001888 @ 0x10001888`; `Remote Desktop` `FUN_0000b08c` lines 294–340).
    public static func classicChallengeResponse(challenge: UInt32, passwordHash: UInt32) -> UInt32 {
        let xored = challenge ^ passwordHash
        let beBytes: [UInt8] = [
            UInt8((xored >> 24) & 0xFF),
            UInt8((xored >> 16) & 0xFF),
            UInt8((xored >> 8) & 0xFF),
            UInt8(xored & 0xFF),
        ]
        return hash32(beBytes)
    }

    /// Compute the Classic ANA/ARD `0x7D00` challenge response directly from a plaintext password.
    public static func classicChallengeResponse(challenge: UInt32, password: String) -> UInt32 {
        classicChallengeResponse(challenge: challenge, passwordHash: classicPasswordHash(password))
    }

    // MARK: - ARD 1.2 OS X `"DHEX"` 512-Bit Diffie-Hellman

    /// Authentic 512-bit Diffie-Hellman key exchange used by ARD 1.2 OS X (`0x012D` / `"DHEX"`).
    ///
    /// Verified byte-for-byte in `ARD Agent` (`@ 0x0004e67c`, `FUN_00011124`, `FUN_0001137c`)
    /// and `Remote Desktop.app` (`@ 0x000865f0`, `FUN_0000b08c`, `FUN_00016f6c`):
    /// - Prime `P`: hardcoded 64-byte (512-bit) big-endian prime identical in Agent & Admin.
    /// - Generator `g`: `23` (`0x00000017`).
    /// - Private exponent `Ra` / `Rb`: 128 random bytes (`1024` bits, per `FUN_00011008`).
    /// - Public key `M = g^R mod P`: 64 bytes big-endian.
    /// - Shared secret `S = M_peer^R mod P` converted via OpenSSL `BN_bn2bin(S, buf)` into a
    ///   zero-initialized 64-byte buffer (no leading zero-pad; trailing bytes stay `0x00` if
    ///   `S` has fewer than 64 significant bytes), then hashed with MD5 to produce the 16-byte
    ///   AES-128-ECB session key (`FUN_00016f6c @ 0x00016f6c`).
    public enum DiffieHellman {
        /// Hardcoded 512-bit (64-byte big-endian) Diffie-Hellman prime `P` extracted from
        /// `ARD Agent @ 0x0004e67c` and `Remote Desktop @ 0x000865f0`.
        public static let primeBytes: [UInt8] = [
            0xF8, 0x28, 0x3B, 0xEF, 0xD6, 0xE0, 0xC7, 0xB3,
            0x9A, 0x79, 0xE8, 0x03, 0x1F, 0x0B, 0x6C, 0xDC,
            0x5C, 0x5C, 0x41, 0x2D, 0xB8, 0xB8, 0xC1, 0x0C,
            0xD5, 0x54, 0xDF, 0xF0, 0xE1, 0x61, 0xDA, 0xF4,
            0xF5, 0x77, 0x34, 0xEA, 0x0C, 0xAB, 0xF2, 0xC5,
            0x0B, 0x77, 0xC1, 0x94, 0x6D, 0x2B, 0x38, 0x7E,
            0x41, 0xD6, 0x73, 0x7A, 0x5D, 0x49, 0x56, 0xEA,
            0x3D, 0x37, 0x0F, 0xBB, 0x36, 0xA8, 0x28, 0xD7,
        ]

        /// Default Diffie-Hellman generator `g = 23` (`0x00000017`, `ARD Agent` `FUN_00011124`).
        public static let defaultGenerator: UInt32 = 23

        /// Byte width of DH public values and shared-secret MD5 input buffer (`64` bytes = 512 bits).
        public static let keySizeBytes: Int = 64

        /// Byte width of random private exponents (`128` bytes, matching `ARD Agent` `FUN_00011008`).
        public static let privateExponentBytes: Int = 128

        /// Generate a random 128-byte private exponent (`Ra` or `Rb`) and its 64-byte big-endian
        /// public value `M = g^R mod P`.
        public static func generateKeyPair(
            generator: UInt32 = defaultGenerator
        ) -> (privateKey: Data, publicKey: Data) {
            var priv = [UInt8](repeating: 0, count: privateExponentBytes)
            for i in 0..<priv.count {
                priv[i] = UInt8.random(in: 0...255)
            }
            // Ensure non-zero top bit for full exponent entropy.
            priv[0] |= 0x80
            let privData = Data(priv)
            let pubData = computePublicKey(privateKey: privData, generator: generator)
            return (privData, pubData)
        }

        /// Compute the 64-byte big-endian public key `M = g^privateKey mod P`
        /// (`ARD Agent` `FUN_00011124`, `Remote Desktop` `FUN_0000b08c`).
        public static func computePublicKey(
            privateKey: Data,
            generator: UInt32 = defaultGenerator
        ) -> Data {
            let base = BigUInt(uint32: generator)
            let exp = BigUInt(bigEndianBytes: [UInt8](privateKey))
            let mod = BigUInt(bigEndianBytes: primeBytes)
            let result = BigUInt.modPow(base, exp, mod)
            return Data(result.toBigEndianPadded(byteCount: keySizeBytes))
        }

        /// Derive the 16-byte AES-128-ECB session key from peer public key `peerPublicKey`
        /// and local `privateKey` (`Remote Desktop` `FUN_00016f6c @ 0x00016f6c`;
        /// `ARD Agent` `FUN_0001137c @ 0x0001137c`).
        ///
        /// Matches OpenSSL `BN_bn2bin(S, zeroed64Buf)` + `MD5(zeroed64Buf, 64)`:
        /// - Computes `S = peerPublicKey^privateKey mod P`.
        /// - Writes `S`'s minimal big-endian bytes starting at index `0` of a zero-filled
        ///   64-byte buffer (leaving trailing zero bytes if `S` is shorter than 64 bytes).
        /// - Returns `MD5(buf[0..<64])` (16 bytes).
        public static func deriveAES128Key(peerPublicKey: Data, privateKey: Data) -> Data {
            let base = BigUInt(bigEndianBytes: [UInt8](peerPublicKey))
            let exp = BigUInt(bigEndianBytes: [UInt8](privateKey))
            let mod = BigUInt(bigEndianBytes: primeBytes)
            let shared = BigUInt.modPow(base, exp, mod)

            // OpenSSL `BN_bn2bin(S, buf)` writes minimal big-endian bytes at buf[0..<(minLen)],
            // leaving buf[minLen..<64] zero-filled (`FUN_00016f6c @ 0x00016f6c`).
            let minimal = shared.toBigEndianMinimal()
            var buf = [UInt8](repeating: 0, count: keySizeBytes)
            let copyCount = min(minimal.count, keySizeBytes)
            for i in 0..<copyCount {
                buf[i] = minimal[i]
            }
            return md5(Data(buf))
        }
    }

    // MARK: - Pure-Swift Arbitrary-Precision Unsigned Integer (for 512-bit DH)

    /// Compact little-endian base-2^32 arbitrary-precision unsigned integer used for
    /// ARD 1.2 512-bit Diffie-Hellman modular exponentiation (`g^R mod P` and `Mb^Ra mod P`).
    ///
    /// Pure Swift and WASI-safe with zero external crypto dependencies.
    internal struct BigUInt: Sendable, Equatable {
        /// Limbs in little-endian base-2^32 order (`limbs[0]` is least significant).
        /// Invariant: no trailing zero limbs (zero is represented by empty array `[]`).
        var limbs: [UInt32]

        static let zero = BigUInt(limbs: [])
        static let one = BigUInt(limbs: [1])

        init(limbs: [UInt32]) {
            var trimmed = limbs
            while trimmed.last == 0 {
                trimmed.removeLast()
            }
            self.limbs = trimmed
        }

        init(uint32 value: UInt32) {
            self.limbs = value == 0 ? [] : [value]
        }

        /// Decode big-endian unsigned bytes into a `BigUInt`.
        init(bigEndianBytes bytes: [UInt8]) {
            // Skip leading zeros.
            var start = 0
            while start < bytes.count && bytes[start] == 0 {
                start += 1
            }
            let sigCount = bytes.count - start
            if sigCount == 0 {
                self.init(limbs: [])
                return
            }
            let limbCount = (sigCount + 3) / 4
            var result = [UInt32](repeating: 0, count: limbCount)
            var byteIdx = bytes.count - 1
            for limbIdx in 0..<limbCount {
                var limb: UInt32 = 0
                for shift in stride(from: 0, through: 24, by: 8) {
                    if byteIdx >= start {
                        limb |= UInt32(bytes[byteIdx]) << shift
                        byteIdx -= 1
                    }
                }
                result[limbIdx] = limb
            }
            self.init(limbs: result)
        }

        var isZero: Bool { limbs.isEmpty }

        /// Total number of significant bits (`0` for zero).
        var bitWidth: Int {
            guard let top = limbs.last else { return 0 }
            return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
        }

        /// Return whether bit `index` (0 = LSB) is set.
        func bit(at index: Int) -> Bool {
            let limbIdx = index >> 5
            guard limbIdx < limbs.count else { return false }
            return ((limbs[limbIdx] >> (index & 31)) & 1) != 0
        }

        /// Export minimal big-endian representation (identical to OpenSSL `BN_bn2bin`: empty for 0,
        /// no leading zero bytes).
        func toBigEndianMinimal() -> [UInt8] {
            guard !limbs.isEmpty else { return [] }
            var out: [UInt8] = []
            out.reserveCapacity(limbs.count * 4)
            for limb in limbs.reversed() {
                out.append(UInt8((limb >> 24) & 0xFF))
                out.append(UInt8((limb >> 16) & 0xFF))
                out.append(UInt8((limb >> 8) & 0xFF))
                out.append(UInt8(limb & 0xFF))
            }
            var firstNonZero = 0
            while firstNonZero < out.count && out[firstNonZero] == 0 {
                firstNonZero += 1
            }
            return Array(out[firstNonZero...])
        }

        /// Export fixed-width big-endian bytes, left-padded with zeros to `byteCount`.
        func toBigEndianPadded(byteCount: Int) -> [UInt8] {
            let minimal = toBigEndianMinimal()
            if minimal.count >= byteCount {
                return Array(minimal.suffix(byteCount))
            }
            return [UInt8](repeating: 0, count: byteCount - minimal.count) + minimal
        }

        /// Unsigned comparison: `-1` if `a < b`, `0` if `a == b`, `+1` if `a > b`.
        static func compare(_ a: BigUInt, _ b: BigUInt) -> Int {
            if a.limbs.count != b.limbs.count {
                return a.limbs.count < b.limbs.count ? -1 : 1
            }
            for i in stride(from: a.limbs.count - 1, through: 0, by: -1) {
                if a.limbs[i] != b.limbs[i] {
                    return a.limbs[i] < b.limbs[i] ? -1 : 1
                }
            }
            return 0
        }

        /// Subtract `b` from `a` assuming `a >= b`.
        static func subtract(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
            var out = a.limbs
            var borrow: Int64 = 0
            for i in 0..<out.count {
                let bv: Int64 = i < b.limbs.count ? Int64(b.limbs[i]) : 0
                let diff = Int64(out[i]) - bv - borrow
                if diff < 0 {
                    out[i] = UInt32(truncatingIfNeeded: diff + (1 << 32))
                    borrow = 1
                } else {
                    out[i] = UInt32(truncatingIfNeeded: diff)
                    borrow = 0
                }
            }
            return BigUInt(limbs: out)
        }

        /// Schoolbook multiplication `a * b`.
        static func multiply(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
            if a.isZero || b.isZero { return .zero }
            var out = [UInt32](repeating: 0, count: a.limbs.count + b.limbs.count)
            for i in 0..<a.limbs.count {
                let ai = UInt64(a.limbs[i])
                var carry: UInt64 = 0
                for j in 0..<b.limbs.count {
                    let prod = ai * UInt64(b.limbs[j]) + UInt64(out[i + j]) + carry
                    out[i + j] = UInt32(truncatingIfNeeded: prod)
                    carry = prod >> 32
                }
                out[i + b.limbs.count] = UInt32(truncatingIfNeeded: UInt64(out[i + b.limbs.count]) + carry)
            }
            return BigUInt(limbs: out)
        }

        /// Left-shift by `bits` bits (`>= 0`).
        func shiftedLeft(_ bits: Int) -> BigUInt {
            if isZero || bits == 0 { return self }
            let wordShift = bits >> 5
            let bitShift = bits & 31
            var out = [UInt32](repeating: 0, count: limbs.count + wordShift + (bitShift == 0 ? 0 : 1))
            if bitShift == 0 {
                for i in 0..<limbs.count {
                    out[i + wordShift] = limbs[i]
                }
            } else {
                var carry: UInt32 = 0
                for i in 0..<limbs.count {
                    let val = limbs[i]
                    out[i + wordShift] = (val << bitShift) | carry
                    carry = val >> (32 - bitShift)
                }
                out[limbs.count + wordShift] = carry
            }
            return BigUInt(limbs: out)
        }

        /// Exact Euclidean remainder `a % mod` (`mod > 0`) via binary restoring long division.
        static func modulo(_ a: BigUInt, _ mod: BigUInt) -> BigUInt {
            precondition(!mod.isZero, "Division by zero in BigUInt.modulo")
            if compare(a, mod) < 0 { return a }
            var rem = a
            let modBits = mod.bitWidth
            while compare(rem, mod) >= 0 {
                var shift = rem.bitWidth - modBits
                var shifted = mod.shiftedLeft(shift)
                if compare(rem, shifted) < 0 {
                    shift -= 1
                    shifted = mod.shiftedLeft(shift)
                }
                rem = subtract(rem, shifted)
            }
            return rem
        }

        /// Modular exponentiation `base^exponent mod modulus` via 64-bit CIOS Montgomery
        /// multiplication (`CBigIntMath.aftertalk_montgomery_pow_u64`) for odd moduli such as
        /// the 512-bit ARD 1.2 DH prime `P`, with a pure-Swift fallback when `CBigIntMath` is
        /// unavailable or `modulus` is even.
        ///
        /// Keeps 512-bit ARD 1.2 DHEX key agreement under ~2 ms even in unoptimized Debug
        /// builds so ANA/ARD handshakes never starve Swift's cooperative thread pool.
        static func modPow(_ base: BigUInt, _ exponent: BigUInt, _ modulus: BigUInt) -> BigUInt {
            if modulus == .one { return .zero }
            let bits = exponent.bitWidth
            guard bits > 0 else { return .one }

            // Fast path: odd modulus (always true for ARD 1.2 512-bit DH prime P ending in 0xD7).
            if let low = modulus.limbs.first, (low & 1) == 1 {
                #if canImport(CBigIntMath)
                func packU64(_ src: [UInt32]) -> [UInt64] {
                    let count = (src.count + 1) / 2
                    var out = [UInt64](repeating: 0, count: count)
                    for i in 0..<count {
                        let lo = UInt64(src[2 * i])
                        let hi = (2 * i + 1 < src.count) ? UInt64(src[2 * i + 1]) : 0
                        out[i] = lo | (hi << 32)
                    }
                    return out
                }

                let mod64 = packU64(modulus.limbs)
                let base64 = packU64(modulo(base, modulus).limbs)
                let exp64 = packU64(exponent.limbs)
                let n64 = mod64.count
                var out64 = [UInt64](repeating: 0, count: n64)

                let ok: Int32 = unsafe ANACrypto.withBufferPointerCompat(base64) { baseBuf in
                    unsafe ANACrypto.withBufferPointerCompat(exp64) { expBuf in
                        unsafe ANACrypto.withBufferPointerCompat(mod64) { modBuf in
                            unsafe ANACrypto.withMutableBufferPointerCompat(&out64) { outBuf in
                                unsafe aftertalk_montgomery_pow_u64(
                                    baseBuf.baseAddress,
                                    baseBuf.count,
                                    expBuf.baseAddress,
                                    expBuf.count,
                                    modBuf.baseAddress,
                                    n64,
                                    outBuf.baseAddress
                                )
                            }
                        }
                    }
                }
                if ok == 1 {
                    var out32 = [UInt32](repeating: 0, count: n64 * 2)
                    for i in 0..<n64 {
                        let v = out64[i]
                        out32[2 * i] = UInt32(truncatingIfNeeded: v)
                        out32[2 * i + 1] = UInt32(truncatingIfNeeded: v >> 32)
                    }
                    return BigUInt(limbs: out32)
                }
                #endif

                let n = modulus.limbs.count
                let modLimbs = modulus.limbs
                var inv: UInt32 = 1
                for _ in 0..<5 {
                    inv = inv &* (2 &- modLimbs[0] &* inv)
                }
                let n0Prime: UInt32 = 0 &- inv

                var r2Limbs = [UInt32](repeating: 0, count: 2 * n + 1)
                r2Limbs[2 * n] = 1
                let r2Mod = modulo(BigUInt(limbs: r2Limbs), modulus)
                let r2 = padLimbs(r2Mod.limbs, count: n)
                let baseReduced = padLimbs(modulo(base, modulus).limbs, count: n)
                let oneLimbs = padLimbs([1], count: n)
                var scratch = [UInt32](repeating: 0, count: n + 2)
                var baseBar = [UInt32](repeating: 0, count: n)
                var resBar = [UInt32](repeating: 0, count: n)
                var tmp = [UInt32](repeating: 0, count: n)
                montMul32(baseReduced, r2, modLimbs, n0Prime, scratch: &scratch, out: &baseBar)
                montMul32(oneLimbs, r2, modLimbs, n0Prime, scratch: &scratch, out: &resBar)

                for i in stride(from: bits - 1, through: 0, by: -1) {
                    montMul32(resBar, resBar, modLimbs, n0Prime, scratch: &scratch, out: &tmp)
                    swap(&resBar, &tmp)
                    if exponent.bit(at: i) {
                        montMul32(resBar, baseBar, modLimbs, n0Prime, scratch: &scratch, out: &tmp)
                        swap(&resBar, &tmp)
                    }
                }
                montMul32(resBar, oneLimbs, modLimbs, n0Prime, scratch: &scratch, out: &tmp)
                return BigUInt(limbs: tmp)
            }

            // General fallback for even moduli.
            var result = BigUInt.one
            let baseMod = modulo(base, modulus)
            for i in stride(from: bits - 1, through: 0, by: -1) {
                result = modulo(multiply(result, result), modulus)
                if exponent.bit(at: i) {
                    result = modulo(multiply(result, baseMod), modulus)
                }
            }
            return result
        }

        private static func padLimbs(_ limbs: [UInt32], count: Int) -> [UInt32] {
            if limbs.count >= count { return Array(limbs.prefix(count)) }
            return limbs + [UInt32](repeating: 0, count: count - limbs.count)
        }

        private static func montMul32(
            _ a: [UInt32],
            _ b: [UInt32],
            _ mod: [UInt32],
            _ n0Prime: UInt32,
            scratch t: inout [UInt32],
            out: inout [UInt32]
        ) {
            let n = mod.count
            for k in 0..<(n + 2) { t[k] = 0 }
            for i in 0..<n {
                let ai = UInt64(a[i])
                var carry: UInt64 = 0
                for j in 0..<n {
                    let sum = UInt64(t[j]) &+ ai &* UInt64(b[j]) &+ carry
                    t[j] = UInt32(truncatingIfNeeded: sum)
                    carry = sum >> 32
                }
                let s1 = UInt64(t[n]) &+ carry
                t[n] = UInt32(truncatingIfNeeded: s1)
                t[n + 1] = UInt32(truncatingIfNeeded: s1 >> 32)
                let m = UInt64(t[0] &* n0Prime)
                var c2: UInt64 = (UInt64(t[0]) &+ m &* UInt64(mod[0])) >> 32
                for j in 1..<n {
                    let sum = UInt64(t[j]) &+ m &* UInt64(mod[j]) &+ c2
                    t[j - 1] = UInt32(truncatingIfNeeded: sum)
                    c2 = sum >> 32
                }
                let s2 = UInt64(t[n]) &+ c2
                t[n - 1] = UInt32(truncatingIfNeeded: s2)
                t[n] = t[n + 1] &+ UInt32(truncatingIfNeeded: s2 >> 32)
                t[n + 1] = 0
            }
            var needsSub = t[n] != 0
            if !needsSub {
                for i in stride(from: n - 1, through: 0, by: -1) {
                    if t[i] != mod[i] {
                        needsSub = t[i] > mod[i]
                        break
                    }
                    if i == 0 { needsSub = true }
                }
            }
            if needsSub {
                var borrow: Int64 = 0
                for i in 0..<n {
                    let diff = Int64(t[i]) - Int64(mod[i]) - borrow
                    if diff < 0 {
                        out[i] = UInt32(truncatingIfNeeded: diff + (1 << 32))
                        borrow = 1
                    } else {
                        out[i] = UInt32(truncatingIfNeeded: diff)
                        borrow = 0
                    }
                }
            } else {
                for i in 0..<n { out[i] = t[i] }
            }
        }
    }

    #if canImport(CBigIntMath)
    /// Cross-Swift-version (6.2/6.3 & 6.4+) strict-memory-safety wrapper for `Array.withUnsafeBufferPointer`.
    @unsafe
    private static func withBufferPointerCompat<T, R>(
        _ array: [T],
        _ body: (UnsafeBufferPointer<T>) throws -> R
    ) rethrows -> R {
        #if compiler(>=6.4)
        return try array.withUnsafeBufferPointer { buf in
            try unsafe body(buf)
        }
        #else
        return try unsafe array.withUnsafeBufferPointer { buf in
            try unsafe body(buf)
        }
        #endif
    }

    /// Cross-Swift-version (6.2/6.3 & 6.4+) strict-memory-safety wrapper for `Array.withUnsafeMutableBufferPointer`.
    @unsafe
    private static func withMutableBufferPointerCompat<T, R>(
        _ array: inout [T],
        _ body: (UnsafeMutableBufferPointer<T>) throws -> R
    ) rethrows -> R {
        #if compiler(>=6.4)
        return try array.withUnsafeMutableBufferPointer { buf in
            try unsafe body(buf)
        }
        #else
        return try unsafe array.withUnsafeMutableBufferPointer { buf in
            try unsafe body(buf)
        }
        #endif
    }
    #endif

    // MARK: - Pure-Swift MD5 (RFC 1321)

    /// Compute the 16-byte MD5 message digest per RFC 1321.
    ///
    /// Used by ARD 1.2 `"DHEX"` (`FUN_00016f6c @ 0x00016f6c` / `FUN_0001137c`) to derive the
    /// 16-byte AES-128-ECB key from the 64-byte Diffie-Hellman shared-secret buffer.
    public static func md5(_ data: Data) -> Data {
        let s: [UInt32] = [
            7, 12, 17, 22,  7, 12, 17, 22,  7, 12, 17, 22,  7, 12, 17, 22,
            5,  9, 14, 20,  5,  9, 14, 20,  5,  9, 14, 20,  5,  9, 14, 20,
            4, 11, 16, 23,  4, 11, 16, 23,  4, 11, 16, 23,  4, 11, 16, 23,
            6, 10, 15, 21,  6, 10, 15, 21,  6, 10, 15, 21,  6, 10, 15, 21,
        ]
        // RFC 1321 §3.4 sine table T[i] = floor(2^32 * abs(sin(i + 1))).
        let k: [UInt32] = [
            0xD76AA478, 0xE8C7B756, 0x242070DB, 0xC1BDCEEE,
            0xF57C0FAF, 0x4787C62A, 0xA8304613, 0xFD469501,
            0x698098D8, 0x8B44F7AF, 0xFFFF5BB1, 0x895CD7BE,
            0x6B901122, 0xFD987193, 0xA679438E, 0x49B40821,
            0xF61E2562, 0xC040B340, 0x265E5A51, 0xE9B6C7AA,
            0xD62F105D, 0x02441453, 0xD8A1E681, 0xE7D3FBC8,
            0x21E1CDE6, 0xC33707D6, 0xF4D50D87, 0x455A14ED,
            0xA9E3E905, 0xFCEFA3F8, 0x676F02D9, 0x8D2A4C8A,
            0xFFFA3942, 0x8771F681, 0x6D9D6122, 0xFDE5380C,
            0xA4BEEA44, 0x4BDECFA9, 0xF6BB4B60, 0xBEBFBC70,
            0x289B7EC6, 0xEAA127FA, 0xD4EF3085, 0x04881D05,
            0xD9D4D039, 0xE6DB99E5, 0x1FA27CF8, 0xC4AC5665,
            0xF4292244, 0x432AFF97, 0xAB9423A7, 0xFC93A039,
            0x655B59C3, 0x8F0CCC92, 0xFFEFF47D, 0x85845DD1,
            0x6FA87E4F, 0xFE2CE6E0, 0xA3014314, 0x4E0811A1,
            0xF7537E82, 0xBD3AF235, 0x2AD7D2BB, 0xEB86D391,
        ]

        // RFC 1321 §3.1–§3.2 padding: append 0x80, zero pad to 56 mod 64, then 64-bit LE bit length.
        var msg = [UInt8](data)
        let bitLen = UInt64(msg.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 0, through: 56, by: 8) {
            msg.append(UInt8((bitLen >> shift) & 0xFF))
        }

        // RFC 1321 §3.3 initial chaining values.
        var a0: UInt32 = 0x6745_2301
        var b0: UInt32 = 0xEFCD_AB89
        var c0: UInt32 = 0x98BA_DCFE
        var d0: UInt32 = 0x1032_5476

        var m = [UInt32](repeating: 0, count: 16)
        var offset = 0
        while offset < msg.count {
            for j in 0..<16 {
                let p = offset + j * 4
                m[j] = UInt32(msg[p])
                    | (UInt32(msg[p + 1]) << 8)
                    | (UInt32(msg[p + 2]) << 16)
                    | (UInt32(msg[p + 3]) << 24)
            }

            var a = a0, b = b0, c = c0, d = d0
            for i in 0..<64 {
                let f: UInt32
                let g: Int
                if i < 16 {
                    f = (b & c) | ((~b) & d)
                    g = i
                } else if i < 32 {
                    f = (d & b) | ((~d) & c)
                    g = (5 * i + 1) % 16
                } else if i < 48 {
                    f = b ^ c ^ d
                    g = (3 * i + 5) % 16
                } else {
                    f = c ^ (b | (~d))
                    g = (7 * i) % 16
                }
                let temp = d
                d = c
                c = b
                let sum = a &+ f &+ k[i] &+ m[g]
                let rot = (sum << s[i]) | (sum >> (32 - s[i]))
                b = b &+ rot
                a = temp
            }

            a0 = a0 &+ a
            b0 = b0 &+ b
            c0 = c0 &+ c
            d0 = d0 &+ d
            offset += 64
        }

        var digest = Data(capacity: 16)
        for word in [a0, b0, c0, d0] {
            digest.append(UInt8(word & 0xFF))
            digest.append(UInt8((word >> 8) & 0xFF))
            digest.append(UInt8((word >> 16) & 0xFF))
            digest.append(UInt8((word >> 24) & 0xFF))
        }
        return digest
    }

    // MARK: - Pure-Swift SHA-1 (FIPS PUB 180-4)

    /// Compute the 20-byte SHA-1 digest per FIPS PUB 180-4 §6.1.
    ///
    /// Used by ARD 1.0 OS X legacy authentication (`0x006E`, `Remote Desktop` `FUN_0007e698`).
    public static func sha1(_ data: Data) -> Data {
        var msg = [UInt8](data)
        let bitLen = UInt64(msg.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            msg.append(UInt8((bitLen >> shift) & 0xFF))
        }

        var h0: UInt32 = 0x6745_2301
        var h1: UInt32 = 0xEFCD_AB89
        var h2: UInt32 = 0x98BA_DCFE
        var h3: UInt32 = 0x1032_5476
        var h4: UInt32 = 0xC3D2_E1F0

        var w = [UInt32](repeating: 0, count: 80)
        var offset = 0
        while offset < msg.count {
            for i in 0..<16 {
                let p = offset + i * 4
                w[i] = (UInt32(msg[p]) << 24)
                    | (UInt32(msg[p + 1]) << 16)
                    | (UInt32(msg[p + 2]) << 8)
                    | UInt32(msg[p + 3])
            }
            for i in 16..<80 {
                let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
                w[i] = (x << 1) | (x >> 31)
            }

            var a = h0, b = h1, c = h2, d = h3, e = h4
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                if i < 20 {
                    f = (b & c) | ((~b) & d)
                    k = 0x5A82_7999
                } else if i < 40 {
                    f = b ^ c ^ d
                    k = 0x6ED9_EBA1
                } else if i < 60 {
                    f = (b & c) | (b & d) | (c & d)
                    k = 0x8F1B_BCDC
                } else {
                    f = b ^ c ^ d
                    k = 0xCA62_C1D6
                }
                let temp = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[i]
                e = d
                d = c
                c = (b << 30) | (b >> 2)
                b = a
                a = temp
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
            offset += 64
        }

        var digest = Data(capacity: 20)
        for word in [h0, h1, h2, h3, h4] {
            digest.append(UInt8((word >> 24) & 0xFF))
            digest.append(UInt8((word >> 16) & 0xFF))
            digest.append(UInt8((word >> 8) & 0xFF))
            digest.append(UInt8(word & 0xFF))
        }
        return digest
    }

    // MARK: - ARD 1.0 OS X Legacy Auth (`0x006E`: UNIX `crypt()` + Nonce + SHA-1)

    /// Compute the traditional 2-character-salt UNIX `crypt(password, salt)` string on
    /// POSIX platforms (`Darwin` / `Glibc`), returning `nil` on WASI or if unavailable.
    ///
    /// Used for ARD 1.0 OS X Tier 2 authentication (`0x006E`, `Remote Desktop` `FUN_0000b08c`).
    public static func unixCrypt(password: String, salt: String) -> String? {
        #if canImport(Darwin)
        guard salt.count >= 2 else { return nil }
        #if compiler(>=6.4)
        return password.withCString { pwPtr in
            salt.withCString { saltPtr in
                guard let out = unsafe Darwin.crypt(pwPtr, saltPtr) else { return nil }
                return unsafe String(cString: out)
            }
        }
        #else
        return unsafe password.withCString { pwPtr in
            unsafe salt.withCString { saltPtr in
                guard let out = unsafe Darwin.crypt(pwPtr, saltPtr) else { return nil }
                return unsafe String(cString: out)
            }
        }
        #endif
        #else
        // On Linux Glibc, `crypt` lives in libcrypt (`-lcrypt`) which is not linked by default;
        // on WASI, POSIX `crypt` does not exist. Return nil so ARD 1.2 clients fall back cleanly.
        return nil
        #endif
    }

    /// Compute the 20-byte SHA-1 proof for ARD 1.0 OS X (`0x006E`) authentication
    /// (`Remote Desktop` `FUN_0000b08c` & `FUN_0007e698`).
    ///
    /// Wire construction: `SHA-1(challenge8B || first10BytesOfCrypt(password, salt2))` (18 bytes).
    /// Returns `nil` if `unixCrypt` is unavailable on the current platform.
    public static func ard10ChallengeResponse(
        password: String,
        salt2: [UInt8],
        challenge8: Data
    ) -> Data? {
        guard salt2.count >= 2, challenge8.count == 8 else { return nil }
        let saltStr = String(bytes: salt2.prefix(2), encoding: .isoLatin1) ?? ""
        guard let crypted = unixCrypt(password: password, salt: saltStr) else { return nil }
        let cryptBytes = Array(crypted.utf8.prefix(10))
        var input = Data(capacity: 18)
        input.append(challenge8)
        input.append(contentsOf: cryptBytes)
        if input.count < 18 {
            input.append(Data(repeating: 0, count: 18 - input.count))
        }
        return sha1(input)
    }

    // MARK: - Pure-Swift AES-128-ECB (FIPS PUB 197 / Rijndael Reference)

    /// Pure-Swift, WASI-safe **AES-128-ECB** block cipher matching the Paulo Barreto &
    /// Vincent Rijmen Rijndael implementation embedded in ARD 1.2 (`Remote Desktop`
    /// `FUN_0000ff0c` / `FUN_0001716c`; `ARD Agent` `FUN_00042444` / `FUN_000449d4`).
    ///
    /// Used in ARD 1.2 `"DHEX"` sessions for:
    /// 1. Encrypting the 128-byte (8 × 16-byte blocks) username + password block in `0x7D00`.
    /// 2. Encrypting the 48-byte (3 × 16-byte blocks) mouse & keyboard events in `0x20`.
    public struct AES128ECB: Sendable, Equatable {
        /// Expanded 11 round keys (`44` × `UInt32` words = 176 bytes, FIPS 197 §5.2).
        private let roundKeys: [UInt32]

        /// Standard FIPS 197 §5.1.1 forward S-box.
        private static let sbox: [UInt8] = [
            0x63, 0x7C, 0x77, 0x7B, 0xF2, 0x6B, 0x6F, 0xC5, 0x30, 0x01, 0x67, 0x2B, 0xFE, 0xD7, 0xAB, 0x76,
            0xCA, 0x82, 0xC9, 0x7D, 0xFA, 0x59, 0x47, 0xF0, 0xAD, 0xD4, 0xA2, 0xAF, 0x9C, 0xA4, 0x72, 0xC0,
            0xB7, 0xFD, 0x93, 0x26, 0x36, 0x3F, 0xF7, 0xCC, 0x34, 0xA5, 0xE5, 0xF1, 0x71, 0xD8, 0x31, 0x15,
            0x04, 0xC7, 0x23, 0xC3, 0x18, 0x96, 0x05, 0x9A, 0x07, 0x12, 0x80, 0xE2, 0xEB, 0x27, 0xB2, 0x75,
            0x09, 0x83, 0x2C, 0x1A, 0x1B, 0x6E, 0x5A, 0xA0, 0x52, 0x3B, 0xD6, 0xB3, 0x29, 0xE3, 0x2F, 0x84,
            0x53, 0xD1, 0x00, 0xED, 0x20, 0xFC, 0xB1, 0x5B, 0x6A, 0xCB, 0xBE, 0x39, 0x4A, 0x4C, 0x58, 0xCF,
            0xD0, 0xEF, 0xAA, 0xFB, 0x43, 0x4D, 0x33, 0x85, 0x45, 0xF9, 0x02, 0x7F, 0x50, 0x3C, 0x9F, 0xA8,
            0x51, 0xA3, 0x40, 0x8F, 0x92, 0x9D, 0x38, 0xF5, 0xBC, 0xB6, 0xDA, 0x21, 0x10, 0xFF, 0xF3, 0xD2,
            0xCD, 0x0C, 0x13, 0xEC, 0x5F, 0x97, 0x44, 0x17, 0xC4, 0xA7, 0x7E, 0x3D, 0x64, 0x5D, 0x19, 0x73,
            0x60, 0x81, 0x4F, 0xDC, 0x22, 0x2A, 0x90, 0x88, 0x46, 0xEE, 0xB8, 0x14, 0xDE, 0x5E, 0x0B, 0xDB,
            0xE0, 0x32, 0x3A, 0x0A, 0x49, 0x06, 0x24, 0x5C, 0xC2, 0xD3, 0xAC, 0x62, 0x91, 0x95, 0xE4, 0x79,
            0xE7, 0xC8, 0x37, 0x6D, 0x8D, 0xD5, 0x4E, 0xA9, 0x6C, 0x56, 0xF4, 0xEA, 0x65, 0x7A, 0xAE, 0x08,
            0xBA, 0x78, 0x25, 0x2E, 0x1C, 0xA6, 0xB4, 0xC6, 0xE8, 0xDD, 0x74, 0x1F, 0x4B, 0xBD, 0x8B, 0x8A,
            0x70, 0x3E, 0xB5, 0x66, 0x48, 0x03, 0xF6, 0x0E, 0x61, 0x35, 0x57, 0xB9, 0x86, 0xC1, 0x1D, 0x9E,
            0xE1, 0xF8, 0x98, 0x11, 0x69, 0xD9, 0x8E, 0x94, 0x9B, 0x1E, 0x87, 0xE9, 0xCE, 0x55, 0x28, 0xDF,
            0x8C, 0xA1, 0x89, 0x0D, 0xBF, 0xE6, 0x42, 0x68, 0x41, 0x99, 0x2D, 0x0F, 0xB0, 0x54, 0xBB, 0x16,
        ]

        /// Standard FIPS 197 §5.3.2 inverse S-box.
        private static let invSbox: [UInt8] = [
            0x52, 0x09, 0x6A, 0xD5, 0x30, 0x36, 0xA5, 0x38, 0xBF, 0x40, 0xA3, 0x9E, 0x81, 0xF3, 0xD7, 0xFB,
            0x7C, 0xE3, 0x39, 0x82, 0x9B, 0x2F, 0xFF, 0x87, 0x34, 0x8E, 0x43, 0x44, 0xC4, 0xDE, 0xE9, 0xCB,
            0x54, 0x7B, 0x94, 0x32, 0xA6, 0xC2, 0x23, 0x3D, 0xEE, 0x4C, 0x95, 0x0B, 0x42, 0xFA, 0xC3, 0x4E,
            0x08, 0x2E, 0xA1, 0x66, 0x28, 0xD9, 0x24, 0xB2, 0x76, 0x5B, 0xA2, 0x49, 0x6D, 0x8B, 0xD1, 0x25,
            0x72, 0xF8, 0xF6, 0x64, 0x86, 0x68, 0x98, 0x16, 0xD4, 0xA4, 0x5C, 0xCC, 0x5D, 0x65, 0xB6, 0x92,
            0x6C, 0x70, 0x48, 0x50, 0xFD, 0xED, 0xB9, 0xDA, 0x5E, 0x15, 0x46, 0x57, 0xA7, 0x8D, 0x9D, 0x84,
            0x90, 0xD8, 0xAB, 0x00, 0x8C, 0xBC, 0xD3, 0x0A, 0xF7, 0xE4, 0x58, 0x05, 0xB8, 0xB3, 0x45, 0x06,
            0xD0, 0x2C, 0x1E, 0x8F, 0xCA, 0x3F, 0x0F, 0x02, 0xC1, 0xAF, 0xBD, 0x03, 0x01, 0x13, 0x8A, 0x6B,
            0x3A, 0x91, 0x11, 0x41, 0x4F, 0x67, 0xDC, 0xEA, 0x97, 0xF2, 0xCF, 0xCE, 0xF0, 0xB4, 0xE6, 0x73,
            0x96, 0xAC, 0x74, 0x22, 0xE7, 0xAD, 0x35, 0x85, 0xE2, 0xF9, 0x37, 0xE8, 0x1C, 0x75, 0xDF, 0x6E,
            0x47, 0xF1, 0x1A, 0x71, 0x1D, 0x29, 0xC5, 0x89, 0x6F, 0xB7, 0x62, 0x0E, 0xAA, 0x18, 0xBE, 0x1B,
            0xFC, 0x56, 0x3E, 0x4B, 0xC6, 0xD2, 0x79, 0x20, 0x9A, 0xDB, 0xC0, 0xFE, 0x78, 0xCD, 0x5A, 0xF4,
            0x1F, 0xDD, 0xA8, 0x33, 0x88, 0x07, 0xC7, 0x31, 0xB1, 0x12, 0x10, 0x59, 0x27, 0x80, 0xEC, 0x5F,
            0x60, 0x51, 0x7F, 0xA9, 0x19, 0xB5, 0x4A, 0x0D, 0x2D, 0xE5, 0x7A, 0x9F, 0x93, 0xC9, 0x9C, 0xEF,
            0xA0, 0xE0, 0x3B, 0x4D, 0xAE, 0x2A, 0xF5, 0xB0, 0xC8, 0xEB, 0xBB, 0x3C, 0x83, 0x53, 0x99, 0x61,
            0x17, 0x2B, 0x04, 0x7E, 0xBA, 0x77, 0xD6, 0x26, 0xE1, 0x69, 0x14, 0x63, 0x55, 0x21, 0x0C, 0x7D,
        ]

        /// FIPS 197 §5.2 round constants `Rcon[1...10]`.
        private static let rcon: [UInt32] = [
            0x0100_0000, 0x0200_0000, 0x0400_0000, 0x0800_0000, 0x1000_0000,
            0x2000_0000, 0x4000_0000, 0x8000_0000, 0x1B00_0000, 0x3600_0000,
        ]

        /// Expand a 16-byte (128-bit) key into the 11-round AES-128 key schedule (FIPS 197 §5.2).
        public init?(key: Data) {
            guard key.count == 16 else { return nil }
            let kb = [UInt8](key)
            var w = [UInt32](repeating: 0, count: 44)
            for i in 0..<4 {
                w[i] = (UInt32(kb[4 * i]) << 24)
                    | (UInt32(kb[4 * i + 1]) << 16)
                    | (UInt32(kb[4 * i + 2]) << 8)
                    | UInt32(kb[4 * i + 3])
            }
            for i in 4..<44 {
                var temp = w[i - 1]
                if i % 4 == 0 {
                    // RotWord + SubWord + Rcon
                    temp = ((temp << 8) | (temp >> 24))
                    temp = (UInt32(Self.sbox[Int((temp >> 24) & 0xFF)]) << 24)
                        | (UInt32(Self.sbox[Int((temp >> 16) & 0xFF)]) << 16)
                        | (UInt32(Self.sbox[Int((temp >> 8) & 0xFF)]) << 8)
                        | UInt32(Self.sbox[Int(temp & 0xFF)])
                    temp ^= Self.rcon[(i / 4) - 1]
                }
                w[i] = w[i - 4] ^ temp
            }
            self.roundKeys = w
        }

        /// Encrypt an exact multiple-of-16-byte buffer in AES-128-ECB mode.
        public func encryptECB(_ plaintext: Data) -> Data? {
            guard plaintext.count % 16 == 0 else { return nil }
            let src = [UInt8](plaintext)
            var out = [UInt8](repeating: 0, count: src.count)
            var pos = 0
            while pos < src.count {
                let block = encryptBlock(Array(src[pos..<(pos + 16)]))
                out.replaceSubrange(pos..<(pos + 16), with: block)
                pos += 16
            }
            return Data(out)
        }

        /// Decrypt an exact multiple-of-16-byte buffer in AES-128-ECB mode.
        public func decryptECB(_ ciphertext: Data) -> Data? {
            guard ciphertext.count % 16 == 0 else { return nil }
            let src = [UInt8](ciphertext)
            var out = [UInt8](repeating: 0, count: src.count)
            var pos = 0
            while pos < src.count {
                let block = decryptBlock(Array(src[pos..<(pos + 16)]))
                out.replaceSubrange(pos..<(pos + 16), with: block)
                pos += 16
            }
            return Data(out)
        }

        /// Encrypt a single 16-byte block per FIPS 197 §5.1.
        public func encryptBlock(_ input: [UInt8]) -> [UInt8] {
            var s = input
            addRoundKey(&s, round: 0)
            for round in 1...9 {
                subBytes(&s)
                shiftRows(&s)
                mixColumns(&s)
                addRoundKey(&s, round: round)
            }
            subBytes(&s)
            shiftRows(&s)
            addRoundKey(&s, round: 10)
            return s
        }

        /// Decrypt a single 16-byte block per FIPS 197 §5.3.
        public func decryptBlock(_ input: [UInt8]) -> [UInt8] {
            var s = input
            addRoundKey(&s, round: 10)
            for round in stride(from: 9, through: 1, by: -1) {
                invShiftRows(&s)
                invSubBytes(&s)
                addRoundKey(&s, round: round)
                invMixColumns(&s)
            }
            invShiftRows(&s)
            invSubBytes(&s)
            addRoundKey(&s, round: 0)
            return s
        }

        private func addRoundKey(_ s: inout [UInt8], round: Int) {
            let base = round * 4
            for col in 0..<4 {
                let w = roundKeys[base + col]
                let off = col * 4
                s[off] ^= UInt8((w >> 24) & 0xFF)
                s[off + 1] ^= UInt8((w >> 16) & 0xFF)
                s[off + 2] ^= UInt8((w >> 8) & 0xFF)
                s[off + 3] ^= UInt8(w & 0xFF)
            }
        }

        private func subBytes(_ s: inout [UInt8]) {
            for i in 0..<16 { s[i] = Self.sbox[Int(s[i])] }
        }

        private func invSubBytes(_ s: inout [UInt8]) {
            for i in 0..<16 { s[i] = Self.invSbox[Int(s[i])] }
        }

        private func shiftRows(_ s: inout [UInt8]) {
            // Column-major 4x4 state: element (row, col) is at index col*4 + row.
            let t1 = s[1]; s[1] = s[5]; s[5] = s[9]; s[9] = s[13]; s[13] = t1
            let t2a = s[2], t2b = s[6]; s[2] = s[10]; s[6] = s[14]; s[10] = t2a; s[14] = t2b
            let t3 = s[15]; s[15] = s[11]; s[11] = s[7]; s[7] = s[3]; s[3] = t3
        }

        private func invShiftRows(_ s: inout [UInt8]) {
            let t1 = s[13]; s[13] = s[9]; s[9] = s[5]; s[5] = s[1]; s[1] = t1
            let t2a = s[2], t2b = s[6]; s[2] = s[10]; s[6] = s[14]; s[10] = t2a; s[14] = t2b
            let t3 = s[3]; s[3] = s[7]; s[7] = s[11]; s[11] = s[15]; s[15] = t3
        }

        @inline(__always)
        private static func xtime(_ x: UInt8) -> UInt8 {
            let hi = (x & 0x80) != 0
            return (x << 1) ^ (hi ? 0x1B : 0x00)
        }

        @inline(__always)
        private static func gfMul(_ a: UInt8, _ b: UInt8) -> UInt8 {
            var p: UInt8 = 0
            var aa = a
            var bb = b
            for _ in 0..<8 {
                if (bb & 1) != 0 { p ^= aa }
                aa = xtime(aa)
                bb >>= 1
            }
            return p
        }

        private func mixColumns(_ s: inout [UInt8]) {
            for col in 0..<4 {
                let i = col * 4
                let a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3]
                let t = a0 ^ a1 ^ a2 ^ a3
                s[i] = a0 ^ t ^ Self.xtime(a0 ^ a1)
                s[i + 1] = a1 ^ t ^ Self.xtime(a1 ^ a2)
                s[i + 2] = a2 ^ t ^ Self.xtime(a2 ^ a3)
                s[i + 3] = a3 ^ t ^ Self.xtime(a3 ^ a0)
            }
        }

        private func invMixColumns(_ s: inout [UInt8]) {
            for col in 0..<4 {
                let i = col * 4
                let a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3]
                s[i] = Self.gfMul(a0, 0x0E) ^ Self.gfMul(a1, 0x0B) ^ Self.gfMul(a2, 0x0D) ^ Self.gfMul(a3, 0x09)
                s[i + 1] = Self.gfMul(a0, 0x09) ^ Self.gfMul(a1, 0x0E) ^ Self.gfMul(a2, 0x0B) ^ Self.gfMul(a3, 0x0D)
                s[i + 2] = Self.gfMul(a0, 0x0D) ^ Self.gfMul(a1, 0x09) ^ Self.gfMul(a2, 0x0E) ^ Self.gfMul(a3, 0x0B)
                s[i + 3] = Self.gfMul(a0, 0x0B) ^ Self.gfMul(a1, 0x0D) ^ Self.gfMul(a2, 0x09) ^ Self.gfMul(a3, 0x0E)
            }
        }
    }
}
