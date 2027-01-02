// ClassicPrintersTests.swift
// PAPProtocolTests
//
// Comprehensive unit tests and multi-printer in-process PAP loopback tests for:
// - ClassicPrinterType NBP mappings and CLI parsing
// - Pure-Swift PNG (ISO/IEC 15948) and multi-page PDF 1.4 (ISO 32000-1) encoders
// - Apple ImageWriter II (8-pin graphics, text pitches, 4-color CMYK ribbon, green-bar paper)
// - Apple ImageWriter LQ (24-pin 216 dpi graphics, 4-color ribbon)
// - HP DeskWriter PCL3 (compression modes 0/1/2/3, Delta Row offset>=31, CMY/KCMY/RGB planes)
// - Apple Color StyleWriter / GrayShare job classification and raw capture
// - VintagePrinterEncoder -> Decoder round-trip fidelity
// - Simultaneous multi-printer PAPMultiPrinterServer loopback (LaserWriter + ImageWriter II + LQ + DeskWriter + StyleWriter)

import Foundation
#if canImport(ImageIO) && canImport(CoreGraphics)
import ImageIO
import CoreGraphics
#endif
import Testing
import TestSupport
import Utilities
@testable import AppleTalkCore
@testable import PAPProtocol

// MARK: - Local In-Process Virtual Ethernet Hub

private final class MultiJobCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [PAPReceivedJob] = []

    func append(_ job: PAPReceivedJob) {
        lock.withLock { jobs.append(job) }
    }

    var all: [PAPReceivedJob] {
        lock.withLock { jobs }
    }
}

// MARK: - Classic AppleTalk Printers Test Suite

@Suite("Classic AppleTalk Printers (ImageWriter II/LQ, DeskWriter PCL3, StyleWriter, Multi-PAP)")
struct ClassicPrintersTests {

    // MARK: - 1. ClassicPrinterType & NBP Mappings

    @Test("ClassicPrinterType NBP types, binary/CR PAP status, CLI tokens, DSC/LQ query gating, and distinct sockets")
    func testClassicPrinterTypeMappings() {
        #expect(ClassicPrinterType.laserWriter.nbpType == "LaserWriter")
        #expect(ClassicPrinterType.imageWriterII.nbpType == "ImageWriter")
        #expect(ClassicPrinterType.imageWriterLQ.nbpType == "LQ")
        #expect(ClassicPrinterType.deskWriter.nbpType == "DeskWriter")
        // Authentic Classic Mac OS spaceless GrayShare NBP types (`STR -9001` / `PSEL -8192`)
        #expect(ClassicPrinterType.styleWriter.nbpType == "ColorStyleWriter2400")
        #expect(ClassicPrinterType.styleWriter.aliasNBPTypes == ["StyleWriter1200", "ColorStyleWriterPro"])
        #expect(ClassicPrinterType.styleWriter.allNBPTypes.last == "StyleWriterII")
        #expect(ClassicPrinterType.styleWriter.transport == .adspGrayShare)
        #expect(ClassicPrinterType.laserWriter.transport == .pap)

        // Authentic binary PAP status for ImageWriter II/LQ (`PDEF 5` `FUN_0000137a` `_BitTst`)
        #expect(ClassicPrinterType.imageWriterII.usesBinaryPAPStatus == true)
        #expect(ClassicPrinterType.imageWriterLQ.usesBinaryPAPStatus == true)
        #expect(ClassicPrinterType.imageWriterII.defaultIdleStatusBytes == Data([0x80, 0x00]))
        #expect(ClassicPrinterType.imageWriterII.defaultBusyStatusBytes == Data([0x80, 0x80]))
        #expect(ClassicPrinterType.imageWriterLQ.defaultIdleStatusBytes == Data([0x80, 0x00]))
        #expect(ClassicPrinterType.imageWriterLQ.defaultBusyStatusBytes == Data([0x80, 0x80]))
        #expect(ImageWriterStatusBitmask.idleMonochrome == Data([0x00, 0x00]))
        #expect(ImageWriterStatusBitmask.encode(colorRibbon: false, sheetFeeder: true, busy: true) == Data([0x40, 0x80]))

        // Authentic DeskWriter PAP status (`PDEF 100` `FUN_00000b3c`/`0d48`/`0dfc`): CR-terminated, no space after ':'
        #expect(ClassicPrinterType.deskWriter.defaultIdleStatus == "status:idle\r")
        #expect(ClassicPrinterType.deskWriter.defaultBusyStatus == "status:busy\r")
        #expect(ClassicPrinterType.deskWriter.defaultIdleStatusBytes == Data("status:idle\r".utf8))
        #expect(ClassicPrinterType.deskWriter.defaultBusyStatusBytes == Data("status:busy\r".utf8))

        // CLI tokens (including authentic spaceless names AND backwards-compatible aliases)
        #expect(ClassicPrinterType.from(cliToken: "laserwriter") == .laserWriter)
        #expect(ClassicPrinterType.from(cliToken: "imagewriter") == .imageWriterII)
        #expect(ClassicPrinterType.from(cliToken: "iw2") == .imageWriterII)
        #expect(ClassicPrinterType.from(cliToken: "lq") == .imageWriterLQ)
        #expect(ClassicPrinterType.from(cliToken: "deskwriter") == .deskWriter)
        #expect(ClassicPrinterType.from(cliToken: "pcl3") == .deskWriter)
        #expect(ClassicPrinterType.from(cliToken: "stylewriter") == .styleWriter)
        #expect(ClassicPrinterType.from(cliToken: "stylewriter1200") == .styleWriter)
        #expect(ClassicPrinterType.from(cliToken: "colorstylewriter2400") == .styleWriter)
        #expect(ClassicPrinterType.from(cliToken: "colorstylewriterpro") == .styleWriter)
        #expect(ClassicPrinterType.from(cliToken: "grayshare") == .styleWriter)
        #expect(ClassicPrinterType.from(cliToken: "unknown") == nil)

        // NBP discovery matching (authentic spaceless + legacy spaced)
        #expect(ClassicPrinterType.from(nbpType: "LaserWriter") == .laserWriter)
        #expect(ClassicPrinterType.from(nbpType: "imagewriter") == .imageWriterII)
        #expect(ClassicPrinterType.from(nbpType: "LQ") == .imageWriterLQ)
        #expect(ClassicPrinterType.from(nbpType: "DeskWriter") == .deskWriter)
        #expect(ClassicPrinterType.from(nbpType: "StyleWriter1200") == .styleWriter)
        #expect(ClassicPrinterType.from(nbpType: "ColorStyleWriter2400") == .styleWriter)
        #expect(ClassicPrinterType.from(nbpType: "ColorStyleWriterPro") == .styleWriter)
        #expect(ClassicPrinterType.from(nbpType: "StyleWriterII") == .styleWriter)
        #expect(ClassicPrinterType.from(nbpType: "Color StyleWriter") == .styleWriter)
        #expect(ClassicPrinterType.from(nbpType: "GrayShare") == .styleWriter)

        // Query gating: DSC only on LaserWriter; ESC ? device ID only on ImageWriter LQ
        #expect(ClassicPrinterType.laserWriter.supportsPostScriptDSCQueries == true)
        #expect(ClassicPrinterType.imageWriterII.supportsPostScriptDSCQueries == false)
        #expect(ClassicPrinterType.imageWriterLQ.supportsPostScriptDSCQueries == false)
        #expect(ClassicPrinterType.deskWriter.supportsPostScriptDSCQueries == false)
        #expect(ClassicPrinterType.styleWriter.supportsPostScriptDSCQueries == false)

        #expect(ClassicPrinterType.imageWriterLQ.supportsImageWriterLQDeviceQuery == true)
        #expect(ClassicPrinterType.imageWriterII.supportsImageWriterLQDeviceQuery == false)
        #expect(ClassicPrinterType.laserWriter.supportsImageWriterLQDeviceQuery == false)

        // Every printer type has a unique default listening socket
        let sockets = Set(ClassicPrinterType.allCases.map(\.defaultSLSSocket))
        #expect(sockets.count == ClassicPrinterType.allCases.count)

        // Derived names strip redundant family suffix
        #expect(ClassicPrinterType.imageWriterII.derivedPrinterName(fromBaseName: "AfterTalk LaserWriter") == "AfterTalk ImageWriter II")
        #expect(ClassicPrinterType.deskWriter.derivedPrinterName(fromBaseName: "Studio") == "Studio DeskWriter")
    }

    // MARK: - 2. Pure-Swift PNG & Multi-Page PDF Encoder

    @Test("Pure-Swift PNG encoder writes valid PNG signature, IHDR, pHYs, IDAT, CRC-32, and IEND")
    func testPureSwiftPNGEncoder() throws {
        var page = RasterPage(width: 32, height: 16, dpiX: 144, dpiY: 144)
        page.overprintDot(x: 4, y: 3, color: .black, dotWidth: 4, dotHeight: 4)
        page.overprintDot(x: 12, y: 6, color: .cyan, dotWidth: 6, dotHeight: 4)

        let png = RasterPageEncoder.encodePNG(page)
        #expect(png.starts(with: Data(RasterPageEncoder.pngSignature)))

        // Walk every PNG chunk and verify its CRC-32 matches ISO/IEC 15948 Annex D
        var offset = 8
        var chunkTypes: [String] = []
        var ihdrW: UInt32 = 0
        var ihdrH: UInt32 = 0
        while offset + 12 <= png.count {
            let len = (UInt32(png[offset]) << 24)
                | (UInt32(png[offset + 1]) << 16)
                | (UInt32(png[offset + 2]) << 8)
                | UInt32(png[offset + 3])
            let typeBytes = Array(png[(offset + 4)..<(offset + 8)])
            let typeStr = String(decoding: typeBytes, as: UTF8.self)
            chunkTypes.append(typeStr)
            let dataStart = offset + 8
            let dataEnd = dataStart + Int(len)
            #expect(dataEnd + 4 <= png.count)
            let chunkData = Data(png[dataStart..<dataEnd])
            let storedCRC = (UInt32(png[dataEnd]) << 24)
                | (UInt32(png[dataEnd + 1]) << 16)
                | (UInt32(png[dataEnd + 2]) << 8)
                | UInt32(png[dataEnd + 3])
            let expectedCRC = CRC32.pngChunk(type: typeBytes, data: chunkData)
            #expect(storedCRC == expectedCRC, "CRC mismatch in chunk \(typeStr)")

            if typeStr == "IHDR" {
                ihdrW = (UInt32(chunkData[0]) << 24) | (UInt32(chunkData[1]) << 16) | (UInt32(chunkData[2]) << 8) | UInt32(chunkData[3])
                ihdrH = (UInt32(chunkData[4]) << 24) | (UInt32(chunkData[5]) << 16) | (UInt32(chunkData[6]) << 8) | UInt32(chunkData[7])
                #expect(chunkData[8] == 8) // bit depth 8
                #expect(chunkData[9] == 6) // RGBA
            }
            if typeStr == "IDAT" {
                // RFC 1950 zlib header 0x78 0x01
                #expect(chunkData.count >= 6)
                #expect(chunkData[0] == 0x78)
                #expect(chunkData[1] == 0x01)
            }
            offset = dataEnd + 4
        }

        #expect(offset == png.count)
        #expect(chunkTypes == ["IHDR", "pHYs", "IDAT", "IEND"])
        #expect(ihdrW == 32)
        #expect(ihdrH == 16)

        // Verify macOS ImageIO / libpng decodes our pure-Swift RFC 1951 fixed-Huffman zlib IDAT losslessly!
        #if canImport(ImageIO) && canImport(CoreGraphics)
        let imgSrc = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let cgImg = try #require(CGImageSourceCreateImageAtIndex(imgSrc, 0, nil))
        #expect(cgImg.width == 32)
        #expect(cgImg.height == 16)
        #endif
    }

    @Test("Pure-Swift multi-page PDF 1.4 encoder produces valid catalog, page tree, xref, and FlateDecode images")
    func testPureSwiftMultiPagePDFEncoder() {
        var page1 = RasterPage(width: 144, height: 144, dpiX: 144, dpiY: 144)
        page1.overprintDot(x: 10, y: 10, color: .black, dotWidth: 8, dotHeight: 8)
        var page2 = RasterPage(width: 144, height: 144, dpiX: 144, dpiY: 144)
        page2.overprintDot(x: 50, y: 50, color: .magenta, dotWidth: 12, dotHeight: 12)

        let pdf = RasterPageEncoder.encodePDF([page1, page2], title: "Test (Multi) Page")
        let pdfString = String(decoding: pdf, as: UTF8.self)
        #expect(pdfString.hasPrefix("%PDF-1.4\n"))
        #expect(pdfString.contains("/Type /Catalog"))
        #expect(pdfString.contains("/Count 2"))
        #expect(pdfString.contains("/MediaBox [0 0 72 72]"))
        #expect(pdfString.contains("/Filter /FlateDecode"))
        #expect(pdfString.contains("/Title (Test \\(Multi\\) Page)"))
        #expect(pdfString.contains("xref\n0 10\n"))
        #expect(pdfString.contains("startxref\n"))
        #expect(pdfString.hasSuffix("%%EOF\n"))
    }

    // MARK: - 3. Apple ImageWriter II Decoder Tests

    @Test("ImageWriter II decodes text, ESC G 8-pin graphics (LSB=top), ESC K 4-color subtractive overprint, and green-bar paper")
    func testImageWriterIIDecoder() {
        // Construct a real ImageWriter II stream:
        // - ESC c (reset), ESC n (72 dpi), ESC T 16 (8-pin line feed)
        // - Text line "HELLO" + CR LF
        // - ESC K 1 (Yellow) + ESC G 0002 [0x01 (top pin), 0x80 (bottom pin)] + CR (bare CR, no LF!)
        // - ESC K 3 (Cyan)   + ESC G 0002 [0x01 (top pin), 0x00] + CR LF -> pixel at pin 0 overprints Yellow+Cyan = Green!
        // - ESC V 0004 0xFF (repeat full 8-pin bar 4 columns)
        // - FF (page break) + "PAGE 2"
        var stream = Data()
        stream.append(contentsOf: Array("\u{1B}c\u{1B}n\u{1B}T16".utf8))
        stream.append(contentsOf: Array("HELLO\r\n".utf8))
        // Yellow pass: pin 0 (0x01) at col 0, pin 7 (0x80) at col 1
        stream.append(contentsOf: Array("\u{1B}K1\u{1B}G0002".utf8))
        stream.append(contentsOf: [0x01, 0x80, 0x0D]) // bare CR!
        // Cyan pass over exact same band: pin 0 (0x01) at col 0 -> Green overprint!
        stream.append(contentsOf: Array("\u{1B}K3\u{1B}G0002".utf8))
        stream.append(contentsOf: [0x01, 0x00, 0x0D, 0x0A])
        // Repeat solid column via ESC V 0004 0xFF in Black
        stream.append(contentsOf: Array("\u{1B}K0\u{1B}V0004".utf8))
        stream.append(0xFF)
        // Form feed to Page 2
        stream.append(0x0C)
        stream.append(contentsOf: Array("PAGE 2".utf8))

        let opts = ImageWriterDecoderOptions(
            model: .imageWriterII,
            greenBarPaper: false,
            pageWidthInches: 2.0,
            pageHeightInches: 2.0,
            marginLeftInches: 0.0,
            marginTopInches: 0.0
        )
        let result = ImageWriterDecoder(options: opts).decode(stream)

        #expect(result.pages.count == 2)
        #expect(result.extractedText.contains("HELLO"))
        #expect(result.extractedText.contains("PAGE 2"))
        #expect(result.usedColorRibbon == true)
        #expect(result.graphicsColumnsDecoded == 8) // 2 + 2 + 4

        let page1 = result.pages[0]
        #expect(page1.dpiX == 144)
        #expect(page1.dpiY == 144)
        #expect(page1.hasInk == true)

        // Graphics band starts at y = 16 (after ESC T 16 = 16/144" LF)
        // Col 0, pin 0 (y = 16): Yellow (255,242,0) * Cyan (0,174,239) = Green (r=0, g>140, b=0)
        let overprintPx = page1.pixel(x: 0, y: 16)
        #expect(overprintPx.r == 0)
        #expect(overprintPx.g > 140)
        #expect(overprintPx.b == 0)

        // Col 1 (x = 2 at 72 dpi on 144 dpi canvas), pin 7 (MSB = bottom pin -> y = 16 + 7*2 = 30): Yellow only
        let bottomPinPx = page1.pixel(x: 2, y: 30)
        #expect(bottomPinPx.r > 240)
        #expect(bottomPinPx.g > 220)
        #expect(bottomPinPx.b == 0)
        // And col 1, pin 0 (y = 16) must remain white (verifying LSB=top, MSB=bottom!)
        #expect(page1.pixel(x: 2, y: 16) == .white)

        // Verify green-bar tractor-feed paper styling populates alternating green bands
        let greenBarOpts = ImageWriterDecoderOptions(
            model: .imageWriterII,
            greenBarPaper: true,
            pageWidthInches: 2.0,
            pageHeightInches: 2.0
        )
        let greenResult = ImageWriterDecoder(options: greenBarOpts).decode(Data("GREEN BAR TEST".utf8))
        #expect(greenResult.pages.count == 1)
        let gp = greenResult.pages[0]
        // Band 0 (y = 10, center x = 144) is cream-white; Band 1 (y = 100, center x = 144) is soft green
        let whiteBandPx = gp.pixel(x: gp.width / 2, y: 10)
        let greenBandPx = gp.pixel(x: gp.width / 2, y: 100)
        #expect(whiteBandPx.r >= 245 && whiteBandPx.g >= 245)
        #expect(greenBandPx.g > greenBandPx.r && greenBandPx.g > greenBandPx.b)
    }

    // MARK: - 4. Apple ImageWriter LQ 24-Pin 216 dpi Decoder Test

    @Test("ImageWriter LQ decodes 24-pin 216 dpi ESC C literal and ESC U repeated 3-byte columns (`PDEF 5` `FUN_00000416`)")
    func testImageWriterLQ24PinDecoder() {
        var stream = Data()
        // ESC c, ESC K 2 (Magenta), ESC C 0002 -> 2 literal columns * 3 bytes = 6 bytes
        // Col 0: top pin 0 (b0=0x01), middle pin 8 (b1=0x01), bottom pin 23 (b2=0x80)
        // Col 1: all zeros
        stream.append(contentsOf: Array("\u{1B}c\u{1B}K2\u{1B}C0002".utf8))
        stream.append(contentsOf: [0x01, 0x01, 0x80, 0x00, 0x00, 0x00])
        // ESC K 3 (Cyan), ESC U 0006 b0 b1 b2 -> repeat 24-pin column [0x02, 0x80, 0x01] 6 times (cols 2..7)
        stream.append(contentsOf: Array("\u{1B}K3\u{1B}U0006".utf8))
        stream.append(contentsOf: [0x02, 0x80, 0x01])
        // ESC U 0000 b0 b1 b2 must still consume its 3 pin bytes cleanly so following text isn't corrupted!
        stream.append(contentsOf: Array("\u{1B}U0000".utf8))
        stream.append(contentsOf: [0xFF, 0xFF, 0xFF])
        stream.append(contentsOf: Array("\r\nOK".utf8))

        let opts = ImageWriterDecoderOptions(
            model: .imageWriterLQ,
            greenBarPaper: false,
            pageWidthInches: 1.0,
            pageHeightInches: 1.0,
            marginLeftInches: 0.0,
            marginTopInches: 0.0
        )
        let result = ImageWriterDecoder(options: opts).decode(stream)
        #expect(result.pages.count == 1)
        #expect(result.usedColorRibbon == true)
        #expect(result.graphicsColumnsDecoded == 8) // 2 from ESC C + 6 from ESC U
        #expect(result.extractedText.contains("OK"))

        let page = result.pages[0]
        #expect(page.dpiX == 216)
        #expect(page.dpiY == 216)
        #expect(page.pixel(x: 0, y: 0) == .magenta)   // pin 0 (top of byte 0)
        #expect(page.pixel(x: 0, y: 1) == .white)     // pin 1 unset
        #expect(page.pixel(x: 0, y: 8) == .magenta)   // pin 8 (top of byte 1)
        #expect(page.pixel(x: 0, y: 23) == .magenta)  // pin 23 (bottom of byte 2)
        #expect(page.pixel(x: 1, y: 0) == .white)     // col 1 blank

        // Verify all 6 repeated columns from ESC U 0006 [0x02, 0x80, 0x01] at cols 2..7
        for col in 2...7 {
            #expect(page.pixel(x: col, y: 0) == .white)   // pin 0 unset
            #expect(page.pixel(x: col, y: 1) == .cyan)    // pin 1 (0x02)
            #expect(page.pixel(x: col, y: 15) == .cyan)   // pin 15 (0x80 in byte 1)
            #expect(page.pixel(x: col, y: 16) == .cyan)   // pin 16 (0x01 in byte 2)
        }
        #expect(page.pixel(x: 8, y: 1) == .white) // col 8 untouched by ESC U 0000
    }

    // MARK: - 5. HP DeskWriter PCL3 Decoder Tests

    @Test("PCL3 DeskWriter decodes Uncompressed, RLE, TIFF PackBits, and Delta Row (including offset >= 31)")
    func testPCL3AllCompressionModes() {
        // Test standalone compression primitives first
        let sampleRow: [UInt8] = [0xAA, 0xAA, 0xAA, 0x55, 0x01, 0x02, 0xFF, 0xFF, 0xFF, 0xFF]

        let rleEncoded = VintagePrinterEncoder.compressPCL3RLE(sampleRow)
        #expect(PCL3Decoder.decompressRLE(rleEncoded) == sampleRow)

        let tiffEncoded = VintagePrinterEncoder.compressPCL3TIFFPackBits(sampleRow)
        #expect(PCL3Decoder.decompressTIFFPackBits(tiffEncoded) == sampleRow)

        // Delta Row with > 31 byte unchanged prefix (tests offset == 31 continuation byte rule!)
        var seed = [UInt8](repeating: 0x00, count: 40)
        seed[2] = 0x80
        var target = seed
        target[36] = 0xF0
        target[37] = 0x0F
        let deltaEncoded = VintagePrinterEncoder.compressPCL3DeltaRow(target, seedRow: seed)
        let deltaDecoded = PCL3Decoder.decompressDeltaRow(deltaEncoded, seedRow: seed)
        #expect(deltaDecoded == target)

        // Full PCL3 stream using combined parameterized sequence `ESC * b 2 m <n> W` (TIFF PackBits)
        // followed by `ESC * b 3 M` (Delta Row)
        var pcl = Data()
        pcl.append(contentsOf: Array("\u{1B}E\u{1B}*t150R\u{1B}*r16S\u{1B}*r1U\u{1B}*r0A".utf8))
        // Row 0 via combined `ESC * b 2 m 2 W` with PackBits `[0xFF, 0xAA]` -> `[0xAA, 0xAA]`
        pcl.append(contentsOf: Array("\u{1B}*b2m2W".utf8))
        pcl.append(contentsOf: [0xFF, 0xAA])
        // Row 1 via Delta Row `ESC * b 3 M`, empty `0 W` repeats seed row `[0xAA, 0xAA]`
        pcl.append(contentsOf: Array("\u{1B}*b3M\u{1B}*b0W".utf8))
        // Row 2 via Delta Row: replace 1 byte at offset 1 with 0xFF -> `[0xAA, 0xFF]`
        // Command byte: count=1 -> (0<<5)=0x00, offset=1 -> 0x01
        pcl.append(contentsOf: Array("\u{1B}*b2W".utf8))
        pcl.append(contentsOf: [0x01, 0xFF])
        pcl.append(contentsOf: Array("\u{1B}*rC".utf8))

        let opts = PCL3DecoderOptions(defaultDPI: 150, pageWidthInches: 1.0, pageHeightInches: 1.0, marginLeftInches: 0.0, marginTopInches: 0.0)
        let res = PCL3Decoder(options: opts).decode(pcl)
        #expect(res.pages.count == 1)
        #expect(res.resolutionDPI == 150)
        #expect(res.rasterRowsDecoded == 3)
        let page = res.pages[0]
        // Row 0: 0xAA = 1010_1010 -> x=0 black, x=1 white, x=2 black
        #expect(page.pixel(x: 0, y: 0) == .black)
        #expect(page.pixel(x: 1, y: 0) == .white)
        #expect(page.pixel(x: 2, y: 0) == .black)
        // Row 1 (empty delta row repeated seed row): same as row 0
        #expect(page.pixel(x: 0, y: 1) == .black)
        #expect(page.pixel(x: 1, y: 1) == .white)
        // Row 2: byte 1 replaced with 0xFF -> x=8..15 all black
        #expect(page.pixel(x: 8, y: 2) == .black)
        #expect(page.pixel(x: 9, y: 2) == .black)
        #expect(page.pixel(x: 15, y: 2) == .black)
    }

    @Test("PCL3 DeskWriter decodes Simple Color CMY (-3 U), KCMY (-4 U black first), and Device RGB (3 U)")
    func testPCL3ColorModes() {
        let opts = PCL3DecoderOptions(defaultDPI: 100, pageWidthInches: 1.0, pageHeightInches: 1.0, marginLeftInches: 0.0, marginTopInches: 0.0)

        // 1. CMY (-3 U): Cyan (bit 7) + Yellow (bit 7) = Green at x=0; Magenta (bit 6) at x=1
        var cmy = Data()
        cmy.append(contentsOf: Array("\u{1B}E\u{1B}*t100R\u{1B}*r8S\u{1B}*r-3U\u{1B}*r0A\u{1B}*b0M".utf8))
        cmy.append(contentsOf: Array("\u{1B}*b1V".utf8)); cmy.append(0x80) // Cyan: x=0
        cmy.append(contentsOf: Array("\u{1B}*b1V".utf8)); cmy.append(0x40) // Magenta: x=1
        cmy.append(contentsOf: Array("\u{1B}*b1W".utf8)); cmy.append(0x80) // Yellow: x=0
        cmy.append(contentsOf: Array("\u{1B}*rC".utf8))

        let cmyRes = PCL3Decoder(options: opts).decode(cmy)
        #expect(cmyRes.colorMode == .cmy)
        let greenPx = cmyRes.pages[0].pixel(x: 0, y: 0)
        #expect(greenPx.r == 0 && greenPx.g > 140 && greenPx.b == 0)
        #expect(cmyRes.pages[0].pixel(x: 1, y: 0) == .magenta)

        // 2. KCMY (-4 U): Plane 0 = K, Plane 1 = C, Plane 2 = M, Plane 3 = Y
        var kcmy = Data()
        kcmy.append(contentsOf: Array("\u{1B}E\u{1B}*t100R\u{1B}*r8S\u{1B}*r-4U\u{1B}*r0A\u{1B}*b0M".utf8))
        kcmy.append(contentsOf: Array("\u{1B}*b1V".utf8)); kcmy.append(0x80) // K: x=0
        kcmy.append(contentsOf: Array("\u{1B}*b1V".utf8)); kcmy.append(0x40) // C: x=1
        kcmy.append(contentsOf: Array("\u{1B}*b1V".utf8)); kcmy.append(0x20) // M: x=2
        kcmy.append(contentsOf: Array("\u{1B}*b1W".utf8)); kcmy.append(0x10) // Y: x=3
        kcmy.append(contentsOf: Array("\u{1B}*rC".utf8))

        let kcmyRes = PCL3Decoder(options: opts).decode(kcmy)
        #expect(kcmyRes.colorMode == .kcmy)
        #expect(kcmyRes.pages[0].pixel(x: 0, y: 0) == .black)
        #expect(kcmyRes.pages[0].pixel(x: 1, y: 0) == .cyan)
        #expect(kcmyRes.pages[0].pixel(x: 2, y: 0) == .magenta)
        #expect(kcmyRes.pages[0].pixel(x: 3, y: 0) == .yellow)

        // 3. Device RGB (3 U): Plane 0 = R, Plane 1 = G, Plane 2 = B
        var rgb = Data()
        rgb.append(contentsOf: Array("\u{1B}E\u{1B}*t100R\u{1B}*r8S\u{1B}*r3U\u{1B}*r0A\u{1B}*b0M".utf8))
        rgb.append(contentsOf: Array("\u{1B}*b1V".utf8)); rgb.append(0x80) // R: x=0
        rgb.append(contentsOf: Array("\u{1B}*b1V".utf8)); rgb.append(0x40) // G: x=1
        rgb.append(contentsOf: Array("\u{1B}*b1W".utf8)); rgb.append(0x20) // B: x=2
        rgb.append(contentsOf: Array("\u{1B}*rC".utf8))

        let rgbRes = PCL3Decoder(options: opts).decode(rgb)
        #expect(rgbRes.colorMode == .rgb)
        #expect(rgbRes.pages[0].pixel(x: 0, y: 0) == RasterColor(r: 255, g: 0, b: 0))
        #expect(rgbRes.pages[0].pixel(x: 1, y: 0) == RasterColor(r: 0, g: 255, b: 0))
        #expect(rgbRes.pages[0].pixel(x: 2, y: 0) == RasterColor(r: 0, g: 0, b: 255))
    }

    @Test("PCL3 DeskWriter handles ESC * b <n> X and combined lowercase <n> x horizontal X-offset (`CODE 8170` `FUN_00000270`)")
    func testPCL3HorizontalRasterXOffset() {
        let opts = PCL3DecoderOptions(defaultDPI: 100, pageWidthInches: 1.0, pageHeightInches: 1.0, marginLeftInches: 0.0, marginTopInches: 0.0)

        var pcl = Data()
        pcl.append(contentsOf: Array("\u{1B}E\u{1B}*t100R\u{1B}*r1U\u{1B}*r0A".utf8))
        // Combined lowercase `*b` sequence exactly as emitted by `DW 3.1 (AppleTalk)` `CODE 8170` `FUN_00000270`:
        // - Row 0: compression 0, X-offset 16 dots, 1 byte [0x80] -> pixel at (16, 0)
        // - Row 1: X-offset reset to 0 dots (`0x`), 1 byte [0x80] -> pixel at (0, 1)
        pcl.append(contentsOf: Array("\u{1B}*b0m16x1w".utf8))
        pcl.append(0x80)
        pcl.append(contentsOf: Array("0x1W".utf8))
        pcl.append(0x80)
        // Standalone uppercase `ESC * b 24 X` -> Row 2 at x = 24
        pcl.append(contentsOf: Array("\u{1B}*b24X\u{1B}*b1W".utf8))
        pcl.append(0x80)
        // Relative `+4 X` -> Row 3 at x = 28
        pcl.append(contentsOf: Array("\u{1B}*b+4X\u{1B}*b1W".utf8))
        pcl.append(0x80)
        pcl.append(contentsOf: Array("\u{1B}*rB".utf8))

        let res = PCL3Decoder(options: opts).decode(pcl)
        #expect(res.pages.count == 1)
        #expect(res.rasterRowsDecoded == 4)
        let page = res.pages[0]

        // Row 0: indented to x = 16 (x = 0 must be white!)
        #expect(page.pixel(x: 0, y: 0) == .white)
        #expect(page.pixel(x: 16, y: 0) == .black)
        // Row 1: reset back to x = 0 via `0x`
        #expect(page.pixel(x: 0, y: 1) == .black)
        #expect(page.pixel(x: 16, y: 1) == .white)
        // Row 2: standalone `24X`
        #expect(page.pixel(x: 24, y: 2) == .black)
        #expect(page.pixel(x: 0, y: 2) == .white)
        // Row 3: relative `+4X` -> 28
        #expect(page.pixel(x: 28, y: 3) == .black)
    }

    // MARK: - 6. StyleWriter / GrayShare Decoder & 12-Opcode ADSP RPC Tests

    @Test("StyleWriterDecoder classifies QuickDraw strm spools, plain text, PCL3, and opaque binary spools")
    func testStyleWriterDecoder() {
        let decoder = StyleWriterDecoder()

        // Authentic GrayShare QuickDraw `strm 128` spool data fork
        var qdStream = Data([0x00, 0x01, 0x00, 0x00])
        qdStream.append(contentsOf: Array("Indx".utf8))
        qdStream.append(contentsOf: [0x00, 0x00, 0x00, 0x10])
        qdStream.append(contentsOf: Array("Stte".utf8))
        qdStream.append(contentsOf: Array("BitM".utf8))
        qdStream.append(contentsOf: Array("Text".utf8))
        let qdRes = decoder.decode(qdStream)
        #expect(qdRes.detectedFormat == .quickDrawStream)
        #expect(qdRes.pages.isEmpty)
        #expect(qdRes.summary.contains("Indx"))
        #expect(qdRes.summary.contains("Stte"))
        #expect(qdRes.summary.contains("BitM"))
        #expect(qdRes.summary.contains("Text"))

        // Plain text
        let textRes = decoder.decode(Data("Hello from Color StyleWriter 2400!".utf8))
        #expect(textRes.detectedFormat == .plainText)
        #expect(textRes.pages.count == 1)
        #expect(textRes.pages[0].hasInk == true)

        // Embedded PCL3 (e.g. Color StyleWriter Pro)
        let pclStream = VintagePrinterEncoder.encodeTextForDeskWriter("StyleWriter Pro PCL3")
        let pclRes = decoder.decode(pclStream)
        #expect(pclRes.detectedFormat == .pcl3Raster)
        #expect(pclRes.pages.count == 1)

        // Opaque proprietary binary stream without strm 128 tags
        let binarySpool = Data([0x00, 0x11, 0x02, 0xFF, 0x0C, 0x00, 0xFE, 0xED, 0x00, 0x01, 0x02, 0x03])
        let rawRes = decoder.decode(binarySpool)
        #expect(rawRes.detectedFormat == .proprietarySpool)
        #expect(rawRes.pages.isEmpty)
        #expect(rawRes.summary.contains("00 11 02 FF"))
    }

    @Test("GraySharePasswordCipher & GrayShareSessionHandler implement all 12 ADSP RPC opcodes (`0x00..0x17`)")
    func testGrayShareAll12OpcodesAndCipher() throws {
        // 1. Verify authentic Lehmer LCG XOR password cipher (`modulus = 0x7607`, `multiplier = 0x00AB`)
        let seed: UInt32 = 0x1234_5678
        let plain = encodePascalStr32("secretPW")
        let scrambled = GraySharePasswordCipher.transform(plain, seed: seed)
        #expect(scrambled != plain)
        #expect(GraySharePasswordCipher.transform(scrambled, seed: seed) == plain)

        // 2. Drive all 12 RPC opcodes deterministically through GrayShareSessionHandler
        let driverRes = GrayShareSpoolResource(type: "PREC", id: 128, data: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        let config = GrayShareServerConfiguration(
            printerName: "Lab StyleWriter",
            password: "secretPW",
            capabilities: [0x0000_0001: 0x0000_00FF],
            statusWord: 0x0000_0000,
            driverResources: [driverRes],
            installedFonts: ["chicago": 0, "geneva": 3]
        )
        var handler = GrayShareSessionHandler(
            configuration: config,
            sourceAddress: AppleTalkAddress(network: 100, node: 42, socket: 150),
            initialJobToken: 0xABCD_0001
        )

        func sendRPC(_ opcode: GrayShareOpcode, txID: UInt32, payload: Data) throws -> (GrayShareReplyHeader, Data, GrayShareSessionHandler.DispatchResult) {
            var req = GrayShareRequestHeader(opcode: opcode, txID: txID, payloadLength: UInt32(payload.count)).encode()
            req.append(payload)
            let rawRes = handler.handleMessage(req)
            let res = try #require(rawRes)
            let hdr = try #require(GrayShareReplyHeader.decode(res.replyFrame))
            let body = Data(res.replyFrame.dropFirst(GrayShareConstants.replyHeaderSize))
            return (hdr, body, res)
        }

        // Opcode 0x00 -> 0x01: Open / Hello
        let (openHdr, openBody, _) = try sendRPC(.openRequest, txID: 1, payload: Data())
        #expect(openHdr.opcode == GrayShareOpcode.openReply.rawValue)
        #expect(openHdr.txID == 1)
        #expect(openHdr.errorCode == 0)
        #expect(openBody.count == 8)
        #expect(openBody[0] == 0x01 && openBody[1] == 0x00) // version 0x0100
        let token = (UInt32(openBody[2]) << 24) | (UInt32(openBody[3]) << 16) | (UInt32(openBody[4]) << 8) | UInt32(openBody[5])
        #expect(token == 0xABCD_0001)
        #expect(openBody[6] == 1) // passwordRequired == 1

        // Unauthenticated query must fail with 0x0702
        var capPayload = Data()
        capPayload.append(contentsOf: [0xAB, 0xCD, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01])
        let (unauthHdr, _, _) = try sendRPC(.queryCapabilityRequest, txID: 2, payload: capPayload)
        #expect(unauthHdr.errorCode == GrayShareErrorCode.badPassword)

        // Opcode 0x04 -> 0x05: Authenticate (wrong password -> 0x0702, then right password -> 0)
        func authPayload(user: String, pass: String) -> Data {
            var p = Data([0xAB, 0xCD, 0x00, 0x01])
            p.append(encodePascalStr32(user))
            p.append(GraySharePasswordCipher.transform(encodePascalStr32(pass), seed: token))
            return p
        }
        let (badAuthHdr, _, _) = try sendRPC(.authenticateRequest, txID: 3, payload: authPayload(user: "Alice", pass: "wrong"))
        #expect(badAuthHdr.opcode == GrayShareOpcode.authenticateReply.rawValue)
        #expect(badAuthHdr.errorCode == GrayShareErrorCode.badPassword)

        let (okAuthHdr, _, _) = try sendRPC(.authenticateRequest, txID: 4, payload: authPayload(user: "Alice", pass: "SECRETPW"))
        #expect(okAuthHdr.errorCode == 0)

        // Opcode 0x06 -> 0x07: Query Capability
        let (capHdr, capBody, _) = try sendRPC(.queryCapabilityRequest, txID: 5, payload: capPayload)
        #expect(capHdr.opcode == GrayShareOpcode.queryCapabilityReply.rawValue)
        #expect(capHdr.errorCode == 0)
        #expect(capBody == Data([0x00, 0x00, 0x00, 0xFF]))

        // Opcode 0x08 -> 0x09: Query Installed Fonts
        // Entry 0: smRoman (0x0000), "Geneva" (installed ID 3) -> (0x0003, 0x0000)
        // Entry 1: smRoman (0x0000), "Helvetica" (missing font, installed script) -> (0xFFFF, 0x0000)
        // Entry 2: smJapanese (0x0001), "Osaka" (missing script) -> (0xFFFF, 0xFFF9)
        var fontPayload = Data([0xAB, 0xCD, 0x00, 0x01, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00])
        // Entry 0: script=0x0000, len=6, "Geneva" (+ 1 pad byte for even alignment -> 10B)
        fontPayload.append(contentsOf: [0x00, 0x00, 6])
        fontPayload.append(contentsOf: Array("Geneva".utf8))
        fontPayload.append(0x00)
        // Entry 1: script=0x0000, len=9, "Helvetica" (12B)
        fontPayload.append(contentsOf: [0x00, 0x00, 9])
        fontPayload.append(contentsOf: Array("Helvetica".utf8))
        // Entry 2: script=0x0001 (uninstalled), len=5, "Osaka" (8B)
        fontPayload.append(contentsOf: [0x00, 0x01, 5])
        fontPayload.append(contentsOf: Array("Osaka".utf8))
        let (fontHdr, fontBody, _) = try sendRPC(.queryFontsRequest, txID: 6, payload: fontPayload)
        #expect(fontHdr.opcode == GrayShareOpcode.queryFontsReply.rawValue)
        #expect(fontHdr.errorCode == 0)
        #expect(fontBody == Data([0x00, 0x03, 0x00, 0x00, 0xFF, 0xFF, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xF9]))

        // Opcode 0x0A -> 0x0B: Begin / Create Spool Job (`FUN_00001398 @ 0x14b6`)
        let (stHdr, stBody, _) = try sendRPC(.createSpoolFileRequest, txID: 7, payload: Data([0xAB, 0xCD, 0x00, 0x01]))
        #expect(stHdr.opcode == GrayShareOpcode.createSpoolFileReply.rawValue)
        #expect(stHdr.errorCode == 0)
        #expect(stBody == Data([0xAB, 0x4D, 0x00, 0x01]))

        // Opcode 0x10 -> 0x11: Get Driver Resource (hit + miss -192)
        var getResPayload = Data([0xAB, 0xCD, 0x00, 0x01])
        getResPayload.append(contentsOf: Array("PREC".utf8))
        getResPayload.append(contentsOf: [0x00, 0x80]) // ID 128
        let (resHitHdr, resHitBody, _) = try sendRPC(.getDriverResourceRequest, txID: 8, payload: getResPayload)
        #expect(resHitHdr.opcode == GrayShareOpcode.getDriverResourceReply.rawValue)
        #expect(resHitHdr.errorCode == 0)
        #expect(resHitBody == Data([0x00, 0x00, 0x00, 0x04, 0xDE, 0xAD, 0xBE, 0xEF]))

        var missResPayload = Data([0xAB, 0xCD, 0x00, 0x01])
        missResPayload.append(contentsOf: Array("PREC".utf8))
        missResPayload.append(contentsOf: [0x00, 0x81]) // ID 129
        let (resMissHdr, _, _) = try sendRPC(.getDriverResourceRequest, txID: 9, payload: missResPayload)
        #expect(resMissHdr.errorCode == GrayShareErrorCode.resourceNotFound)

        // Opcode 0x12 -> 0x13: Count Resource
        var cntPayload = Data([0xAB, 0xCD, 0x00, 0x01])
        cntPayload.append(contentsOf: Array("PREC".utf8))
        let (cntHdr, cntBody, _) = try sendRPC(.countResourceRequest, txID: 10, payload: cntPayload)
        #expect(cntHdr.opcode == GrayShareOpcode.countResourceReply.rawValue)
        #expect(cntBody == Data([0x00, 0x00, 0x00, 0x01]))

        // Opcode 0x14 -> 0x15: Send Named Resource / Profile (two chunked handles)
        var namedPayload = Data([0xAB, 0xCD, 0x00, 0x01, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x02])
        namedPayload.append(contentsOf: [0xAA, 0xBB, 0xCC, 0x11, 0x22])
        let (namedHdr, _, _) = try sendRPC(.sendNamedResourceRequest, txID: 11, payload: namedPayload)
        #expect(namedHdr.opcode == GrayShareOpcode.sendNamedResourceReply.rawValue)
        #expect(namedHdr.errorCode == 0)

        // Opcode 0x0E -> 0x0F: Write Spool Data Fork (two chunks with 10B sub-header)
        let chunk1 = Data("Indx\u{00}\u{00}\u{00}\u{04}Stte".utf8)
        let chunk2 = Data("BitM\u{00}\u{01}\u{02}\u{03}Text".utf8)
        for (idx, chunk) in [chunk1, chunk2].enumerated() {
            var df = Data([0xAB, 0xCD, 0x00, 0x01, 0x00, 0x00])
            let len = UInt32(chunk.count)
            df.append(contentsOf: [UInt8(len >> 24), UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
            df.append(chunk)
            let (dfHdr, _, _) = try sendRPC(.writeForkRequest, txID: UInt32(12 + idx), payload: df)
            #expect(dfHdr.opcode == GrayShareOpcode.writeForkReply.rawValue)
            #expect(dfHdr.errorCode == 0)
        }

        // Opcode 0x16 -> 0x17: Add Spool Resource to resource fork
        var addRes = Data([0xAB, 0xCD, 0x00, 0x01])
        addRes.append(contentsOf: Array("PREC".utf8))
        addRes.append(contentsOf: [0x00, 0x00, 0x00, 0x01]) // id=0, useIDFlag=1
        addRes.append(contentsOf: [0x00, 0x00, 0x00, 0x04, 0xCA, 0xFE, 0xBA, 0xBE])
        let (addHdr, _, _) = try sendRPC(.addSpoolResourceRequest, txID: 14, payload: addRes)
        #expect(addHdr.opcode == GrayShareOpcode.addSpoolResourceReply.rawValue)
        #expect(addHdr.errorCode == 0)

        // Opcode 0x0C -> 0x0D: Commit Job (`cancelFlag == 0`, dirty pad byte `+5 = 0x98` ignored!)
        // Verified in Mac OS 8.1 `Printer Share` `CODE 12` `FUN_00001508 @ 0x160e` (`tst.b 4(a0)`).
        let (commitHdr, _, commitRes) = try sendRPC(.commitJobRequest, txID: 15, payload: Data([0xAB, 0xCD, 0x00, 0x01, 0x00, 0x98]))
        #expect(commitHdr.opcode == GrayShareOpcode.commitJobReply.rawValue)
        #expect(commitHdr.errorCode == 0)
        let job = try #require(commitRes.committedJob)
        #expect(job.username == "Alice")
        #expect(job.dataFork == chunk1 + chunk2)
        #expect(job.resources.count == 1)
        #expect(job.resources[0].type == "PREC")
        #expect(job.resources[0].data == Data([0xCA, 0xFE, 0xBA, 0xBE]))
        #expect(job.namedResources.count == 1)
        #expect(job.namedResources[0].primaryData == Data([0xAA, 0xBB, 0xCC]))
        #expect(job.namedResources[0].secondaryData == Data([0x11, 0x22]))

        // Verify Classic Mac OS 8.1 `Color SW 2500` driver defaults & binary-verified quirks:
        // 1. Default capabilities advertise Color QuickDraw (`'qd  ' = 0x0230`), `'qdrw' = 0x000F`, `'sysv' = 0x0810`
        let caps = GrayShareServerConfiguration.defaultCapabilities
        #expect(caps[0x7164_2020] == 0x0230) // 'qd  '
        #expect(caps[0x7164_7277] == 0x000F) // 'qdrw'
        #expect(caps[0x7379_7376] == 0x0810) // 'sysv'
        // 2. Default driver resources include `'vers' 1/2` and 54-byte `'ENGC' 1`
        let resKeys = Set(GrayShareServerConfiguration.defaultDriverResources.map { "\($0.type)#\($0.id)" })
        #expect(resKeys.contains("vers#1"))
        #expect(resKeys.contains("vers#2"))
        let engc = try #require(GrayShareServerConfiguration.defaultDriverResources.first(where: { $0.type == "ENGC" && $0.id == 1 }))
        #expect(engc.data.count == 54)
        // 3. GetStatus (`0x0A`) returns 4-byte non-zero spool token accepted by CommitJob (`0x0C`) with cancelFlag = 1
        let (st2Hdr, st2Body, _) = try sendRPC(.createSpoolFileRequest, txID: 19, payload: Data([0xAB, 0xCD, 0x00, 0x01]))
        #expect(st2Hdr.opcode == GrayShareOpcode.createSpoolFileReply.rawValue)
        #expect(st2Body.count == 4)
        #expect(st2Body != Data([0x00, 0x00, 0x00, 0x00]))
        var cancelPayload = st2Body
        cancelPayload.append(contentsOf: [0x01, 0x00]) // cancelFlag = 1 at +4
        let (cancelHdr, _, cancelRes) = try sendRPC(.commitJobRequest, txID: 20, payload: cancelPayload)
        #expect(cancelHdr.opcode == GrayShareOpcode.commitJobReply.rawValue)
        #expect(cancelHdr.errorCode == 0)
        #expect(cancelRes.committedJob == nil)

        // Opcode 0x00 -> 0x01 then 0x02 -> 0x03: Open new session & Close
        let (_, open2Body, _) = try sendRPC(.openRequest, txID: 16, payload: Data())
        let token2Bytes = Data(open2Body[2..<6])
        let (closeHdr, _, closeRes) = try sendRPC(.closeRequest, txID: 17, payload: token2Bytes)
        #expect(closeHdr.opcode == GrayShareOpcode.closeReply.rawValue)
        #expect(closeHdr.errorCode == 0)
        #expect(closeRes.shouldClose == true)
    }

    @Test("A new job has nothing of one that was never finished")
    func unfinishedStyleWriterJob() throws {
        var session = GrayShareSessionHandler(
            configuration: GrayShareServerConfiguration(printerName: "StyleWriter"),
            sourceAddress: AppleTalkAddress(network: 1, node: 2, socket: 3)
        )
        func send(_ opcode: GrayShareOpcode, _ payload: Data) throws -> (Data, GrayShareSpoolJob?) {
            let frame = GrayShareRequestHeader(opcode: opcode, txID: 1, payloadLength: UInt32(payload.count)).encode() + payload
            let reply = session.handleMessage(frame)
            let result = try #require(reply)
            #expect(try #require(GrayShareReplyHeader.decode(result.replyFrame)).errorCode == 0)
            return (Data(result.replyFrame.dropFirst(GrayShareConstants.replyHeaderSize)), result.committedJob)
        }
        func write(_ token: Data, fork: UInt8, _ text: String) throws {
            _ = try send(.writeForkRequest, token + [fork, 0, 0, 0, 0, UInt8(text.utf8.count)] + Data(text.utf8))
        }
        let token = Data(try send(.openRequest, Data()).0[2..<6])
        let first = try send(.createSpoolFileRequest, token).0
        try write(first, fork: 0, "old")
        try write(first, fork: 1, "old fork")
        let second = try send(.createSpoolFileRequest, token).0
        try write(second, fork: 0, "new")
        let job = try #require(try send(.commitJobRequest, second + [0, 0]).1)
        #expect(job.dataFork == Data("new".utf8) && job.resourceFork.isEmpty)
    }

    // MARK: - 7. VintagePrinterEncoder -> Decoder Round-Trip Tests

    @Test("Encoder -> Decoder round-trip fidelity for ImageWriter II, ImageWriter LQ, and DeskWriter PCL3")
    func testEncoderDecoderRoundTrips() {
        // Build a 16x24 test bitmap with distinct monochrome & color blocks
        var src = RasterPage(width: 16, height: 24, dpiX: 72, dpiY: 72)
        // Top-left (0..3, 0..3): Black
        src.overprintDot(x: 0, y: 0, color: .pureBlack, dotWidth: 4, dotHeight: 4)
        // Top-right (8..11, 0..3): Cyan
        src.overprintDot(x: 8, y: 0, color: .cyan, dotWidth: 4, dotHeight: 4)
        // Bottom-left (0..3, 18..21): Magenta
        src.overprintDot(x: 0, y: 18, color: .magenta, dotWidth: 4, dotHeight: 4)

        // 1. ImageWriter II 4-color round-trip (72 dpi -> decoded onto 144 dpi canvas at 2x)
        let iw2Bytes = VintagePrinterEncoder.encodeImageForImageWriterII(src, colorMode: true, pitch: .extended72)
        let iw2Opts = ImageWriterDecoderOptions(model: .imageWriterII, pageWidthInches: 1.0, pageHeightInches: 1.0, marginLeftInches: 0.0, marginTopInches: 0.0)
        let iw2Decoded = ImageWriterDecoder(options: iw2Opts).decode(iw2Bytes)
        #expect(iw2Decoded.pages.count == 1)
        #expect(iw2Decoded.usedColorRibbon == true)
        let iw2Page = iw2Decoded.pages[0]
        #expect(iw2Page.pixel(x: 0, y: 0).r < 40) // Black
        #expect(iw2Page.pixel(x: 16, y: 0).b > 180 && iw2Page.pixel(x: 16, y: 0).r < 30) // Cyan at x=8*2=16
        #expect(iw2Page.pixel(x: 0, y: 36).r > 180 && iw2Page.pixel(x: 0, y: 36).g < 30) // Magenta at y=18*2=36

        // 2. ImageWriter LQ 24-pin 216 dpi round-trip
        let lqBytes = VintagePrinterEncoder.encodeImageForImageWriterLQ(src, colorMode: true)
        let lqOpts = ImageWriterDecoderOptions(model: .imageWriterLQ, pageWidthInches: 1.0, pageHeightInches: 1.0, marginLeftInches: 0.0, marginTopInches: 0.0)
        let lqDecoded = ImageWriterDecoder(options: lqOpts).decode(lqBytes)
        #expect(lqDecoded.pages.count == 1)
        let lqPage = lqDecoded.pages[0]
        #expect(lqPage.pixel(x: 0, y: 0).r < 40) // Black at (0,0)
        #expect(lqPage.pixel(x: 8, y: 0).b > 180 && lqPage.pixel(x: 8, y: 0).r < 30) // Cyan at (8,0)
        #expect(lqPage.pixel(x: 0, y: 18).r > 180 && lqPage.pixel(x: 0, y: 18).g < 30) // Magenta at (0,18)

        // 3. HP DeskWriter PCL3 round-trip across ALL 4 compression modes in CMY color
        let pclOpts = PCL3DecoderOptions(defaultDPI: 150, pageWidthInches: 1.0, pageHeightInches: 1.0, marginLeftInches: 0.0, marginTopInches: 0.0)
        for comp in PCL3CompressionMode.allCases {
            let pclBytes = VintagePrinterEncoder.encodeImageForDeskWriter(src, colorMode: .cmy, compression: comp, dpi: 150)
            let pclDecoded = PCL3Decoder(options: pclOpts).decode(pclBytes)
            #expect(pclDecoded.pages.count == 1, "Expected 1 page for compression mode \(comp)")
            #expect(pclDecoded.rasterRowsDecoded == 24)
            let p = pclDecoded.pages[0]
            #expect(p.pixel(x: 0, y: 0).r < 40 && p.pixel(x: 0, y: 0).g < 40 && p.pixel(x: 0, y: 0).b < 40)
            #expect(p.pixel(x: 8, y: 0).b > 180 && p.pixel(x: 8, y: 0).r < 30)
            #expect(p.pixel(x: 0, y: 18).r > 180 && p.pixel(x: 0, y: 18).g < 30)
            #expect(p.pixel(x: 15, y: 23) == .white)
        }
    }

    // MARK: - 8. PrintOutputBackend File Output Tests

    #if !os(WASI)
    @Test("PrintOutputBackend renders ImageWriter II/LQ, DeskWriter PCL3, and StyleWriter jobs to PDF, PNG, and Raw")
    func testPrintOutputBackendClassicPrinters() async throws {
        try await onOwnThreads {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("aftertalk-classic-printers-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let srcAddr = AppleTalkAddress(network: 65280, node: 42, socket: 128)

            // 1. ImageWriter II -> PDF (with green-bar paper)
            let iwJob = PAPReceivedJob(
                data: VintagePrinterEncoder.encodeTextForImageWriterII("AfterTalk ImageWriter II Test"),
                metadata: PostScriptMetadata(title: "IW2 Report"),
                sourceAddress: srcAddr,
                printerType: .imageWriterII,
                printerName: "AfterTalk ImageWriter II"
            )
            let iwPDF = try PrintOutputBackend.process(
                job: iwJob,
                mode: .savePDF(directory: tempDir),
                options: PrintProcessingOptions(greenBarPaper: true)
            )
            #expect(iwPDF.format == "PDF")
            let iwPDFBytes = try Data(contentsOf: try #require(iwPDF.outputURL))
            #expect(iwPDFBytes.starts(with: Data("%PDF-1.4".utf8)))

            // 2. DeskWriter PCL3 -> PNG
            var smallImg = RasterPage(width: 16, height: 16, dpiX: 150, dpiY: 150)
            smallImg.overprintDot(x: 2, y: 2, color: .cyan, dotWidth: 8, dotHeight: 8)
            let dwJob = PAPReceivedJob(
                data: VintagePrinterEncoder.encodeImageForDeskWriter(smallImg, colorMode: .cmy, compression: .deltaRow, dpi: 150),
                metadata: PostScriptMetadata(title: "DW Graphic"),
                sourceAddress: srcAddr,
                printerType: .deskWriter,
                printerName: "AfterTalk DeskWriter"
            )
            let dwPNG = try PrintOutputBackend.process(job: dwJob, mode: .savePNG(directory: tempDir))
            #expect(dwPNG.format == "PNG")
            let dwPNGBytes = try Data(contentsOf: try #require(dwPNG.outputURL))
            #expect(dwPNGBytes.starts(with: Data(RasterPageEncoder.pngSignature)))

            // 3. Opaque StyleWriter GrayShare spool -> preserved losslessly as .swraw
            let rawSpool = Data([0x00, 0x11, 0x02, 0xFF, 0xAA, 0xBB, 0xCC, 0xDD])
            let swJob = PAPReceivedJob(
                data: rawSpool,
                metadata: PostScriptMetadata(title: "StyleWriter Spool"),
                sourceAddress: srcAddr,
                printerType: .styleWriter,
                printerName: "AfterTalk StyleWriter"
            )
            let swRaw = try PrintOutputBackend.process(job: swJob, mode: .savePDF(directory: tempDir))
            #expect(swRaw.format == "Raw")
            let swURL = try #require(swRaw.outputURL)
            #expect(swURL.pathExtension == "swraw")
            #expect(try Data(contentsOf: swURL) == rawSpool)
        }
    }
    #endif

    // MARK: - 9. Simultaneous Multi-Printer PAPMultiPrinterServer Loopback Test

    @Test("PAPMultiPrinterServer hosts LaserWriter + ImageWriter II + LQ + DeskWriter + StyleWriter simultaneously")
    func testSimultaneousMultiPrinterPAPServer() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }

        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x01, 0x00, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x01, 0x00, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }

        let fastTiming = PAPTiming(
            // The limits are long, because a busy Mac runner can stand still for 45 s.
            openConnRetryInterval: .seconds(2),
            printerBusyRetryInterval: .milliseconds(100),
            arbitrationDuration: .milliseconds(30),
            sendDataRetryInterval: .milliseconds(200),
            tickleInterval: .seconds(10),
            connectionTimeout: .seconds(120),
            statusTimeout: .seconds(60),
            statusRetryInterval: .milliseconds(250),
            closeTimeout: .milliseconds(200)
        )

        let configs: [PAPServerConfiguration] = ClassicPrinterType.hostable.map { pType in
            PAPServerConfiguration(
                printerName: pType.derivedPrinterName(fromBaseName: "Lab"),
                printerType: pType,
                timing: fastTiming
            )
        }

        let collector = MultiJobCollector()
        let multiServer = PAPMultiPrinterServer(
            source: serverNode,
            configurations: configs,
            onJobReceived: { job in
                collector.append(job)
            }
        )

        let boundPrinters = try await multiServer.start()
        #expect(boundPrinters.count == ClassicPrinterType.hostable.count)
        // All 5 virtual printers must have distinct ATP/PAP SLS sockets
        let distinctSockets = Set(boundPrinters.map(\.address.socket))
        #expect(distinctSockets.count == ClassicPrinterType.hostable.count)

        let client = PAPClient(node: clientNode, timing: fastTiming)

        // Verify authentic protocol behavior for EVERY classic printer family:
        // - LaserWriter: ASCII `"status: idle"` + PostScript print job over PAP
        // - ImageWriter II: 2-byte binary bitmask `[0x80, 0x00]` + IW2 job over PAP
        // - ImageWriter LQ: 2-byte binary bitmask `[0x80, 0x00]` + interactive `ESC ?` -> `"LQC\r"` handshake + LQ job over PAP
        // - DeskWriter: CR-terminated `"status:idle\r"` (no space) + PCL3 job over PAP
        // - Color StyleWriter: authentic ADSP GrayShare 12-opcode RPC streaming QuickDraw `strm` spool!
        for bound in boundPrinters {
            switch bound.printerType {
            case .laserWriter:
                let status = try await client.getStatus(at: bound.address)
                #expect(status == "status: idle")
                let payload = Data("%!PS-Adobe-2.0\n%%Title: (LW Job)\nshowpage\n%%EOF\n".utf8)
                try await client.sendJob(payload, to: bound.address)

            case .imageWriterII:
                let rawStatus = try await client.getRawStatus(at: bound.address)
                #expect(rawStatus == ImageWriterStatusBitmask.idleColor) // [0x80, 0x00], never ASCII 's' (0x73)!
                let payload = VintagePrinterEncoder.encodeTextForImageWriterII("Hello IW2")
                try await client.sendJob(payload, to: bound.address)

            case .imageWriterLQ:
                let rawStatus = try await client.getRawStatus(at: bound.address)
                #expect(rawStatus == ImageWriterStatusBitmask.idleColor)
                // Simulate authentic `LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` flow:
                // open -> `ESC ?` (`eof: false`) -> read `"LQC\r"` -> send print data (`eof: false`)
                // -> end-of-job `ESC ?` (`eof: false`) -> read `"LQC\r"` -> PAPClose (no PAP EOF!).
                _ = try await client.openConnection(to: bound.address)
                try await client.write(Data([0x1B, 0x3F]), eof: false)
                let startID = try await client.read()
                #expect(String(decoding: startID.data, as: UTF8.self) == "LQC\r")
                try await client.write(VintagePrinterEncoder.encodeTextForImageWriterLQ("Hello LQ"), eof: false)
                try await client.write(Data([0x1B, 0x3F]), eof: false)
                let endID = try await client.read()
                #expect(String(decoding: endID.data, as: UTF8.self) == "LQC\r")
                await client.close()

                // Also verify standalone `PAPClient.sendQuery(ESC ?)` on `.imageWriterLQ` returns `"LQC\r"`
                let idReply = try await client.sendQuery(Data([0x1B, 0x3F]), to: bound.address)
                #expect(String(decoding: idReply, as: UTF8.self) == "LQC\r")

            case .deskWriter:
                let status = try await client.getStatus(at: bound.address)
                #expect(status == "status:idle\r")
                let payload = VintagePrinterEncoder.encodeTextForDeskWriter("Hello DeskWriter")
                try await client.sendJob(payload, to: bound.address)

            case .styleWriter:
                // Authentic GrayShare ADSP 12-opcode RPC over ADSPConnection!
                let gsClient = try await GrayShareClient.connect(to: bound.address, using: clientNode)
                let openReply = try await gsClient.open()
                #expect(openReply.version == GrayShareConstants.protocolVersion)
                #expect(openReply.passwordRequired == false)
                // Opcode 0x0A (`FUN_00001398 @ 0x14b6`) allocates & returns a non-zero 4-byte spoolJobToken
                let spoolToken = try await gsClient.createSpoolFile(jobToken: openReply.jobToken)
                #expect(spoolToken != 0)

                var qdSpool = Data([0x00, 0x01, 0x00, 0x00])
                qdSpool.append(contentsOf: Array("Indx".utf8))
                qdSpool.append(contentsOf: Array("Stte".utf8))
                qdSpool.append(contentsOf: Array("Text".utf8))
                qdSpool.append(contentsOf: Array("Hello GrayShare ADSP".utf8))

                try await gsClient.writeFork(.data, spoolToken: spoolToken, data: qdSpool)
                try await gsClient.addSpoolResource(
                    jobToken: spoolToken,
                    type: "PREC",
                    id: 0,
                    data: Data([0x00, 0x01, 0x02, 0x03])
                )
                try await gsClient.commitJob(jobToken: spoolToken, cancel: false)
                await gsClient.close()

            case .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .colorStyleWriter6500, .laserWriter300:
                Issue.record("AfterTalk can't pretend to be one")
            }
        }

        // Wait briefly for asynchronous job delivery callbacks
        let deadline = ContinuousClock.now + .seconds(5)
        while collector.all.count < ClassicPrinterType.hostable.count && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }

        let received = collector.all
        #expect(received.count == ClassicPrinterType.hostable.count)
        let receivedTypes = Set(received.map(\.printerType))
        #expect(receivedTypes == Set(ClassicPrinterType.hostable))

        // Verify ImageWriter II & LQ jobs decode cleanly without PostScript DSC interference
        let iwJob = try #require(received.first(where: { $0.printerType == .imageWriterII }))
        let iwDecoded = ImageWriterDecoder(options: .init(model: .imageWriterII)).decode(iwJob.data)
        #expect(iwDecoded.extractedText.contains("Hello IW2"))

        let lqJob = try #require(received.first(where: { $0.printerType == .imageWriterLQ }))
        let lqDecoded = ImageWriterDecoder(options: .init(model: .imageWriterLQ)).decode(lqJob.data)
        #expect(lqDecoded.extractedText.contains("Hello LQ"))

        // Verify DeskWriter PCL3 job decodes cleanly
        let dwJob = try #require(received.first(where: { $0.printerType == .deskWriter }))
        let dwDecoded = PCL3Decoder().decode(dwJob.data)
        #expect(dwDecoded.extractedText.contains("Hello DeskWriter"))

        // Verify StyleWriter ADSP GrayShare QuickDraw `strm` spool is classified cleanly
        let swJob = try #require(received.first(where: { $0.printerType == .styleWriter }))
        let swDecoded = StyleWriterDecoder().decode(swJob.data)
        #expect(swDecoded.detectedFormat == .quickDrawStream)
        #expect(swDecoded.summary.contains("Indx"))

        await multiServer.stop()
    }

    @Test("GrayShareServer refuses connections beyond maxSessions until a session ends", .timeLimit(.minutes(5)))
    func grayShareSessionLimit() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }
        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x02, 0x00, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x02, 0x00, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }
        let server = GrayShareServer(
            node: serverNode,
            configuration: GrayShareServerConfiguration(printerName: "StyleWriter", maxSessions: 1)
        )
        let address = try await server.start()

        let first = try await GrayShareClient.connect(to: address, using: clientNode)
        let token = try await first.open().jobToken
        await #expect(throws: (any Error).self) {
            let second = try await GrayShareClient.connect(to: address, using: clientNode)
            _ = try await second.open()
        }
        // The refusal does not disturb the open session, and its end frees the place.
        #expect(try await first.createSpoolFile(jobToken: token) != 0)
        try await first.closeSession(jobToken: token)
        await first.close()
        var isAccepted = false
        while !isAccepted {
            let next = try? await GrayShareClient.connect(to: address, using: clientNode)
            isAccepted = (try? await next?.open()) != nil
            await next?.close()
        }
        await server.stop()
    }

    @Test("PAPMultiPrinterServer shared-IO standalone mode answers NBP for all printers and demultiplexes jobs by SLS socket")
    func testMultiPrinterSharedIOStandaloneMode() async throws {
        // Paired in-memory AppleTalkDatagramIO simulating a standalone EtherTalk/LToUDP link
        // (supports multiple sequential PAPClient connections without cancelling a shared AsyncStream).
        final class LoopbackDatagramIO: AppleTalkDatagramIO, @unchecked Sendable {
            private let lock = NSLock()
            private var queue: [AppleTalkDatagram] = []
            private var closed = false
            private var localNet: UInt16 = 0
            private var localNode: UInt8 = 0
            weak var peer: LoopbackDatagramIO?

            func open(interface: String, promiscuous: Bool) async throws {}
            func close() async {
                lock.withLock { closed = true }
            }
            func setLocalAddress(network: UInt16, node: UInt8) async throws {
                lock.withLock { localNet = network; localNode = node }
            }

            func deliver(_ dgram: AppleTalkDatagram) {
                lock.withLock { queue.append(dgram) }
            }

            func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
                let (sNet, sNode) = lock.withLock { (localNet, localNode) }
                let dgram = AppleTalkDatagram(
                    sourceNet: sNet,
                    sourceNode: sNode,
                    sourceSocket: sourceSocket,
                    destinationNet: destination.network,
                    destinationNode: destination.node,
                    destinationSocket: destination.socket,
                    protocolType: protocolType,
                    payload: payload
                )
                peer?.deliver(dgram)
            }

            func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
                for p in payloads {
                    try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: p)
                }
            }

            func readDDP() async throws -> AppleTalkDatagram? {
                while !Task.isCancelled {
                    let result: (dgram: AppleTalkDatagram?, isClosed: Bool) = lock.withLock {
                        if !queue.isEmpty {
                            return (queue.removeFirst(), false)
                        }
                        return (nil, closed)
                    }
                    if let dgram = result.dgram {
                        return dgram
                    }
                    if result.isClosed {
                        throw AppleTalkIOError.deviceClosed
                    }
                    try await Task.sleep(for: .milliseconds(2))
                }
                throw CancellationError()
            }
        }

        let serverIO = LoopbackDatagramIO()
        let clientIO = LoopbackDatagramIO()
        serverIO.peer = clientIO
        clientIO.peer = serverIO

        let serverAddr = AppleTalkAddress(network: 100, node: 50, socket: 0)
        let clientAddr = AppleTalkAddress(network: 100, node: 51, socket: 0x22)
        try await clientIO.setLocalAddress(network: clientAddr.network, node: clientAddr.node)

        let fastTiming = PAPTiming(
            // The limits are long, because a busy Mac runner can stand still for 45 s.
            openConnRetryInterval: .seconds(2),
            printerBusyRetryInterval: .milliseconds(80),
            arbitrationDuration: .milliseconds(25),
            sendDataRetryInterval: .milliseconds(150),
            tickleInterval: .seconds(10),
            connectionTimeout: .seconds(120),
            statusTimeout: .seconds(60),
            statusRetryInterval: .milliseconds(200),
            closeTimeout: .milliseconds(150)
        )

        let configs = [
            PAPServerConfiguration(printerName: "Shared LW", printerType: .laserWriter, timing: fastTiming),
            PAPServerConfiguration(printerName: "Shared IW2", printerType: .imageWriterII, timing: fastTiming),
            PAPServerConfiguration(printerName: "Shared DW", printerType: .deskWriter, timing: fastTiming),
        ]

        let collector = MultiJobCollector()
        let server = PAPMultiPrinterServer(
            io: serverIO,
            interface: "loopback0",
            localAddress: serverAddr,
            ownsIO: false,
            configurations: configs,
            onJobReceived: { job in collector.append(job) }
        )

        let bound = try await server.start()
        #expect(bound.count == 3)

        // Verify NBP wildcard lookup finds all 3 virtual printers in one reply on distinct SLS sockets
        let lkup = NBPBuilder.lookupPacket(
            object: "=",
            type: "=",
            zone: "*",
            id: 7,
            address: clientAddr
        )
        try await clientIO.sendDDP(
            destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
            sourceSocket: clientAddr.socket,
            protocolType: DDPConstants.protocolNBP,
            payload: lkup
        )
        let replyDgram = try await clientIO.readDDP()
        let parsedTuples = try #require(replyDgram.flatMap { NBPParser.parseLookupReply($0.payload) })
        let discoveredTypes = Set(parsedTuples.map(\.type))
        #expect(discoveredTypes == Set(["LaserWriter", "ImageWriter", "DeskWriter"]))

        // Send a job to the ImageWriter II and DeskWriter over the shared IO multiplexer
        let client = PAPClient(io: clientIO, localSocket: clientAddr.socket, timing: fastTiming)
        let iwBound = try #require(bound.first(where: { $0.printerType == .imageWriterII }))
        let dwBound = try #require(bound.first(where: { $0.printerType == .deskWriter }))

        try await client.sendJob(VintagePrinterEncoder.encodeTextForImageWriterII("Shared IW2"), to: iwBound.address)
        try await client.sendJob(VintagePrinterEncoder.encodeTextForDeskWriter("Shared DW"), to: dwBound.address)

        let deadline = ContinuousClock.now + .seconds(5)
        while collector.all.count < 2 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(Set(collector.all.map(\.printerType)) == Set([.imageWriterII, .deskWriter]))

        await server.stop()
        await serverIO.close()
        await clientIO.close()
    }

    @Test("ImageWriter LQ ESC h nnnn, ESC e, ESC @ n, ESC o escapes do not leak digits")
    func imageWriterLQEscapesDoNotLeakDigits() {
        var stream = Data()
        // ESC h 0008 (set left margin) + ESC e + ESC @ 0 + ESC o + "Hi\r\n"
        stream.append(contentsOf: [0x1B, 0x68, 0x30, 0x30, 0x30, 0x38])
        stream.append(contentsOf: [0x1B, 0x65])
        stream.append(contentsOf: [0x1B, 0x40, 0x30])
        stream.append(contentsOf: [0x1B, 0x6F])
        stream.append(contentsOf: Array("Hi\r\n".utf8))

        let decoded = ImageWriterDecoder(options: .init(model: .imageWriterLQ)).decode(stream)
        #expect(decoded.pages.count == 1)
        #expect(decoded.extractedText.contains("Hi"))
        #expect(!decoded.extractedText.contains("0008"))
    }

    @Test("DeskWriter 3.1 bidirectional queries, ESC , c A header, and PCL3 Mode 9 delta-row")
    func deskWriterBidirectionalQueriesAndMode9DeltaRow() throws {
        #expect(ClassicPrinterType.deskWriter.supportsDeskWriterDeviceQuery)
        #expect(!ClassicPrinterType.laserWriter.supportsDeskWriterDeviceQuery)

        // 1. Verify DW 3.1 (AppleTalk) CODE 8157 query replies
        let q0 = PAPServer.deskWriterQueryReplies(for: Data("\u{1B}*r0K".utf8))
        #expect(q0 == [Data("\u{1B}\\0k5KC2113\r".utf8)])

        let q2 = PAPServer.deskWriterQueryReplies(for: Data("\u{1B}*r+2K".utf8))
        #expect(q2 == [Data("\u{1B}\\2k4K$HB0\r".utf8)])

        let q3 = PAPServer.deskWriterQueryReplies(for: Data("\u{1B}*r+3K".utf8))
        #expect(q3.count == 1)
        let q3Str = String(decoding: try #require(q3.first), as: UTF8.self)
        #expect(q3Str.hasPrefix("\u{1B}\\3k50K"))
        #expect(q3Str.hasSuffix("\r"))
        #expect(q3Str.count == "\u{1B}\\3k50K".count + 50 + 1)

        // 2. Verify PCL3 Mode 9 (Compressed Replacement Delta Row) + ESC , c A header skipping
        var pcl = Data()
        // Regular PCL3 raster data must not trigger a device query reply.
        #expect(PAPServer.deskWriterQueryReplies(for: Data("\u{1B}*b0m2w\u{FF}\u{00}".utf8)).isEmpty)

        // Spooler header comments from DW 3.1 PDEF 100 entry_0: must not emit text/blank page
        pcl.append(contentsOf: Array("\u{1B},cA JOB testuser\r\u{1B},cA DOCUMENT untitled\r".utf8))
        // Start raster at 300 dpi, Mode 9
        pcl.append(contentsOf: Array("\u{1B}*t300R\u{1B}*r0A\u{1B}*b9M".utf8))
        // Row 0: literal control byte 0x01 (replace 2 bytes at offset 0): 0xFF, 0xAA
        pcl.append(contentsOf: Array("\u{1B}*b3W".utf8))
        pcl.append(contentsOf: [0x01, 0xFF, 0xAA])
        // Row 1: repeat control byte 0x82 (bit7=1, offset=0, repeat count=(2+2)=4 bytes of 0xCC)
        pcl.append(contentsOf: Array("\u{1B}*b2W".utf8))
        pcl.append(contentsOf: [0x82, 0xCC])
        // End raster + Form Feed
        pcl.append(contentsOf: Array("\u{1B}*rB\u{0C}".utf8))

        let decoded = PCL3Decoder().decode(pcl)
        #expect(decoded.pages.count == 1)
        #expect(decoded.extractedText.isEmpty)
        #expect(decoded.pages[0].width > 0 && decoded.pages[0].height > 0)
        #expect(decoded.rasterRowsDecoded == 2)
    }

    @Test("LaserWriter 8.5.1 PrintingLib quoted DSC queries and PAP SendData bitmap capacity")
    func laserWriter851DSCQueriesAndPAPBitmapCapacity() {
        let responder = PostScriptQueryResponder()
        let query = Data("""
        %!PS-Adobe-3.0 Query
        %%?BeginFeatureQuery: *?Separations
        (False\\n)print
        %%?EndQuery: Unknown
        %%?BeginFeatureQuery: *FreeVM
        (")print vmstatus exch sub 40 string cvs print("\\n)print
        %%?EndFeatureQuery: Unknown
        %%?BeginFeatureQuery: *Product
        ("\\()print product print(\\)")print
        %%?EndFeatureQuery: Unknown
        %%?BeginFeatureQuery: *LanguageLevel
        (")print 3 string cvs print("\\n)
        %%?EndFeatureQuery: Unknown
        %%?BeginFontListQuery
        (*){cvn ==}bind 128 string/Font resourceforall
        (*)=
        %%?EndFontListQuery: Unknown
        %%EOF
        """.utf8)
        let reply = String(decoding: responder.respond(to: query), as: UTF8.self)
        #expect(reply.contains("False\r"))
        #expect(reply.contains("\"8388608\"\r"))
        #expect(reply.contains("\"(LaserWriter 16/600 PS)\"\r"))
        #expect(reply.contains("\"2\"\r"))
        #expect(reply.contains("/Helvetica\r"))

        // Verify PAP SendData ATP bitmap contiguous buffer calculation
        #expect(PAPConnection.acceptedPacketCount(for: 0x01) == 1)
        #expect(PAPConnection.acceptedPacketCount(for: 0x03) == 2)
        #expect(PAPConnection.acceptedPacketCount(for: 0x0F) == 4)
        #expect(PAPConnection.acceptedPacketCount(for: 0xFF) == 8)
    }
}

/// Delivers datagrams to one server and records what it sends.
private actor RecordingPrinterIO: AppleTalkDatagramIO {
    private var incoming: [AppleTalkDatagram] = []
    private(set) var sent: [Data] = []
    func open(interface: String, promiscuous: Bool) async throws {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func close() async {}
    func inject(_ datagram: AppleTalkDatagram) { incoming.append(datagram) }
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        if protocolType == DDPConstants.protocolNBP { sent.append(payload) }
    }
    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? {
        if incoming.isEmpty { try await Task.sleep(for: .milliseconds(2)); return nil }
        return incoming.removeFirst()
    }
}

@Suite("Lookup of many printers", .timeLimit(.minutes(5)))
struct ManyPrintersLookupTests {
    /// Fifteen entities with long names are more than the 586 bytes of one datagram.
    @Test("Every printer is in the answer when the names are long")
    func longNames() async throws {
        let io = RecordingPrinterIO()
        let names = (10..<25).map { "A Printer With a Rather Long Name" .prefix(29) + "\($0)" }
        let server = PAPMultiPrinterServer(
            io: io, interface: "en0", localAddress: AppleTalkAddress(network: 10, node: 5, socket: 0),
            configurations: names.map { PAPServerConfiguration(printerName: String($0)) }
        )
        _ = try await server.start()
        await io.inject(AppleTalkDatagram(
            sourceNet: 10, sourceNode: 9, sourceSocket: 130, destinationNet: 10, destinationNode: 5, destinationSocket: 2,
            protocolType: DDPConstants.protocolNBP,
            payload: NBPBuilder.lookupPacket(object: "=", type: "LaserWriter", zone: "*", id: 5, address: .init(network: 10, node: 9, socket: 130))
        ))
        var found: Set<String> = []
        // Generous, because a busy Mac runner can stand still for many seconds.
        let deadline = ContinuousClock.now + .seconds(40)
        while found.count < names.count, ContinuousClock.now < deadline {
            found = Set(await io.sent.flatMap { NBPParser.parseLookupReply($0) }.map(\.object))
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(found == Set(names.map { String($0) }))
        #expect(await io.sent.allSatisfy { $0.count <= DDPConstants.maxPayloadSize })
        await server.stop()
    }
}
