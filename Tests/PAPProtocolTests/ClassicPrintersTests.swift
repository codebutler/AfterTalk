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
@testable import AppleTalkCore
@testable import PAPProtocol

// MARK: - Local In-Process Virtual Ethernet Hub

private final class ClassicPrintersVirtualHub: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID = 0
    private var devices: [(id: Int, device: QueuedFrameDevice)] = []

    func attach() -> QueuedFrameDevice {
        let myID = lock.withLock {
            nextID += 1
            return nextID
        }
        let device = QueuedFrameDevice { [weak self] frame in
            guard let self else { return }
            let targets: [QueuedFrameDevice] = self.lock.withLock {
                self.devices.compactMap { $0.id == myID ? nil : $0.device }
            }
            for target in targets {
                target.deliver(frame)
            }
        }
        lock.withLock { devices.append((myID, device)) }
        return device
    }

    func closeAll() {
        let all = lock.withLock { devices.map(\.device) }
        for dev in all {
            dev.close()
        }
    }
}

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

    @Test("ClassicPrinterType NBP types, CLI tokens, DSC query gating, and distinct SLS sockets")
    func testClassicPrinterTypeMappings() {
        #expect(ClassicPrinterType.laserWriter.nbpType == "LaserWriter")
        #expect(ClassicPrinterType.imageWriterII.nbpType == "ImageWriter")
        #expect(ClassicPrinterType.imageWriterLQ.nbpType == "LQ")
        #expect(ClassicPrinterType.deskWriter.nbpType == "DeskWriter")
        #expect(ClassicPrinterType.styleWriter.nbpType == "Color StyleWriter")
        #expect(ClassicPrinterType.styleWriter.aliasNBPTypes.contains("StyleWriter"))
        #expect(ClassicPrinterType.styleWriter.aliasNBPTypes.contains("GrayShare"))

        #expect(ClassicPrinterType.from(cliToken: "laserwriter") == .laserWriter)
        #expect(ClassicPrinterType.from(cliToken: "imagewriter") == .imageWriterII)
        #expect(ClassicPrinterType.from(cliToken: "iw2") == .imageWriterII)
        #expect(ClassicPrinterType.from(cliToken: "lq") == .imageWriterLQ)
        #expect(ClassicPrinterType.from(cliToken: "deskwriter") == .deskWriter)
        #expect(ClassicPrinterType.from(cliToken: "pcl3") == .deskWriter)
        #expect(ClassicPrinterType.from(cliToken: "stylewriter") == .styleWriter)
        #expect(ClassicPrinterType.from(cliToken: "grayshare") == .styleWriter)
        #expect(ClassicPrinterType.from(cliToken: "unknown") == nil)

        #expect(ClassicPrinterType.from(nbpType: "LaserWriter") == .laserWriter)
        #expect(ClassicPrinterType.from(nbpType: "imagewriter") == .imageWriterII)
        #expect(ClassicPrinterType.from(nbpType: "LQ") == .imageWriterLQ)
        #expect(ClassicPrinterType.from(nbpType: "DeskWriter") == .deskWriter)
        #expect(ClassicPrinterType.from(nbpType: "Color StyleWriter") == .styleWriter)
        #expect(ClassicPrinterType.from(nbpType: "GrayShare") == .styleWriter)

        // Only LaserWriter handles PostScript DSC 2.0 interactive queries (Inside AppleTalk Ch. 14 p. 14-12)
        #expect(ClassicPrinterType.laserWriter.supportsPostScriptDSCQueries == true)
        #expect(ClassicPrinterType.imageWriterII.supportsPostScriptDSCQueries == false)
        #expect(ClassicPrinterType.imageWriterLQ.supportsPostScriptDSCQueries == false)
        #expect(ClassicPrinterType.deskWriter.supportsPostScriptDSCQueries == false)
        #expect(ClassicPrinterType.styleWriter.supportsPostScriptDSCQueries == false)

        // Every printer type has a unique default SLS socket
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
            let expectedCRC = RasterPageEncoder.pngCRC32(type: typeBytes, data: chunkData)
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

    @Test("ImageWriter LQ decodes 24-pin 216 dpi ESC C 3-byte columns and 4-color ribbon")
    func testImageWriterLQ24PinDecoder() {
        var stream = Data()
        // ESC c, ESC K 2 (Magenta), ESC C 0002 -> 2 columns * 3 bytes = 6 bytes
        // Col 0: top pin 0 (b0=0x01), middle pin 8 (b1=0x01), bottom pin 23 (b2=0x80)
        // Col 1: all zeros
        stream.append(contentsOf: Array("\u{1B}c\u{1B}K2\u{1B}C0002".utf8))
        stream.append(contentsOf: [0x01, 0x01, 0x80, 0x00, 0x00, 0x00])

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
        #expect(result.graphicsColumnsDecoded == 2)

        let page = result.pages[0]
        #expect(page.dpiX == 216)
        #expect(page.dpiY == 216)
        #expect(page.pixel(x: 0, y: 0) == .magenta)   // pin 0 (top of byte 0)
        #expect(page.pixel(x: 0, y: 1) == .white)     // pin 1 unset
        #expect(page.pixel(x: 0, y: 8) == .magenta)   // pin 8 (top of byte 1)
        #expect(page.pixel(x: 0, y: 23) == .magenta)  // pin 23 (bottom of byte 2)
        #expect(page.pixel(x: 1, y: 0) == .white)     // col 1 blank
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

    // MARK: - 6. StyleWriter / GrayShare Decoder Tests

    @Test("StyleWriterDecoder handles plain text, PCL3, and proprietary GrayShare binary spools")
    func testStyleWriterDecoder() {
        let decoder = StyleWriterDecoder()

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

        // Opaque proprietary GrayShare QuickDraw binary stream
        let binarySpool = Data([0x00, 0x11, 0x02, 0xFF, 0x0C, 0x00, 0xFE, 0xED, 0x00, 0x01, 0x02, 0x03])
        let rawRes = decoder.decode(binarySpool)
        #expect(rawRes.detectedFormat == .proprietarySpool)
        #expect(rawRes.pages.isEmpty)
        #expect(rawRes.summary.contains("00 11 02 FF"))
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
    func testPrintOutputBackendClassicPrinters() throws {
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
    #endif

    // MARK: - 9. Simultaneous Multi-Printer PAPMultiPrinterServer Loopback Test

    @Test("PAPMultiPrinterServer hosts LaserWriter + ImageWriter II + LQ + DeskWriter + StyleWriter simultaneously")
    func testSimultaneousMultiPrinterPAPServer() async throws {
        let hub = ClassicPrintersVirtualHub()
        defer { hub.closeAll() }

        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x01, 0x00, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x01, 0x00, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }

        let fastTiming = PAPTiming(
            openConnRetryInterval: .milliseconds(150),
            printerBusyRetryInterval: .milliseconds(100),
            arbitrationDuration: .milliseconds(30),
            sendDataRetryInterval: .milliseconds(200),
            tickleInterval: .seconds(10),
            connectionTimeout: .seconds(30),
            statusTimeout: .seconds(2),
            statusRetryInterval: .milliseconds(250),
            closeTimeout: .milliseconds(200)
        )

        let configs: [PAPServerConfiguration] = ClassicPrinterType.allCases.map { pType in
            PAPServerConfiguration(
                printerName: pType.derivedPrinterName(fromBaseName: "Lab"),
                printerType: pType,
                timing: fastTiming
            )
        }

        let collector = MultiJobCollector()
        let multiServer = PAPMultiPrinterServer(
            node: serverNode,
            configurations: configs,
            onJobReceived: { job in
                collector.append(job)
            }
        )

        let boundPrinters = try await multiServer.start()
        #expect(boundPrinters.count == ClassicPrinterType.allCases.count)
        // All 5 virtual printers must have distinct ATP/PAP SLS sockets
        let distinctSockets = Set(boundPrinters.map(\.address.socket))
        #expect(distinctSockets.count == ClassicPrinterType.allCases.count)

        let client = PAPClient(node: clientNode, timing: fastTiming)

        // Verify live PAP SendStatus and send a real protocol-authentic print job to each virtual printer!
        for bound in boundPrinters {
            let status = try await client.getStatus(at: bound.address)
            #expect(status == "status: idle")

            let payload: Data
            switch bound.printerType {
            case .laserWriter:
                payload = Data("%!PS-Adobe-2.0\n%%Title: (LW Job)\nshowpage\n%%EOF\n".utf8)
            case .imageWriterII:
                payload = VintagePrinterEncoder.encodeTextForImageWriterII("Hello IW2")
            case .imageWriterLQ:
                payload = VintagePrinterEncoder.encodeTextForImageWriterLQ("Hello LQ")
            case .deskWriter:
                payload = VintagePrinterEncoder.encodeTextForDeskWriter("Hello DeskWriter")
            case .styleWriter:
                payload = Data("Hello StyleWriter".utf8)
            }
            try await client.sendJob(payload, to: bound.address)
        }

        // Wait briefly for asynchronous job delivery callbacks
        let deadline = ContinuousClock.now + .seconds(3)
        while collector.all.count < ClassicPrinterType.allCases.count && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }

        let received = collector.all
        #expect(received.count == ClassicPrinterType.allCases.count)
        let receivedTypes = Set(received.map(\.printerType))
        #expect(receivedTypes == Set(ClassicPrinterType.allCases))

        // Verify ImageWriter II job decodes cleanly without PostScript DSC interference
        let iwJob = try #require(received.first(where: { $0.printerType == .imageWriterII }))
        let iwDecoded = ImageWriterDecoder(options: .init(model: .imageWriterII)).decode(iwJob.data)
        #expect(iwDecoded.extractedText.contains("Hello IW2"))

        // Verify DeskWriter PCL3 job decodes cleanly
        let dwJob = try #require(received.first(where: { $0.printerType == .deskWriter }))
        let dwDecoded = PCL3Decoder().decode(dwJob.data)
        #expect(dwDecoded.extractedText.contains("Hello DeskWriter"))

        await multiServer.stop()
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
            openConnRetryInterval: .milliseconds(120),
            printerBusyRetryInterval: .milliseconds(80),
            arbitrationDuration: .milliseconds(25),
            sendDataRetryInterval: .milliseconds(150),
            tickleInterval: .seconds(10),
            connectionTimeout: .seconds(30),
            statusTimeout: .seconds(2),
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

        let deadline = ContinuousClock.now + .seconds(2)
        while collector.all.count < 2 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(Set(collector.all.map(\.printerType)) == Set([.imageWriterII, .deskWriter]))

        await server.stop()
        await serverIO.close()
        await clientIO.close()
    }
}
