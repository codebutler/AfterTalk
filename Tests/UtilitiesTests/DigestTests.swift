// DigestTests.swift
// UtilitiesTests
//
// MD5 and SHA-1 against their published vectors, and the constant-time comparison.

import Foundation
import Testing
import Utilities

@Suite("Digests")
struct DigestTests {
    @Test("MD5 gives the RFC 1321 appendix A.5 results")
    func md5Vectors() {
        let vectors: [(String, String)] = [
            ("", "d41d8cd98f00b204e9800998ecf8427e"),
            ("a", "0cc175b9c0f1b6a831c399e269772661"),
            ("abc", "900150983cd24fb0d6963f7d28e17f72"),
            ("message digest", "f96b697d7cb7938d525a2f31aaf161d0"),
            ("abcdefghijklmnopqrstuvwxyz", "c3fcd3d76192e4007dfb496cca67e13b"),
            ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789", "d174ab98d277d9f5a5611c2c9f419d9f"),
            ("12345678901234567890123456789012345678901234567890123456789012345678901234567890", "57edf4a22be3c955ac49da2e2107b67a"),
        ]
        for (input, expected) in vectors {
            #expect(MD5Hash.hash(Data(input.utf8)).hex(uppercase: false) == expected)
        }
    }

    @Test("SHA-1 gives the RFC 3174 and FIPS 180 results")
    func sha1Vectors() {
        let vectors: [(String, String)] = [
            ("", "da39a3ee5e6b4b0d3255bfef95601890afd80709"),
            ("abc", "a9993e364706816aba3e25717850c26c9cd0d89d"),
            ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", "84983e441c3bd26ebaae4aa1f95129e5e54670f1"),
            (String(repeating: "a", count: 1_000_000), "34aa973cd4c4daa4f61eeb2bdbad27316534016f"),
        ]
        for (input, expected) in vectors {
            #expect(SHA1Hash.hash(Data(input.utf8)).hex(uppercase: false) == expected)
        }
    }

    @Test("Comparison is by content, for arrays and for slices of data")
    func comparison() {
        #expect(constantTimeEqual([1, 2, 3], [1, 2, 3]))
        #expect(!constantTimeEqual([1, 2, 3], [1, 2, 4]))
        #expect(!constantTimeEqual([1, 2, 3], [1, 2]))
        #expect(constantTimeEqual([UInt8](), Data()))
        #expect(constantTimeEqual(Data([9, 1, 2]).dropFirst(), [1, 2]))
    }
}
