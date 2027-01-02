// MacPaintDecoderTests.swift
// ClassicMacFormatsTests
//
// Unit tests for Classic Macintosh MacPaint ('PNTG') PackBits RLE decoding,
// 512-byte header & 38 custom QuickDraw patterns, MacBinary unwrapping,
// heuristic sniffing, and pure-Swift PNG export round-trip.

import Foundation
import Testing
@testable import ClassicMacFormats
@testable import Utilities

@Suite("MacPaint ('PNTG') Decoder & Encoder Tests")
struct MacPaintDecoderTests {

    @Test("PackBits unpacks literal runs, repeat runs, and 0x80 no-op bytes per TN #171")
    func testPackBitsPrimitives() {
        // 0x02 = 3 literals [0xAA, 0xBB, 0xCC]
        // 0x80 = no-op (ignored)
        // 0xFC = repeat next byte (257 - 252 = 5) times -> 5 x 0xFF
        // 0x00 = 1 literal [0x42]
        let stream: [UInt8] = [0x02, 0xAA, 0xBB, 0xCC, 0x80, 0xFC, 0xFF, 0x00, 0x42]
        let res = MacPaintDecoder.unpackBits(stream, startOffset: 0, expectedBytes: 9)
        #expect(res.unpacked == [0xAA, 0xBB, 0xCC, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x42])
        #expect(res.bytesConsumed == stream.count)
    }

    @Test("Encodes and decodes 576x720 MacPaint document with 38 custom patterns and crisp PNG export")
    func testEncodeDecodeAndPNGRoundTrip() throws {
        var bitmap = [UInt8](repeating: 0, count: MacPaintDecoder.uncompressedBitmapLength)
        // Draw a black 1px border around the entire 576x720 canvas + diagonal stripe
        for x in 0..<MacPaintDecoder.imageWidth {
            bitmap[x >> 3] |= (0x80 >> (x & 7))
            bitmap[719 * 72 + (x >> 3)] |= (0x80 >> (x & 7))
        }
        for y in 0..<MacPaintDecoder.imageHeight {
            bitmap[y * 72] |= 0x80
            bitmap[y * 72 + 71] |= 0x01
            let dx = y % MacPaintDecoder.imageWidth
            bitmap[y * 72 + (dx >> 3)] |= (0x80 >> (dx & 7))
        }

        let patterns: [[UInt8]] = (0..<38).map { idx in
            [UInt8](repeating: UInt8((idx * 7) & 0xFF), count: 8)
        }
        let encoded = MacPaintDecoder.encode(bitmap: bitmap, patterns: patterns, version: 2)
        #expect(MacPaintDecoder.looksLikeMacPaint(encoded))

        let decoded = try #require(MacPaintDecoder.decode(encoded))
        #expect(decoded.width == 576)
        #expect(decoded.height == 720)
        #expect(decoded.version == 2)
        #expect(!decoded.hadMacBinaryHeader)
        #expect(decoded.hasCustomPatterns)
        #expect(decoded.patterns.count == 38)
        #expect(decoded.patterns[5] == [UInt8](repeating: 35, count: 8))
        #expect(decoded.decodedScanlines == 720)
        #expect(decoded.bitmap == bitmap)

        // Verify corner and interior pixels in RGBA8888 (top-left is black, (10, 10) is black on diagonal, (10, 20) is white)
        let topLeft = Array(decoded.rgba[0..<4])
        #expect(topLeft == [0x00, 0x00, 0x00, 0xFF])
        let whitePixelIdx = (20 * 576 + 10) * 4
        #expect(Array(decoded.rgba[whitePixelIdx..<(whitePixelIdx + 4)]) == [0xFF, 0xFF, 0xFF, 0xFF])
        let diagIdx = (10 * 576 + 10) * 4
        #expect(Array(decoded.rgba[diagIdx..<(diagIdx + 4)]) == [0x00, 0x00, 0x00, 0xFF])

        // Pure-Swift PNG export round-trips cleanly through MacPNGDecoder
        let png = try #require(decoded.toPNG())
        let roundTrip = try MacPNGDecoder.decode(png)
        #expect(roundTrip.width == 576)
        #expect(roundTrip.height == 720)
        #expect(Array(roundTrip.rgba[0..<4]) == [0x00, 0x00, 0x00, 0xFF])
        #expect(Array(roundTrip.rgba[whitePixelIdx..<(whitePixelIdx + 4)]) == [0xFF, 0xFF, 0xFF, 0xFF])
    }

    @Test("Automatically unwraps 128-byte MacBinary header tagged 'PNTG'")
    func testMacBinaryWrappedMacPaint() throws {
        var bitmap = [UInt8](repeating: 0x00, count: MacPaintDecoder.uncompressedBitmapLength)
        bitmap[0] = 0xF0 // first 4 pixels black
        let rawPNTG = MacPaintDecoder.encode(bitmap: bitmap)

        // Build minimal MacBinary III header with type 'PNTG' / creator 'MPNT'
        var mb = Data(count: 128)
        let name = Array("Sketch.pntg".utf8)
        mb[1] = UInt8(name.count)
        for (i, b) in name.enumerated() { mb[2 + i] = b }
        mb[65] = 0x50; mb[66] = 0x4E; mb[67] = 0x54; mb[68] = 0x47 // 'PNTG'
        mb[69] = 0x4D; mb[70] = 0x50; mb[71] = 0x4E; mb[72] = 0x54 // 'MPNT'
        let dataLen = UInt32(rawPNTG.count)
        mb[83] = UInt8((dataLen >> 24) & 0xFF)
        mb[84] = UInt8((dataLen >> 16) & 0xFF)
        mb[85] = UInt8((dataLen >> 8) & 0xFF)
        mb[86] = UInt8(dataLen & 0xFF)
        mb[102] = 0x6D; mb[103] = 0x42; mb[104] = 0x49; mb[105] = 0x4E // 'mBIN'
        mb.append(rawPNTG)
        // Pad to 128-byte block boundary as MacBinary does
        let rem = rawPNTG.count % 128
        if rem != 0 { mb.append(Data(count: 128 - rem)) }

        #expect(MacPaintDecoder.looksLikeMacPaint(mb))
        let decoded = try #require(MacPaintDecoder.decode(mb))
        #expect(decoded.hadMacBinaryHeader)
        #expect(decoded.bitmap[0] == 0xF0)
        #expect(decoded.decodedScanlines == 720)
    }

    @Test("Rejects non-MacPaint data cleanly and FileTypeDetector recognizes .pntg")
    func testRejectionAndFileTypeDetection() {
        #expect(!MacPaintDecoder.looksLikeMacPaint(Data()))
        #expect(!MacPaintDecoder.looksLikeMacPaint(Data("Hello, this is plain text!".utf8)))
        #expect(!MacPaintDecoder.looksLikeMacPaint(Data(repeating: 0xAA, count: 4096)))
        #expect(MacPaintDecoder.decode(Data([0x00, 0x01, 0x02])) == nil)

        let detected = FileTypeDetector.detect(data: Data(), filename: "ClassicArt.pntg")
        #expect(detected?.type == "PNTG")
        #expect(detected?.creator == "MPNT")
    }
}
