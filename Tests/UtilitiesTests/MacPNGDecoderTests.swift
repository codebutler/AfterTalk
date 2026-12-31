// MacPNGDecoderTests.swift
// UtilitiesTests
//
// Unit tests for the bounded IDAT inflation in MacPNGDecoder.

import Foundation
import Testing
@testable import Utilities

@Suite struct MacPNGDecoderTests {

    /// Wraps a zlib stream in an 8-bit grayscale PNG. The decoder does not check chunk CRCs.
    private func grayscalePNG(width: Int, height: Int, interlaced: Bool, transparent: Data? = nil, zlib: [UInt8]) -> Data {
        var d = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        func chunk(_ type: String, _ body: Data) {
            d.appendUInt32BE(UInt32(body.count))
            d.append(Data(type.utf8))
            d.append(body)
            d.appendUInt32BE(0)
        }
        var header = Data()
        header.appendUInt32BE(UInt32(width))
        header.appendUInt32BE(UInt32(height))
        header.append(contentsOf: [8, 0, 0, 0, interlaced ? 1 : 0])
        chunk("IHDR", header)
        if let transparent { chunk("tRNS", transparent) }
        chunk("IDAT", Data(zlib))
        chunk("IEND", Data())
        return d
    }

    /// One non-final stored DEFLATE block (RFC 1951 section 3.2.4) after a zlib header.
    private func storedZlib(_ bytes: [UInt8]) -> [UInt8] {
        let n = UInt16(bytes.count)
        return [0x78, 0x01, 0x00, UInt8(n & 0xFF), UInt8(n >> 8), UInt8(~n & 0xFF), UInt8(~n >> 8)] + bytes
    }

    @Test("One gray value can be transparent")
    func transparentGray() throws {
        let png = grayscalePNG(width: 3, height: 1, interlaced: false, transparent: Data([0, 7]), zlib: storedZlib([0, 6, 7, 8]))
        let image = try MacPNGDecoder.decode(png)
        let opacity: [UInt8] = (0..<3).map { (pixel: Int) -> UInt8 in image.rgba[pixel * 4 + 3] }
        #expect(opacity == [255, 0, 255])
    }

    @Test func inflatingStopsOnceTheImageIsComplete() throws {
        // The 1x1 image needs two bytes. The block that follows has the reserved type 3, so decoding
        // only succeeds if inflation stops at the size that IHDR implies.
        let png = grayscalePNG(width: 1, height: 1, interlaced: false, zlib: storedZlib([0, 0x40]) + [0x07])
        let image = try MacPNGDecoder.decode(png)
        #expect(image.rgba == [0x40, 0x40, 0x40, 0xFF])
    }

    @Test func interlacedImageGetsAllSevenPasses() throws {
        // 8x8 Adam7: 2 + 2 + 3 + 6 + 10 + 20 + 36 = 79 filtered bytes.
        var filtered: [UInt8] = []
        for (w, h) in [(1, 1), (1, 1), (2, 1), (2, 2), (4, 2), (4, 4), (8, 4)] {
            for _ in 0..<h {
                filtered += [0] + [UInt8](repeating: 0x80, count: w)
            }
        }
        #expect(filtered.count == 79)
        let png = grayscalePNG(width: 8, height: 8, interlaced: true, zlib: storedZlib(filtered) + [0x07])
        let image = try MacPNGDecoder.decode(png)
        #expect(stride(from: 0, to: image.rgba.count, by: 4).allSatisfy { image.rgba[$0] == 0x80 })
    }
}
