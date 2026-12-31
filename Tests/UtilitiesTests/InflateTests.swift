// InflateTests.swift
// UtilitiesTests
//
// DEFLATE, CRC-32 and Adler-32 against streams made by zlib and published check values.

import Foundation
import Testing
import Utilities

@Suite("Inflate and checksums")
struct InflateTests {
    /// What ``squares`` decompresses to.
    private let text = Array((0..<40).map { "\($0 * $0) squared is \($0 * $0 * $0 * $0), " }.joined().utf8)

    /// `text` compressed by zlib 1.3 at level 9: one block with dynamic Huffman codes.
    private let squares = Self.bytes(
            "65523b52c5300cbc8a0f90427fcbc761060a4a78c3fd916c8a6c4817cd7ab51fd1787dfdbc7d7fbc8fcfd7a06b"
            + "f0fd9faf61f01fd758f7411682e33e112f8cf87d14e2d75040b1ac8219708951b1052c346a5c82a8f0e8ad4440"
            + "48f5d55450bf8535d68054686ab46e5c9f877781504d6bd3828e9cb6a7f28ac2bc7925312275295e154c926ccd"
            + "e85850b09236da1eeee2d83343f432eb062cd19fda6ec1050dce959d864f74a83c5b49a0455dc76320da3cb6ee"
            + "89dcae9571714f541255402b49d43d694aeb5ee832ff4a5c98c9929320d3bf08d35b0b1326ce9cbef60bc68258"
            + "357457ffe8939d8edbbe4b0c7e969a7ea1782d9cb30ee3dcd6e3b8d279ef70bc4551d69dd12f"
    )

    private static func bytes(_ hex: String) -> [UInt8] {
        let digits = Array(hex)
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! }
    }

    @Test("Dynamic Huffman codes, and where the stream ends")
    func dynamicBlock() throws {
        // A gzip reader needs the end to find the trailer (RFC 1952 §2.3.1).
        let result = try Inflate.raw([7, 7] + squares + [1, 2, 3], startOffset: 2, maxOutputBytes: 10_000)
        #expect(result.output == text)
        #expect(result.bytesConsumed == squares.count)
    }

    @Test("The limit is an error, or the place to stop when the caller asks for that")
    func limit() throws {
        #expect(try Inflate.raw(squares, maxOutputBytes: text.count).output == text)
        #expect(throws: Inflate.Failure.outputLimitExceeded) {
            try Inflate.raw(squares, maxOutputBytes: text.count - 1)
        }
        let start = try Inflate.raw(squares, maxOutputBytes: 100, stopsAtLimit: true).output
        #expect(start.count >= 100 && start.count < 100 + 258)
        #expect(start.prefix(100) == text.prefix(100))
    }

    @Test("A stored block stops exactly at the limit")
    func storedBlock() throws {
        let stored: [UInt8] = [0x01, 0x05, 0x00, 0xFA, 0xFF] + Array("Hello".utf8)
        #expect(try Inflate.raw(stored, maxOutputBytes: 5).output == Array("Hello".utf8))
        #expect(try Inflate.raw(stored, maxOutputBytes: 2, stopsAtLimit: true).output == Array("He".utf8))
        #expect(throws: Inflate.Failure.outputLimitExceeded) { try Inflate.raw(stored, maxOutputBytes: 4) }
    }

    @Test("Damaged streams are refused", arguments: [
        [0x07],                               // Block type 3.
        [0x01, 0x05, 0x00, 0x00, 0x00],       // Length and complement differ.
        [0xFD, 0x00, 0x00, 0x00],             // 288 literal codes; there are 286.
        [0x03],                               // Ends inside the end-of-block code.
        [],
    ] as [[UInt8]])
    func damaged(stream: [UInt8]) {
        #expect { try Inflate.raw(stream, maxOutputBytes: 100) } throws: { error in
            if case Inflate.Failure.corrupted = error { true } else { false }
        }
    }

    @Test("A cut stream is refused")
    func cut() {
        #expect(throws: Inflate.Failure.corrupted("unexpected end of data")) {
            try Inflate.raw(Array(squares.dropLast(4)), maxOutputBytes: 10_000)
        }
    }

    @Test("CRC-32 and Adler-32 give the known values")
    func checksums() {
        let digits = Array("123456789".utf8)
        #expect(CRC32.checksum(digits) == 0xCBF4_3926)
        #expect(CRC32.pngChunk(type: digits.prefix(4), data: digits.dropFirst(4)) == 0xCBF4_3926)
        // The empty IEND chunk that ends every PNG file.
        #expect(CRC32.pngChunk(type: Array("IEND".utf8), data: []) == 0xAE42_6082)
        #expect(adler32(Array("Wikipedia".utf8)) == 0x11E6_0398)
        // Longer than the 5552 bytes between two remainders, with the largest byte value.
        #expect(adler32([UInt8](repeating: 0xFF, count: 100_000)) == 345649196)
    }
}
