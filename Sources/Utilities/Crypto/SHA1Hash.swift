// SHA1Hash.swift
// Utilities
//
// Pure-Swift SHA-1 (RFC 3174, FIPS PUB 180-4 §6.1).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// SHA-1, for the classic protocols that require it: Mac OS 9 `eppc://` and Apple Remote Desktop
/// 1.0 authentication. It is broken for signatures, so new code should not choose it.
public enum SHA1Hash {
    /// Compute the 20-byte SHA-1 digest of `data` (RFC 3174).
    public static func hash(_ data: Data) -> Data {
        var h0: UInt32 = 0x6745_2301
        var h1: UInt32 = 0xEFCD_AB89
        var h2: UInt32 = 0x98BA_DCFE
        var h3: UInt32 = 0x1032_5476
        var h4: UInt32 = 0xC3D2_E1F0

        // Pad with 0x80 and zeros to 56 mod 64 bytes, then the 64-bit bit count (RFC 3174 §4).
        var message = [UInt8](data)
        let bitLen = UInt64(message.count) &* 8
        message.append(0x80)
        while (message.count % 64) != 56 {
            message.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLen >> shift) & 0xFF))
        }

        var w = [UInt32](repeating: 0, count: 80)
        var chunkStart = 0
        while chunkStart < message.count {
            for i in 0..<16 {
                let b = chunkStart + i * 4
                w[i] = (UInt32(message[b]) << 24)
                    | (UInt32(message[b + 1]) << 16)
                    | (UInt32(message[b + 2]) << 8)
                    | UInt32(message[b + 3])
            }
            // Message schedule and 80 rounds (RFC 3174 §6.1).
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
            chunkStart += 64
        }

        var digest = Data(capacity: 20)
        for word in [h0, h1, h2, h3, h4] {
            digest.append(contentsOf: word.bigEndianBytes)
        }
        return digest
    }
}
