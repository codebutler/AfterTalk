// ResourceDecompressionMalformedTests.swift
// Tests
//
// Regression tests for malformed compressed resources (finding C03).
//
// A compressed resource arrives from a remote server, so every field in its
// header is attacker-controlled. Decompression must fail in a controlled way
// for any input: no trap, no unbounded allocation, no crash of the process
// that is merely browsing a volume.

import Foundation
import Testing

@testable import ClassicMacFormats

@Suite(.serialized) struct ResourceDecompressionMalformedTests {

    /// The fixture recorded in COMPLETION_PLAN.md for C03.
    ///
    /// Magic is valid, header type is 8, but the declared header length is
    /// 0xFFFF while the resource is only 12 bytes. Slicing the compressed data
    /// at that offset previously formed a reversed range and trapped.
    static let headerLengthBeyondBuffer = Data([
        0xA8, 0x9F, 0x65, 0x72, 0xFF, 0xFF, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00,
    ])

    @Test("Declared header length beyond the buffer fails without trapping")
    func headerLengthBeyondBufferIsRejected() {
        #expect(ResourceDecompression.decompress(Self.headerLengthBeyondBuffer) == nil)
    }

    @Test("Header length beyond the buffer is rejected at parse time")
    func headerLengthBeyondBufferFailsToParse() {
        #expect(ResourceDecompression.parseHeader(Self.headerLengthBeyondBuffer) == nil)
    }

    @Test("Header length shorter than the fixed header is rejected")
    func headerLengthShorterThanFixedHeaderIsRejected() {
        // Type 8 headers are 12 bytes; a declared length of 4 would place the
        // compressed data inside the header itself.
        var data = Data([0xA8, 0x9F, 0x65, 0x72, 0x00, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00])
        data.append(contentsOf: [UInt8](repeating: 0, count: 16))
        #expect(ResourceDecompression.parseHeader(data) == nil)
    }

    @Test("Type 9 header length beyond the buffer is rejected")
    func typeNineHeaderLengthBeyondBufferIsRejected() {
        var data = Data([0xA8, 0x9F, 0x65, 0x72, 0x7F, 0xFF, 0x09, 0x00])
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x10])  // decompressed size
        data.append(contentsOf: [0x00, 0x02])  // decompressor ID 2
        data.append(contentsOf: [UInt8](repeating: 0, count: 4))
        #expect(ResourceDecompression.parseHeader(data) == nil)
    }

    @Test("Declared decompressed size beyond the budget is rejected")
    func oversizedDecompressedSizeIsRejected() {
        // Type 9 header declaring a ~4 GB output. Honouring it would reserve
        // that much memory before reading a single compressed byte.
        var data = Data([0xA8, 0x9F, 0x65, 0x72, 0x00, 0x12, 0x09, 0x00])
        data.append(contentsOf: [0xFF, 0xFF, 0xFF, 0xFF])  // decompressed size
        data.append(contentsOf: [0x00, 0x03])  // decompressor ID 3
        data.append(contentsOf: [UInt8](repeating: 0, count: 4))
        data.append(contentsOf: [UInt8](repeating: 0, count: 32))
        #expect(ResourceDecompression.parseHeader(data) == nil)
    }

    @Test("A resource that is only a header decompresses to nothing or fails")
    func headerOnlyResourceTerminates() {
        // Declared length equals the buffer, so there are zero compressed
        // bytes. This must terminate rather than loop waiting for output.
        let data = Data([0xA8, 0x9F, 0x65, 0x72, 0x00, 0x0C, 0x08, 0x00, 0x00, 0x10, 0x00, 0x00])
        let result = ResourceDecompression.decompress(data)
        #expect(result == nil || result!.count <= 0x10)
    }

    @Test("Every truncation of a valid-looking header fails cleanly")
    func truncationsAtEveryLengthAreSafe() {
        let full = Data([
            0xA8, 0x9F, 0x65, 0x72, 0x00, 0x12, 0x09, 0x00,
            0x00, 0x00, 0x01, 0x00, 0x00, 0x03, 0x00, 0x00,
            0x00, 0x00,
        ]) + Data(repeating: 0xAB, count: 32)

        for length in 0...full.count {
            let truncated = full.prefix(length)
            // Any outcome is acceptable except trapping; reaching the next
            // iteration is the assertion.
            _ = ResourceDecompression.decompress(Data(truncated))
        }
    }

    @Test("Unknown decompressor IDs are rejected")
    func unknownDecompressorIsRejected() {
        let data = Data([0xA8, 0x9F, 0x65, 0x72, 0x00, 0x0C, 0x08, 0x00, 0x00, 0x10, 0x00, 0x7F])
            + Data(repeating: 0, count: 16)
        #expect(ResourceDecompression.decompress(data) == nil)
    }

    @Test("The decoding budget is a positive documented limit")
    func budgetIsDocumented() {
        #expect(ResourceDecompression.maxDecompressedSize > 0)
    }
}

@Suite(.serialized) struct ResourceDecompressionFuzzTests {

    /// Deterministic small PRNG so a failure is reproducible from the seed
    /// printed alongside it.
    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test("Randomly mutated compressed headers never trap")
    func randomlyMutatedHeadersAreSafe() {
        // Start from a well-formed-looking resource and corrupt it. Most of the
        // interesting inputs keep the magic intact, since that is what gets the
        // data past `isCompressed` and into the decompressors.
        var rng = SplitMix64(state: 0x5EED_1234_ABCD_0001)

        for _ in 0..<4000 {
            var bytes: [UInt8] = [0xA8, 0x9F, 0x65, 0x72]
            let tailLength = Int.random(in: 0...48, using: &rng)
            for _ in 0..<tailLength {
                bytes.append(UInt8.random(in: 0...255, using: &rng))
            }
            // Steer header type toward the two real values often enough to
            // exercise both parsers rather than bouncing off the type check.
            if bytes.count > 6, Bool.random(using: &rng) {
                bytes[6] = Bool.random(using: &rng) ? 8 : 9
            }

            let data = Data(bytes)
            // The assertion is survival: any nil or Data result is fine, a trap
            // or unbounded allocation is not.
            let result = ResourceDecompression.decompress(data)
            if let result {
                #expect(result.count <= ResourceDecompression.maxDecompressedSize)
            }
        }
    }
}
