// Keccak.swift
// HybridCrypto
//
// SHA3-256 and SHAKE256 (FIPS 202), which X-Wing needs. swift-crypto offers SHA-3 on macOS only
// from version 26 on, and BoringSSL keeps its own copy internal.

#if !os(WASI)

import Foundation

/// The two functions of FIPS 202 that X-Wing uses. Both are the sponge KECCAK[512] (section 5.2)
/// with a rate of 136 bytes; they differ in the domain suffix and the output length.
enum Keccak {
    /// Rate of the sponge: 1600 - 2 * 256 bits (FIPS 202 sections 6.1 and 6.2).
    private static let rate = 136

    /// SHA3-256 (FIPS 202 section 6.1), message suffix `01`.
    static func sha3_256(_ message: Data) -> Data {
        sponge(message, suffix: 0x06, outputByteCount: 32)
    }

    /// SHAKE256 (FIPS 202 section 6.2), message suffix `1111`.
    static func shake256(_ message: Data, outputByteCount: Int) -> Data {
        sponge(message, suffix: 0x1F, outputByteCount: outputByteCount)
    }

    /// The sponge construction (FIPS 202 algorithm 8). `suffix` holds the domain bits followed by
    /// the first bit of the padding `pad10*1` (algorithm 9), least significant bit first
    /// (appendix B.2).
    private static func sponge(_ message: Data, suffix: UInt8, outputByteCount: Int) -> Data {
        var state = [UInt64](repeating: 0, count: 25)

        /// Exclusive-ors one byte into the state; lanes are little-endian (appendix B.1).
        func absorb(_ byte: UInt8, at offset: Int) {
            state[offset / 8] ^= UInt64(byte) << (8 * UInt64(offset % 8))
        }

        var offset = 0
        for byte in message {
            absorb(byte, at: offset)
            offset += 1
            if offset == rate {
                permute(&state)
                offset = 0
            }
        }
        absorb(suffix, at: offset)
        absorb(0x80, at: rate - 1)
        permute(&state)

        var output = Data(capacity: outputByteCount)
        offset = 0
        while output.count < outputByteCount {
            if offset == rate {
                permute(&state)
                offset = 0
            }
            output.append(UInt8(truncatingIfNeeded: state[offset / 8] >> (8 * UInt64(offset % 8))))
            offset += 1
        }
        return output
    }

    /// Rotation offsets of rho in the order in which pi visits the lanes (FIPS 202 section 3.2.2).
    private static let rotations: [UInt64] = [
        1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44,
    ]
    /// Lanes in the order in which pi moves them (section 3.2.3), starting from lane 1.
    private static let lanes = [
        10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1,
    ]
    /// Round constants of iota (section 3.2.5).
    private static let roundConstants: [UInt64] = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
        0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
        0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]

    private static func rotateLeft(_ value: UInt64, by count: UInt64) -> UInt64 {
        (value << count) | (value >> (64 - count))
    }

    /// KECCAK-f[1600] (FIPS 202 section 3.4): 24 rounds of theta, rho, pi, chi and iota.
    private static func permute(_ a: inout [UInt64]) {
        for constant in roundConstants {
            // theta (section 3.2.1)
            var parity = [UInt64](repeating: 0, count: 5)
            for x in 0..<5 {
                parity[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20]
            }
            for x in 0..<5 {
                let d = parity[(x + 4) % 5] ^ rotateLeft(parity[(x + 1) % 5], by: 1)
                for y in stride(from: 0, to: 25, by: 5) { a[x + y] ^= d }
            }
            // rho and pi in one pass along pi's single cycle of 24 lanes; lane 0 stays.
            var moved = a[1]
            for step in 0..<24 {
                let next = a[lanes[step]]
                a[lanes[step]] = rotateLeft(moved, by: rotations[step])
                moved = next
            }
            // chi (section 3.2.4)
            for y in stride(from: 0, to: 25, by: 5) {
                let row = Array(a[y..<(y + 5)])
                for x in 0..<5 {
                    a[y + x] = row[x] ^ (~row[(x + 1) % 5] & row[(x + 2) % 5])
                }
            }
            // iota (section 3.2.5)
            a[0] ^= constant
        }
    }
}

#endif
