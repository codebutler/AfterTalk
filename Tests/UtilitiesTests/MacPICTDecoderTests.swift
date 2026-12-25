// MacPICTDecoderTests.swift
// UtilitiesTests
//
// Comprehensive unit tests for QuickDraw PICT v1 & v2 image decoding.

import Foundation
import Testing
@testable import Utilities

@Suite struct MacPICTDecoderTests {

    // MARK: - Helpers

    private func appendRect(_ d: inout Data, top: Int16, left: Int16, bottom: Int16, right: Int16) {
        d.appendUInt16BE(UInt16(bitPattern: top))
        d.appendUInt16BE(UInt16(bitPattern: left))
        d.appendUInt16BE(UInt16(bitPattern: bottom))
        d.appendUInt16BE(UInt16(bitPattern: right))
    }

    private func pixel(in img: DecodedPICT, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let i = (y * img.width + x) * 4
        return (img.rgba[i], img.rgba[i + 1], img.rgba[i + 2], img.rgba[i + 3])
    }

    // MARK: - Tests

    @Test func decodePICTV1BitsRect1Bit() {
        // 8x2 PICT v1 using opcode 0x90 (BitsRect) with 1-bit BitMap
        var d = Data()
        d.appendUInt16BE(0) // picSize (unused)
        appendRect(&d, top: 0, left: 0, bottom: 2, right: 8) // picFrame: 8x2
        d.append(0x11) // VersionOp
        d.append(0x01) // PICT v1

        // 0x90 BitsRect (1-bit BitMap: rowBytes high bit = 0)
        d.append(0x90)
        d.appendUInt16BE(1) // rowBytes = 1 byte per row
        appendRect(&d, top: 0, left: 0, bottom: 2, right: 8) // bounds
        appendRect(&d, top: 0, left: 0, bottom: 2, right: 8) // srcRect
        appendRect(&d, top: 0, left: 0, bottom: 2, right: 8) // dstRect
        d.appendUInt16BE(0) // srcCopy
        d.append(0xAA) // row 0: 10101010 (black, white, black, white, ...)
        d.append(0x55) // row 1: 01010101 (white, black, white, black, ...)

        d.append(0xFF) // OpEndPic

        let img = MacPICTDecoder.decode(d)
        #expect(img != nil)
        guard let img else { return }

        #expect(img.version == 1)
        #expect(!img.hadFileHeader)
        #expect(img.width == 8)
        #expect(img.height == 2)

        // Row 0: bit 7=1 (black), bit 6=0 (white)
        #expect(pixel(in: img, x: 0, y: 0) == (0, 0, 0, 255))
        #expect(pixel(in: img, x: 1, y: 0) == (255, 255, 255, 255))
        // Row 1: bit 7=0 (white), bit 6=1 (black)
        #expect(pixel(in: img, x: 0, y: 1) == (255, 255, 255, 255))
        #expect(pixel(in: img, x: 1, y: 1) == (0, 0, 0, 255))
    }

    @Test func decodePICTV2PackBitsRect8BitIndexedCLUT() {
        // 10x2 PICT v2 using PackBitsRect (0x0098) with 8-bit indexed PixMap + 3-color CLUT
        var d = Data()
        d.appendUInt16BE(0)
        appendRect(&d, top: 0, left: 0, bottom: 2, right: 10)
        d.appendUInt16BE(0x0011) // VersionOp
        d.appendUInt16BE(0x02FF) // PICT v2
        d.appendUInt16BE(0x0C00) // HeaderOp
        d.appendUInt16BE(0xFFFE) // Extended v2 marker
        d.append(Data(count: 22))

        // PackBitsRect (0x0098)
        d.appendUInt16BE(0x0098)
        d.appendUInt16BE(0x800A) // PixMap bit set + rowBytes = 10 (>= 8 -> PackBits)
        appendRect(&d, top: 0, left: 0, bottom: 2, right: 10) // bounds
        d.appendUInt16BE(0)          // pmVersion
        d.appendUInt16BE(0)          // packType
        d.appendUInt32BE(0)          // packSize
        d.appendUInt32BE(0x00480000) // hRes 72 dpi
        d.appendUInt32BE(0x00480000) // vRes 72 dpi
        d.appendUInt16BE(0)          // pixelType = chunky indexed
        d.appendUInt16BE(8)          // pixelSize = 8-bit
        d.appendUInt16BE(1)          // cmpCount
        d.appendUInt16BE(8)          // cmpSize
        d.appendUInt32BE(0)          // planeBytes
        d.appendUInt32BE(0)          // pmTable
        d.appendUInt32BE(0)          // pmReserved

        // ColorTable: 3 entries (0 = red, 1 = green, 2 = blue)
        d.appendUInt32BE(0) // ctSeed
        d.appendUInt16BE(0) // ctFlags
        d.appendUInt16BE(2) // ctSize = count - 1 (3 entries)
        // Entry 0: Red (0xFF00, 0, 0)
        d.appendUInt16BE(0); d.appendUInt16BE(0xFF00); d.appendUInt16BE(0x0000); d.appendUInt16BE(0x0000)
        // Entry 1: Green (0, 0xCC00, 0)
        d.appendUInt16BE(1); d.appendUInt16BE(0x0000); d.appendUInt16BE(0xCC00); d.appendUInt16BE(0x0000)
        // Entry 2: Blue (0, 0, 0x9900)
        d.appendUInt16BE(2); d.appendUInt16BE(0x0000); d.appendUInt16BE(0x0000); d.appendUInt16BE(0x9900)

        appendRect(&d, top: 0, left: 0, bottom: 2, right: 10) // srcRect
        appendRect(&d, top: 0, left: 0, bottom: 2, right: 10) // dstRect
        d.appendUInt16BE(0) // srcCopy

        // Row 0: PackBits RLE — 10 bytes of index 0 -> control byte -9 (0xF7), value 0x00 -> 2 bytes
        d.append(2)    // byteCount = 2
        d.append(0xF7) // repeat 1 - (-9) = 10 times
        d.append(0x00) // color index 0 (red)

        // Row 1: PackBits — 5 bytes of index 1 (0xFC, 0x01) + 5 bytes of index 2 (0xFC, 0x02) -> 4 bytes
        d.append(4)
        d.append(0xFC); d.append(0x01) // 5 x green
        d.append(0xFC); d.append(0x02) // 5 x blue

        // Pad if odd
        if d.count % 2 != 0 { d.append(0) }
        d.appendUInt16BE(0x00FF) // OpEndPic

        let img = MacPICTDecoder.decode(d)
        #expect(img != nil)
        guard let img else { return }

        #expect(img.version == 2)
        #expect(img.isExtendedV2)
        #expect(img.width == 10)
        #expect(img.height == 2)
        #expect(pixel(in: img, x: 0, y: 0) == (0xFF, 0, 0, 255))
        #expect(pixel(in: img, x: 9, y: 0) == (0xFF, 0, 0, 255))
        #expect(pixel(in: img, x: 4, y: 1) == (0, 0xCC, 0, 255))
        #expect(pixel(in: img, x: 5, y: 1) == (0, 0, 0x99, 255))
    }

    @Test func decodePICTV2DirectBitsRect16BitRGB555() {
        // 4x1 DirectBitsRect (0x009A), 16-bit RGB555, packType = 3 (16-bit word PackBits)
        var d = Data()
        d.appendUInt16BE(0)
        appendRect(&d, top: 0, left: 0, bottom: 1, right: 4)
        d.appendUInt16BE(0x0011)
        d.appendUInt16BE(0x02FF)

        d.appendUInt16BE(0x009A)     // DirectBitsRect
        d.appendUInt32BE(0x000000FF) // baseAddr sentinel
        d.appendUInt16BE(0x8008)     // PixMap + rowBytes = 8 (4 px * 2 bytes)
        appendRect(&d, top: 0, left: 0, bottom: 1, right: 4)
        d.appendUInt16BE(0)          // pmVersion
        d.appendUInt16BE(3)          // packType = 3 (16-bit word PackBits)
        d.appendUInt32BE(0)          // packSize
        d.appendUInt32BE(0x00480000) // hRes
        d.appendUInt32BE(0x00480000) // vRes
        d.appendUInt16BE(16)         // pixelType = RGBDirect
        d.appendUInt16BE(16)         // pixelSize = 16-bit
        d.appendUInt16BE(3)          // cmpCount
        d.appendUInt16BE(5)          // cmpSize
        d.appendUInt32BE(0)
        d.appendUInt32BE(0)
        d.appendUInt32BE(0)

        appendRect(&d, top: 0, left: 0, bottom: 1, right: 4)
        appendRect(&d, top: 0, left: 0, bottom: 1, right: 4)
        d.appendUInt16BE(0)

        // Packed row: 2x pure red (0x7C00) via RLE (0xFF, 0x7C, 0x00) + 2 literal pixels: pure green (0x03E0), pure blue (0x001F) -> (0x01, 0x03, 0xE0, 0x00, 0x1F)
        let rowBytesPacked: [UInt8] = [0xFF, 0x7C, 0x00, 0x01, 0x03, 0xE0, 0x00, 0x1F]
        d.append(UInt8(rowBytesPacked.count))
        d.append(contentsOf: rowBytesPacked)
        if d.count % 2 != 0 { d.append(0) }
        d.appendUInt16BE(0x00FF)

        let img = MacPICTDecoder.decode(d)
        #expect(img != nil)
        guard let img else { return }

        #expect(pixel(in: img, x: 0, y: 0) == (255, 0, 0, 255))
        #expect(pixel(in: img, x: 1, y: 0) == (255, 0, 0, 255))
        #expect(pixel(in: img, x: 2, y: 0) == (0, 255, 0, 255))
        #expect(pixel(in: img, x: 3, y: 0) == (0, 0, 255, 255))
    }

    @Test func decodePICTV2DirectBitsRect32BitPlanarPackType4And512ByteFileHeader() {
        // 4x1 DirectBitsRect (0x009A), 32-bit ARGB, packType = 4 (component-planar PackBits)
        // Wrapped in a 512-byte standalone PICT file header!
        var pict = Data()
        pict.appendUInt16BE(0)
        appendRect(&pict, top: 0, left: 0, bottom: 1, right: 4)
        pict.appendUInt16BE(0x0011)
        pict.appendUInt16BE(0x02FF)

        pict.appendUInt16BE(0x009A)
        pict.appendUInt32BE(0x000000FF)
        pict.appendUInt16BE(0x8010) // PixMap + rowBytes = 16 (4 px * 4 bytes)
        appendRect(&pict, top: 0, left: 0, bottom: 1, right: 4)
        pict.appendUInt16BE(0)
        pict.appendUInt16BE(4)      // packType = 4 (planar byte PackBits)
        pict.appendUInt32BE(0)
        pict.appendUInt32BE(0x00480000)
        pict.appendUInt32BE(0x00480000)
        pict.appendUInt16BE(16)
        pict.appendUInt16BE(32)
        pict.appendUInt16BE(3)      // 3 planes: R, G, B
        pict.appendUInt16BE(8)
        pict.appendUInt32BE(0)
        pict.appendUInt32BE(0)
        pict.appendUInt32BE(0)

        appendRect(&pict, top: 0, left: 0, bottom: 1, right: 4)
        appendRect(&pict, top: 0, left: 0, bottom: 1, right: 4)
        pict.appendUInt16BE(0)

        // Planar bytes for 4 pixels:
        // R plane: [10, 20, 30, 40]
        // G plane: [50, 60, 70, 80]
        // B plane: [90, 100, 110, 120]
        // Single literal PackBits chunk: control = 11 (12 bytes)
        let planar: [UInt8] = [11, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 110, 120]
        pict.append(UInt8(planar.count))
        pict.append(contentsOf: planar)
        if pict.count % 2 != 0 { pict.append(0) }
        pict.appendUInt16BE(0x00FF)

        // Prepend 512-byte zero file header
        var fileData = Data(count: 512)
        fileData.append(pict)

        #expect(MacPICTDecoder.looksLikePICT(fileData))
        let img = MacPICTDecoder.decode(fileData)
        #expect(img != nil)
        guard let img else { return }

        #expect(img.hadFileHeader)
        #expect(img.version == 2)
        #expect(pixel(in: img, x: 0, y: 0) == (10, 50, 90, 255))
        #expect(pixel(in: img, x: 1, y: 0) == (20, 60, 100, 255))
        #expect(pixel(in: img, x: 2, y: 0) == (30, 70, 110, 255))
        #expect(pixel(in: img, x: 3, y: 0) == (40, 80, 120, 255))
    }

    @Test func decodeVectorDrawingAndQuickTimeExtraction() {
        var d = Data()
        d.appendUInt16BE(0)
        appendRect(&d, top: 0, left: 0, bottom: 32, right: 64)
        d.appendUInt16BE(0x0011)
        d.appendUInt16BE(0x02FF)

        // RGBFgCol: blue (0, 0, 0xFF00)
        d.appendUInt16BE(0x001A)
        d.appendUInt16BE(0x0000); d.appendUInt16BE(0x0000); d.appendUInt16BE(0xFF00)

        // PaintRect (2, 2, 10, 10)
        d.appendUInt16BE(0x0031)
        appendRect(&d, top: 2, left: 2, bottom: 10, right: 10)

        // RGBFgCol: red (0xEE00, 0, 0) + PnSize (2, 2) + Line (0, 20) -> (20, 20)
        d.appendUInt16BE(0x001A)
        d.appendUInt16BE(0xEE00); d.appendUInt16BE(0x0000); d.appendUInt16BE(0x0000)
        d.appendUInt16BE(0x0007)
        d.appendUInt16BE(2); d.appendUInt16BE(2)
        d.appendUInt16BE(0x0020)
        d.appendUInt16BE(20); d.appendUInt16BE(0)   // (y0=20, x0=0)
        d.appendUInt16BE(20); d.appendUInt16BE(20)  // (y1=20, x1=20)

        // LongText at (x=14, y=14): "MAC"
        d.appendUInt16BE(0x0028)
        d.appendUInt16BE(14); d.appendUInt16BE(14)
        d.append(3)
        d.append(contentsOf: Array("MAC".utf8))
        if d.count % 2 != 0 { d.append(0) }

        // CompressedQuickTime (0x8200) containing fake JPEG bytes (FF D8 FF E0 ...)
        let fakeQT = Data([0x00, 0x00, 0x00, 0x10, 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        d.appendUInt16BE(0x8200)
        d.appendUInt32BE(UInt32(fakeQT.count))
        d.append(fakeQT)

        d.appendUInt16BE(0x00FF)

        let img = MacPICTDecoder.decode(d)
        #expect(img != nil)
        guard let img else { return }

        #expect(pixel(in: img, x: 5, y: 5) == (0, 0, 255, 255))
        #expect(pixel(in: img, x: 10, y: 20) == (0xEE, 0, 0, 255))
        #expect(img.extractedText == ["MAC"])
        #expect(img.embeddedImageFormat == "JPEG")
        #expect(img.embeddedImageData?.prefix(3) == Data([0xFF, 0xD8, 0xFF]))
    }

    @Test func invalidInputsReturnNil() {
        #expect(!MacPICTDecoder.looksLikePICT(Data()))
        #expect(MacPICTDecoder.decode(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) == nil)
    }
}
