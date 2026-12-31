// BigUInt.swift
// Utilities
//
// Pure-Swift arbitrary-precision unsigned integer with Montgomery modular
// exponentiation for the AFP Diffie-Hellman UAMs (DHX2 and DHCAST128) and the Apple Remote
// Desktop 1.2 "DHEX" login.
// Zero external dependencies; compatible with macOS, Linux, and WASI.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
#if canImport(CBigIntMath)
import CBigIntMath
#endif

/// Arbitrary-precision unsigned integer stored in little-endian 64-bit limbs.
public struct BigUInt: Sendable, Equatable, Comparable {
    /// Limbs in little-endian order (`limbs[0]` is least significant).
    /// Invariant: never has trailing zero limbs (`0` is represented by `[]`).
    private var limbs: [UInt64]

    public init(_ value: UInt64 = 0) {
        self.limbs = value == 0 ? [] : [value]
    }

    private init(limbs: [UInt64]) {
        self.limbs = limbs
        self.normalize()
    }

    /// Initialize from unsigned big-endian bytes.
    public init(bigEndianBytes bytes: [UInt8]) {
        let trimmed = bytes.drop(while: { $0 == 0 })
        guard !trimmed.isEmpty else {
            self.limbs = []
            return
        }
        let byteCount = trimmed.count
        let limbCount = (byteCount + 7) / 8
        var result = [UInt64](repeating: 0, count: limbCount)
        var idx = trimmed.endIndex
        for limbIndex in 0..<limbCount {
            var limb: UInt64 = 0
            for shift in 0..<8 {
                guard idx > trimmed.startIndex else { break }
                idx = trimmed.index(before: idx)
                limb |= UInt64(trimmed[idx]) << (shift * 8)
            }
            result[limbIndex] = limb
        }
        self.limbs = result
        self.normalize()
    }

    /// Initialize from unsigned big-endian `Data`.
    public init(bigEndianData data: Data) {
        self.init(bigEndianBytes: Array(data))
    }

    public var isZero: Bool {
        limbs.isEmpty
    }

    public var isOdd: Bool {
        guard let first = limbs.first else { return false }
        return (first & 1) != 0
    }

    public var bitWidth: Int {
        guard let last = limbs.last else { return 0 }
        return (limbs.count - 1) * 64 + (64 - last.leadingZeroBitCount)
    }

    /// Minimal big-endian byte representation (returns `[0]` for zero).
    public func minimalBigEndianBytes() -> [UInt8] {
        guard !limbs.isEmpty else { return [0] }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(limbs.count * 8)
        for i in stride(from: limbs.count - 1, through: 0, by: -1) {
            let limb = limbs[i]
            for shift in stride(from: 56, through: 0, by: -8) {
                let byte = UInt8(truncatingIfNeeded: limb >> shift)
                if !bytes.isEmpty || byte != 0 {
                    bytes.append(byte)
                }
            }
        }
        return bytes.isEmpty ? [0] : bytes
    }

    /// Fixed-length big-endian representation, left-padded with `0x00` bytes.
    /// If the value has more bytes than `length`, the least-significant `length` bytes are returned.
    public func bigEndianBytes(paddedTo length: Int) -> [UInt8] {
        guard length > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: length)
        var outPos = length - 1
        outer: for limb in limbs {
            for shift in 0..<8 {
                out[outPos] = UInt8(truncatingIfNeeded: limb >> (shift * 8))
                if outPos == 0 {
                    break outer
                }
                outPos -= 1
            }
        }
        return out
    }

    /// Best-effort zeroization of internal limb storage.
    public mutating func zeroFill() {
        for i in limbs.indices {
            limbs[i] = 0
        }
        limbs.removeAll(keepingCapacity: false)
    }

    // MARK: - Comparison

    public static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    // MARK: - Basic Arithmetic

    public func adding(_ rhs: BigUInt) -> BigUInt {
        let maxCount = max(limbs.count, rhs.limbs.count)
        var result = [UInt64](repeating: 0, count: maxCount)
        var carry: UInt64 = 0
        for i in 0..<maxCount {
            let a = i < limbs.count ? limbs[i] : 0
            let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
            let (sum, nextCarry) = Self.addWithCarry(a, b, carry)
            result[i] = sum
            carry = nextCarry
        }
        if carry != 0 {
            result.append(carry)
        }
        return BigUInt(limbs: result)
    }

    /// Subtract `rhs` from `self`. Precondition: `self >= rhs` (clamps to 0 if `self < rhs`).
    public func subtracting(_ rhs: BigUInt) -> BigUInt {
        guard self >= rhs else { return BigUInt(0) }
        var result = limbs
        var borrow: UInt64 = 0
        for i in 0..<result.count {
            let b = i < rhs.limbs.count ? rhs.limbs[i] : 0
            let (d1, b1) = result[i].subtractingReportingOverflow(b)
            let (d2, b2) = d1.subtractingReportingOverflow(borrow)
            result[i] = d2
            borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
        }
        return BigUInt(limbs: result)
    }

    public func multiplied(by rhs: BigUInt) -> BigUInt {
        guard !isZero && !rhs.isZero else { return BigUInt(0) }
        var result = [UInt64](repeating: 0, count: limbs.count + rhs.limbs.count)
        for i in 0..<limbs.count {
            let ai = limbs[i]
            var carry: UInt64 = 0
            for j in 0..<rhs.limbs.count {
                let (hi, lo) = ai.multipliedFullWidth(by: rhs.limbs[j])
                let (sum, c) = Self.addWithCarry(result[i + j], lo, carry)
                result[i + j] = sum
                carry = hi &+ c
            }
            result[i + rhs.limbs.count] &+= carry
        }
        return BigUInt(limbs: result)
    }

    /// Remainder `self mod modulus`. Returns 0 if `modulus == 0`.
    public func remainder(dividingBy modulus: BigUInt) -> BigUInt {
        guard !modulus.isZero else { return BigUInt(0) }
        if self < modulus { return self }
        if self == modulus { return BigUInt(0) }

        let shift = self.bitWidth - modulus.bitWidth
        var rem = self
        var divisor = modulus.shiftedLeft(by: shift)
        for _ in 0...shift {
            if rem >= divisor {
                rem = rem.subtracting(divisor)
            }
            divisor.shiftRightByOne()
        }
        return rem
    }

    /// Compute `(self ^ exponent) mod modulus`.
    /// Uses 64-bit CIOS Montgomery multiplication for odd moduli (all DH primes).
    public func modularPow(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        guard !modulus.isZero && modulus != BigUInt(1) else { return BigUInt(0) }
        if exponent.isZero { return BigUInt(1) }

        let base = self.remainder(dividingBy: modulus)
        if base.isZero { return BigUInt(0) }

        if modulus.isOdd {
            return Self.montgomeryPow(base: base, exponent: exponent, modulus: modulus)
        } else {
            return Self.binaryPow(base: base, exponent: exponent, modulus: modulus)
        }
    }

    /// Increment a 128-bit (16-byte) big-endian unsigned integer by 1 (wrapping mod 2^128).
    /// Used by DHX2 and DHCAST128 for `clientNonce + 1` and `serverNonce + 1`.
    public static func incrementBigEndian128(_ bytes: [UInt8]) -> [UInt8] {
        var out = bytes
        var carry: UInt16 = 1
        for i in stride(from: out.count - 1, through: 0, by: -1) {
            let sum = UInt16(out[i]) + carry
            out[i] = UInt8(sum & 0xFF)
            carry = sum >> 8
            if carry == 0 { break }
        }
        return out
    }

    // MARK: - Private Helpers

    private mutating func normalize() {
        while limbs.last == 0 {
            limbs.removeLast()
        }
    }

    @inline(__always)
    private func bit(at index: Int) -> Bool {
        let limbIdx = index >> 6
        guard limbIdx < limbs.count else { return false }
        return ((limbs[limbIdx] >> (index & 63)) & 1) != 0
    }

    private func shiftedLeft(by bits: Int) -> BigUInt {
        guard !isZero, bits > 0 else { return self }
        let wordShift = bits / 64
        let bitShift = bits % 64
        var result = [UInt64](repeating: 0, count: limbs.count + wordShift + (bitShift == 0 ? 0 : 1))
        if bitShift == 0 {
            for i in 0..<limbs.count {
                result[i + wordShift] = limbs[i]
            }
        } else {
            let invShift = 64 - bitShift
            var carry: UInt64 = 0
            for i in 0..<limbs.count {
                let limb = limbs[i]
                result[i + wordShift] = (limb << bitShift) | carry
                carry = limb >> invShift
            }
            result[limbs.count + wordShift] = carry
        }
        return BigUInt(limbs: result)
    }

    private mutating func shiftRightByOne() {
        guard !limbs.isEmpty else { return }
        var carry: UInt64 = 0
        for i in stride(from: limbs.count - 1, through: 0, by: -1) {
            let nextCarry = limbs[i] & 1
            limbs[i] = (limbs[i] >> 1) | (carry << 63)
            carry = nextCarry
        }
        normalize()
    }

    private mutating func doubleMod(_ modulus: BigUInt) {
        guard !limbs.isEmpty else { return }
        var carry: UInt64 = 0
        for i in 0..<limbs.count {
            let nextCarry = limbs[i] >> 63
            limbs[i] = (limbs[i] << 1) | carry
            carry = nextCarry
        }
        if carry != 0 {
            limbs.append(carry)
        }
        if self >= modulus {
            self = self.subtracting(modulus)
        }
    }

    @inline(__always)
    private static func addWithCarry(_ a: UInt64, _ b: UInt64, _ carry: UInt64) -> (sum: UInt64, carry: UInt64) {
        let (s1, o1) = a.addingReportingOverflow(b)
        let (s2, o2) = s1.addingReportingOverflow(carry)
        return (s2, (o1 ? 1 : 0) &+ (o2 ? 1 : 0))
    }

    private static func binaryPow(base: BigUInt, exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        var result = BigUInt(1)
        var current = base
        let bits = exponent.bitWidth
        for bitIdx in 0..<bits {
            if exponent.bit(at: bitIdx) {
                result = result.multiplied(by: current).remainder(dividingBy: modulus)
            }
            if bitIdx + 1 < bits {
                current = current.multiplied(by: current).remainder(dividingBy: modulus)
            }
        }
        return result
    }

    /// CIOS Montgomery modular exponentiation for odd `modulus`.
    ///
    /// Uses `CBigIntMath.aftertalk_montgomery_pow_u64` (zero-dependency C99 64-bit CIOS
    /// Montgomery with 4-bit fixed window) when available so 1024/2048-bit AFP DHX2 and
    /// DHCAST128 handshakes complete in ~5–35 ms even in unoptimized Debug builds instead
    /// of pinning Swift's cooperative thread pool for multiple seconds.
    private static func montgomeryPow(base: BigUInt, exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        let m = modulus.limbs
        let n = m.count

        #if canImport(CBigIntMath)
        var outLimbs = [UInt64](repeating: 0, count: n)
        let ok: Int32 = unsafe withBufferPointerCompat(base.limbs) { baseBuf in
            unsafe withBufferPointerCompat(exponent.limbs) { expBuf in
                unsafe withBufferPointerCompat(m) { modBuf in
                    unsafe withMutableBufferPointerCompat(&outLimbs) { outBuf in
                        unsafe aftertalk_montgomery_pow_u64(
                            baseBuf.baseAddress,
                            baseBuf.count,
                            expBuf.baseAddress,
                            expBuf.count,
                            modBuf.baseAddress,
                            n,
                            outBuf.baseAddress
                        )
                    }
                }
            }
        }
        if ok == 1 {
            return BigUInt(limbs: outLimbs)
        }
        #endif

        // Pure-Swift fallback for environments without CBigIntMath.
        let m0 = m[0]
        var inv: UInt64 = 1
        for _ in 0..<6 {
            inv = inv &* (2 &- m0 &* inv)
        }
        let m0inv = 0 &- inv

        var r2 = BigUInt(1)
        for _ in 0..<(2 * n * 64) {
            r2.doubleMod(modulus)
        }

        var scratch = [UInt64](repeating: 0, count: n + 2)

        func pad(_ limbs: [UInt64]) -> [UInt64] {
            if limbs.count == n { return limbs }
            var padded = [UInt64](repeating: 0, count: n)
            let count = min(limbs.count, n)
            for i in 0..<count { padded[i] = limbs[i] }
            return padded
        }

        func montMul(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
            for k in 0..<(n + 2) { scratch[k] = 0 }

            for i in 0..<n {
                let ai = a[i]
                var carry: UInt64 = 0
                for j in 0..<n {
                    let (hi, lo) = ai.multipliedFullWidth(by: b[j])
                    let (sum, c) = addWithCarry(scratch[j], lo, carry)
                    scratch[j] = sum
                    carry = hi &+ c
                }
                let (s1, o1) = scratch[n].addingReportingOverflow(carry)
                scratch[n] = s1
                scratch[n + 1] = o1 ? 1 : 0

                let u = scratch[0] &* m0inv
                let (hi0, lo0) = u.multipliedFullWidth(by: m[0])
                let (_, ov0) = scratch[0].addingReportingOverflow(lo0)
                carry = hi0 &+ (ov0 ? 1 : 0)

                for j in 1..<n {
                    let (hi, lo) = u.multipliedFullWidth(by: m[j])
                    let (sum, c) = addWithCarry(scratch[j], lo, carry)
                    scratch[j - 1] = sum
                    carry = hi &+ c
                }
                let (s2, o2) = scratch[n].addingReportingOverflow(carry)
                scratch[n - 1] = s2
                scratch[n] = scratch[n + 1] &+ (o2 ? 1 : 0)
                scratch[n + 1] = 0
            }

            var ge = scratch[n] != 0
            if !ge {
                ge = true
                for i in stride(from: n - 1, through: 0, by: -1) {
                    if scratch[i] != m[i] {
                        ge = scratch[i] > m[i]
                        break
                    }
                }
            }

            var out = [UInt64](repeating: 0, count: n)
            if ge {
                var borrow: UInt64 = 0
                for i in 0..<n {
                    let (d1, b1) = scratch[i].subtractingReportingOverflow(m[i])
                    let (d2, b2) = d1.subtractingReportingOverflow(borrow)
                    out[i] = d2
                    borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
                }
            } else {
                for i in 0..<n {
                    out[i] = scratch[i]
                }
            }
            return out
        }

        let one = pad([1])
        let r2Padded = pad(r2.limbs)
        var aBar = montMul(pad(base.limbs), r2Padded)
        var res = montMul(one, r2Padded)

        let bits = exponent.bitWidth
        for bitIdx in 0..<bits {
            if exponent.bit(at: bitIdx) {
                res = montMul(res, aBar)
            }
            if bitIdx + 1 < bits {
                aBar = montMul(aBar, aBar)
            }
        }

        let finalLimbs = montMul(res, one)
        for k in scratch.indices { scratch[k] = 0 }
        return BigUInt(limbs: finalLimbs)
    }
}

#if canImport(CBigIntMath)
/// Cross-Swift-version (6.2/6.3 & 6.4+) strict-memory-safety wrapper for `Array.withUnsafeBufferPointer`.
@unsafe
private func withBufferPointerCompat<T, R>(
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
private func withMutableBufferPointerCompat<T, R>(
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
