// AirPrintBridgeTests.swift
// AirPrintBridgeTests
//
// Comprehensive unit & loopback integration test suite for AfterTalk's AirPrint / IPP 2.0
// printer bridge (`AirPrintBridge`), verified under `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1`:
// - RFC 8010 binary IPP codec round-trips (all value tags, multi-valued 1setOf, nested collections,
//   trailing document payloads, and malformed/truncated packet rejection)
// - Pure-Swift Apple URF (`image/urf`) & PWG-Raster (`image/pwg-raster`, BE & LE) decoders
// - Rendering pipeline (URF, PWG-Raster, text, PostScript, PDF -> LaserWriter PS, ImageWriter II/LQ,
//   HP DeskWriter PCL3) verified by decoding rendered streams back through `ImageWriterDecoder` / `PCL3Decoder`
// - AirPrint Bonjour DNS-SD TXT record builder (`_ipp._tcp` + `_universal._sub._ipp._tcp`, RFC 6763 clamping)
// - End-to-end SwiftNIO HTTP/1.1 IPP 2.0 loopback tests (`Expect: 100-continue`,
//   `Get-Printer-Attributes`, `Validate-Job`, `Print-Job`, `Create-Job` + `Send-Document`,
//   `Get-Jobs`, `Get-Job-Attributes`, `Cancel-Job`, `Cancel-My-Jobs`, multi-printer `/printers/<slug>`,
//   and live forwarding over loopback mock PAP printer!)

import Foundation
import TestSupport
import Testing
import AirPrintBridge
import AppleTalkCore
import PAPProtocol
import NIOCore
import NIOHTTP1
import NIOPosix

// MARK: - 1. RFC 8010 Binary IPP Codec Tests

@Suite("RFC 8010 Binary IPP Codec")
struct IPPWireCodecTests {
    @Test("Round-trips all RFC 8010 value tags, 1setOf arrays, nested collections, and document data")
    func roundTripFullMessage() throws {
        let nestedMediaSize = IPPValue.collection([
            IPPAttribute(name: "x-dimension", value: .integer(21590)),
            IPPAttribute(name: "y-dimension", value: .integer(27940)),
        ])
        let mediaCol = IPPValue.collection([
            IPPAttribute(name: "media-size", value: nestedMediaSize),
            IPPAttribute(name: "media-type", value: .keyword("stationery")),
            IPPAttribute(name: "media-top-margin", value: .integer(423)),
        ])
        let dateTime = IPPDateTime(
            year: 2026, month: 12, day: 28,
            hour: 15, minute: 30, second: 45,
            deciseconds: 5, utcDirection: 0x2D, utcHours: 5, utcMinutes: 0
        )

        let original = IPPMessage(
            version: .v2_0,
            operation: .printJob,
            requestID: 42,
            groups: [
                IPPAttributeGroup(tag: .operationAttributes, attributes: [
                    IPPAttribute(name: "attributes-charset", value: .charset("utf-8")),
                    IPPAttribute(name: "attributes-natural-language", value: .naturalLanguage("en")),
                    IPPAttribute(name: "printer-uri", value: .uri("ipp://127.0.0.1:8631/printers/lw")),
                    IPPAttribute(name: "requesting-user-name", value: .nameWithoutLanguage("eric")),
                    IPPAttribute(name: "job-name", value: .nameWithLanguage(language: "en", name: "Report")),
                    IPPAttribute(name: "document-format", value: .mimeMediaType("application/pdf")),
                    IPPAttribute(name: "requested-attributes", values: [.keyword("all"), .keyword("media-col-default")]),
                    IPPAttribute(name: "uri-scheme", value: .uriScheme("ipp")),
                ]),
                IPPAttributeGroup(tag: .jobAttributes, attributes: [
                    IPPAttribute(name: "copies", value: .integer(2)),
                    IPPAttribute(name: "color-supported", value: .boolean(true)),
                    IPPAttribute(name: "orientation-requested", value: .enum(3)),
                    IPPAttribute(name: "copies-supported", value: .rangeOfInteger(lower: 1, upper: 99)),
                    IPPAttribute(name: "printer-resolution", value: .resolution(IPPResolution(crossFeed: 300, feed: 300))),
                    IPPAttribute(name: "date-time-at-creation", value: .dateTime(dateTime)),
                    IPPAttribute(name: "status-message", value: .textWithoutLanguage("Ready")),
                    IPPAttribute(name: "localized-msg", value: .textWithLanguage(language: "en-us", text: "OK")),
                    IPPAttribute(name: "opaque-bytes", value: .octetString(Data([0xDE, 0xAD, 0xBE, 0xEF]))),
                    IPPAttribute(name: "no-val", value: .noValue),
                    IPPAttribute(name: "media-col", value: mediaCol),
                ]),
            ],
            data: Data("%PDF-1.4\nhello world\n".utf8)
        )

        let encoded = original.encode()
        let decoded = try IPPMessage.decode(from: encoded)
        #expect(decoded == original)
        #expect(decoded.version == .v2_0)
        #expect(decoded.operation == .printJob)
        #expect(decoded.requestID == 42)
        #expect(decoded.operationAttributes?.stringValues(for: "requested-attributes") == ["all", "media-col-default"])
        #expect(decoded.data == Data("%PDF-1.4\nhello world\n".utf8))
    }

    @Test("Rejects truncated header, missing end-of-attributes, bad boolean, and invalid lengths")
    func rejectsMalformedMessages() {
        #expect(throws: IPPCodecError.truncatedHeader) {
            _ = try IPPMessage.decode(from: Data([0x02, 0x00, 0x00]))
        }
        #expect(throws: IPPCodecError.missingEndOfAttributes) {
            // Valid 8-byte header + operation group tag, but no 0x03 end tag.
            _ = try IPPMessage.decode(from: Data([0x02, 0x00, 0x00, 0x0B, 0x00, 0x00, 0x00, 0x01, 0x01]))
        }
        #expect(throws: IPPCodecError.attributeOutsideGroup) {
            // Integer value tag before any group delimiter tag.
            _ = try IPPMessage.decode(from: Data([0x02, 0x00, 0x00, 0x0B, 0x00, 0x00, 0x00, 0x01, 0x21, 0x00, 0x01, 0x61, 0x00, 0x04, 0, 0, 0, 1, 0x03]))
        }
        #expect(throws: IPPCodecError.invalidBooleanByte(0x02)) {
            _ = try IPPMessage.decode(from: Data([
                0x02, 0x00, 0x00, 0x0B, 0x00, 0x00, 0x00, 0x01,
                0x01, 0x22, 0x00, 0x01, 0x62, 0x00, 0x01, 0x02,
                0x03,
            ]))
        }
    }
}

// MARK: - 2. Pure-Swift Apple URF & PWG-Raster Decoder Tests

@Suite("Apple URF & PWG-Raster Decoders")
struct AirPrintRasterCodecTests {
    @Test("Apple URF 24-bit sRGB, 8-bit sGray, and 32-bit DeviceCMYK encode/decode round-trip")
    func appleURFRoundTrip() throws {
        var page1 = RasterPage(width: 16, height: 12, dpiX: 300, dpiY: 300)
        for y in 0..<4 {
            for x in 0..<8 {
                page1.setPixel(x: x, y: y, color: RasterColor(r: 220, g: 40, b: 20))
            }
        }
        for y in 6..<10 {
            for x in 4..<12 {
                page1.setPixel(x: x, y: y, color: RasterColor(r: 10, g: 120, b: 240))
            }
        }

        // 1. 24-bit sRGB (multi-page)
        let urfRGB = AppleURFCodec.encode([page1, page1], colorSpace: .sRGB)
        #expect(AppleURFCodec.isURF(urfRGB))
        let decodedRGB = try AppleURFCodec.decode(urfRGB)
        #expect(decodedRGB.count == 2)
        #expect(decodedRGB[0].width == 16 && decodedRGB[0].height == 12 && decodedRGB[0].dpiX == 300)
        #expect(decodedRGB[0].pixel(x: 2, y: 2) == RasterColor(r: 220, g: 40, b: 20))
        #expect(decodedRGB[0].pixel(x: 6, y: 8) == RasterColor(r: 10, g: 120, b: 240))
        #expect(decodedRGB[0].pixel(x: 15, y: 11) == .white)

        // 2. 8-bit sGray
        let urfGray = AppleURFCodec.encode([page1], colorSpace: .sGray)
        let decodedGray = try AppleURFCodec.decode(urfGray)
        #expect(decodedGray.count == 1)
        let darkPx = decodedGray[0].pixel(x: 2, y: 2)
        #expect(darkPx.r == darkPx.g && darkPx.g == darkPx.b && darkPx.r < 120)
        #expect(decodedGray[0].pixel(x: 15, y: 11) == .white)

        // 3. 32-bit DeviceCMYK
        let urfCMYK = AppleURFCodec.encode([page1], colorSpace: .deviceCMYK)
        let decodedCMYK = try AppleURFCodec.decode(urfCMYK)
        #expect(decodedCMYK.count == 1)
        let redPx = decodedCMYK[0].pixel(x: 2, y: 2)
        #expect(redPx.r > 200 && redPx.g < 60 && redPx.b < 40)
        #expect(decodedCMYK[0].pixel(x: 15, y: 11) == .white)
    }

    @Test("PWG-Raster (PWG 5102.4 RaS2) 24-bit sRGB, 8-bit sGray, and 1-bit K encode/decode round-trip")
    func pwgRasterRoundTrip() throws {
        var page = RasterPage(width: 24, height: 10, dpiX: 300, dpiY: 300)
        for y in 2..<6 {
            for x in 3..<15 {
                page.setPixel(x: x, y: y, color: RasterColor(r: 0, g: 0, b: 0))
            }
        }
        page.setPixel(x: 20, y: 8, color: RasterColor(r: 255, g: 0, b: 128))

        // 1. 24-bit sRGB
        let pwgRGB = PWGRasterCodec.encode([page], colorSpace: .sRGB, bitsPerColor: 8)
        #expect(PWGRasterCodec.isPWGRaster(pwgRGB))
        let decRGB = try PWGRasterCodec.decode(pwgRGB)
        #expect(decRGB.count == 1)
        #expect(decRGB[0].width == 24 && decRGB[0].height == 10 && decRGB[0].dpiX == 300)
        #expect(decRGB[0].pixel(x: 5, y: 3) == .pureBlack)
        #expect(decRGB[0].pixel(x: 20, y: 8) == RasterColor(r: 255, g: 0, b: 128))
        #expect(decRGB[0].pixel(x: 0, y: 0) == .white)

        // 2. 1-bit K monochrome
        let pwg1Bit = PWGRasterCodec.encode([page], colorSpace: .black, bitsPerColor: 1)
        let dec1Bit = try PWGRasterCodec.decode(pwg1Bit)
        #expect(dec1Bit.count == 1)
        #expect(dec1Bit[0].pixel(x: 5, y: 3) == .pureBlack)
        #expect(dec1Bit[0].pixel(x: 0, y: 0) == .white)

        // 3. 8-bit sGray
        let pwgGray = PWGRasterCodec.encode([page], colorSpace: .sGray, bitsPerColor: 8)
        let decGray = try PWGRasterCodec.decode(pwgGray)
        #expect(decGray.count == 1)
        #expect(decGray[0].pixel(x: 5, y: 3) == .pureBlack)
    }

    @Test("Rejects corrupt magic and truncated headers in URF and PWG-Raster")
    func rejectsCorruptRasterStreams() {
        #expect(throws: AirPrintRasterError.invalidMagic(expected: "UNIRAST\\0")) {
            _ = try AppleURFCodec.decode(Data("NOTARASTER123456".utf8))
        }
        #expect(throws: AirPrintRasterError.invalidMagic(expected: "RaS2")) {
            _ = try PWGRasterCodec.decode(Data("BAD!1234".utf8))
        }
        #expect(throws: AirPrintRasterError.truncatedHeader) {
            _ = try AppleURFCodec.decode(Data("UNIRAST\0\0\0\0\u{01}short".utf8))
        }
    }
}

// MARK: - 3. Rendering Pipeline & Vintage Printer Round-Trip Tests

@Suite("AirPrint Rendering Pipeline")
struct AirPrintJobRendererTests {
    /// A Letter page loses 9 points above and 40 below, 245 dots at 360 dpi. A label of 6 inches keeps its size.
    @Test("The last line of a page lands on the same sheet of an EPSON Stylus", arguments: [(3300, 3600...3715), (1800, 2160...2160)])
    func stylusSheetHeight(_ rows: Int, _ end: ClosedRange<Int>) async throws {
        try await onOwnThreads {
            // A narrow strip of a 300 dpi page, with ink at the very end.
            var page = RasterPage(width: 80, height: rows, dpiX: 300, dpiY: 300)
            for x in 0..<80 { page.setPixel(x: x, y: rows - 1, color: .pureBlack) }
            let job = [UInt8](try AirPrintJobRenderer.render(
                documentData: AppleURFCodec.encode([page], colorSpace: .sRGB), declaredMimeType: "image/urf",
                title: "Footer", targetPrinterType: .epsonStylus, colorMode: false
            ).wireData)
            // `ESC ( v 2 0 nL nH` moves the paper, here only down to the band of 24 lines that has the footer.
            let move = try #require(job.indices.first { job[$0...].starts(with: [0x1B, 0x28, 0x76, 2, 0]) })
            let top = Int(job[move + 5]) + Int(job[move + 6]) << 8
            #expect(end.contains(top + 24))
        }
    }

    /// A Letter page loses half an inch, 150 dots at 300 dpi. A label of 6 inches keeps its size.
    /// The printer is told which paper the page needs: 2 is Letter, 26 A4 and 3 Legal.
    @Test("A page fits the sheet of a Color StyleWriter 6500", arguments: [
        (3300, 3150, 2), (1800, 1800, 2), (3508, 3357, 26), (4200, 4050, 3),
    ])
    func colorStyleWriter6500SheetHeight(_ rows: Int, _ expected: Int, _ paper: Int) async throws {
        try await onOwnThreads {
            var page = RasterPage(width: 80, height: rows, dpiX: 300, dpiY: 300)
            for x in 0..<80 { page.setPixel(x: x, y: rows - 1, color: .pureBlack) }
            let job = [UInt8](try AirPrintJobRenderer.render(
                documentData: AppleURFCodec.encode([page], colorSpace: .sRGB), declaredMimeType: "image/urf",
                title: "Footer", targetPrinterType: .colorStyleWriter6500, colorMode: false
            ).wireData)
            // `ESC * b 2 M` chooses the compression, and then every row is one `ESC * b n W`: there is only one plane.
            let sent = job.indices.count { job[$0...].starts(with: Array("\u{1B}*b".utf8)) } - 1
            #expect(sent == expected)
            #expect(Data(job).range(of: Data("\u{1B}E\u{1B}&l\(paper)A\u{1B}&l1H".utf8)) != nil)
        }
    }

    @Test("A Color StyleWriter 4100 or 4500, which may hold only black ink, is shared in black unless color is turned on")
    func colorStyleWriter4500Color() {
        func shared(_ color: Bool?) -> Bool {
            AirPrintBridgedPrinterConfig(
                displayName: "Den", appleTalkTarget: "Den:ColorStyleWriter4000", printerType: .colorStyleWriter4500,
                colorSupported: color
            ).colorSupported
        }
        #expect(!shared(nil))
        #expect(shared(true))
    }

    /// Letter at 300 dpi loses 150 rows in black and 189 in color, where a DeskJet 600 can't print as far down.
    @Test("A page fits the sheet of a Color StyleWriter 4100 or 4500", arguments: [(false, 3150), (true, 3111)])
    func colorStyleWriter4500SheetHeight(_ color: Bool, _ expected: Int) async throws {
        try await onOwnThreads {
            var page = RasterPage(width: 80, height: 3300, dpiX: 300, dpiY: 300)
            for x in 0..<80 { page.setPixel(x: x, y: 3299, color: .pureBlack) }
            let job = [UInt8](try AirPrintJobRenderer.render(
                documentData: AppleURFCodec.encode([page], colorSpace: .sRGB), declaredMimeType: "image/urf",
                title: "Footer", targetPrinterType: .colorStyleWriter4500, colorMode: color
            ).wireData)
            // `ESC * b 2 B` in the setup and `ESC * b 9 M` for the compression, then one command for each ink of each row.
            let sent = job.indices.count { job[$0...].starts(with: Array("\u{1B}*b".utf8)) } - 2
            #expect(sent == expected * (color ? 4 : 1))
            #expect(Data(job).range(of: Data("\u{1B}&l2A\u{1B}&l-2H".utf8)) != nil)
        }
    }

    /// 26 is A4 and 3 Legal: the long edge of the page names the paper.
    @Test("A landscape page keeps its paper on a Color StyleWriter 6500", arguments: [(877, 620, 26), (1050, 637, 3)])
    func colorStyleWriter6500Landscape(_ width: Int, _ height: Int, _ paper: Int) async throws {
        try await onOwnThreads {
            let page = RasterPage(width: width, height: height, dpiX: 75, dpiY: 75)
            let job = try AirPrintJobRenderer.render(
                documentData: PWGRasterCodec.encode([page], colorSpace: .sRGB, bitsPerColor: 8),
                declaredMimeType: "image/pwg-raster", title: "Landscape", targetPrinterType: .colorStyleWriter6500,
                colorMode: false
            ).wireData
            #expect(job.range(of: Data("\u{1B}E\u{1B}&l\(paper)A".utf8)) != nil)
        }
    }

    @Test("Renders URF and PWG-Raster jobs into valid PostScript, ImageWriter II/LQ, and DeskWriter PCL3")
    func renderRasterToAllClassicPrinters() async throws {
        try await onOwnThreads {
            var page = RasterPage(width: 64, height: 32, dpiX: 150, dpiY: 150)
            for y in 4..<28 {
                for x in 8..<56 {
                    let color = x < 32 ? RasterColor.pureBlack : RasterColor.cyan
                    page.setPixel(x: x, y: y, color: color)
                }
            }
            let urfData = AppleURFCodec.encode([page], colorSpace: .sRGB)
            let pwgData = PWGRasterCodec.encode([page], colorSpace: .sRGB, bitsPerColor: 8)

            // 1. URF -> LaserWriter monochrome PostScript DSC 2.0
            let lwMono = try AirPrintJobRenderer.render(
                documentData: urfData,
                declaredMimeType: "image/urf",
                title: "Test URF",
                targetPrinterType: .laserWriter,
                colorMode: false
            )
            let lwText = String(decoding: lwMono.wireData, as: UTF8.self)
            #expect(lwText.hasPrefix("%!PS-Adobe-2.0"))
            #expect(lwText.contains("readhexstring"))
            #expect(lwText.contains("showpage"))
            #expect(lwText.contains("%%EOF"))

            // 2. PWG-Raster -> ImageWriter II 8-pin color -> round-trip verify with ImageWriterDecoder!
            let iw2 = try AirPrintJobRenderer.render(
                documentData: pwgData,
                declaredMimeType: "image/pwg-raster",
                title: "Test PWG",
                targetPrinterType: .imageWriterII,
                colorMode: true
            )
            let decodedIW2 = ImageWriterDecoder(options: .init(model: .imageWriterII)).decode(iw2.wireData)
            #expect(!decodedIW2.pages.isEmpty)
            #expect(decodedIW2.pages[0].hasInk)

            // 3. URF -> ImageWriter LQ 24-pin -> round-trip verify with ImageWriterDecoder!
            let iwlq = try AirPrintJobRenderer.render(
                documentData: urfData,
                declaredMimeType: "image/urf",
                title: "Test LQ",
                targetPrinterType: .imageWriterLQ,
                colorMode: false
            )
            let decodedLQ = ImageWriterDecoder(options: .init(model: .imageWriterLQ)).decode(iwlq.wireData)
            #expect(!decodedLQ.pages.isEmpty)
            #expect(decodedLQ.pages[0].hasInk)

            // 4. PWG-Raster -> HP DeskWriter PCL3 color -> round-trip verify with PCL3Decoder!
            let dw = try AirPrintJobRenderer.render(
                documentData: pwgData,
                declaredMimeType: "image/pwg-raster",
                title: "Test DW",
                targetPrinterType: .deskWriter,
                colorMode: true
            )
            let decodedDW = PCL3Decoder().decode(dw.wireData)
            #expect(!decodedDW.pages.isEmpty)
            #expect(decodedDW.pages[0].hasInk)

            // 5. Plain text -> LaserWriter & ImageWriter II
            let txtPS = try AirPrintJobRenderer.render(
                documentData: Data("Hello Vintage Mac!\n".utf8),
                declaredMimeType: "text/plain",
                title: "Greeting",
                targetPrinterType: .laserWriter,
                colorMode: false
            )
            #expect(String(decoding: txtPS.wireData, as: UTF8.self).contains("(Hello Vintage Mac!) show"))

            // 6. PostScript passthrough to LaserWriter
            let rawPS = Data("%!PS-Adobe-3.0\nshowpage\n%%EOF\n".utf8)
            let passthrough = try AirPrintJobRenderer.render(
                documentData: rawPS,
                declaredMimeType: "application/postscript",
                title: "Passthrough",
                targetPrinterType: .laserWriter,
                colorMode: false
            )
            #expect(passthrough.wireData == rawPS)
        }
    }

    @Test("Preserves full US Letter physical page dimensions (612x792 pt) when downsampling 300-DPI AirPrint rasters for LaserWriter")
    func preservesPhysicalPageSizeWhenDownsamplingForLaserWriter() async {
        await onOwnThreads {
            // 300-DPI US Letter page: 2550x3300 px = 8.5 x 11.0 in = 612 x 792 PostScript points.
            let letter300 = RasterPage(width: 2550, height: 3300, dpiX: 300, dpiY: 300)

            let monoPS = String(decoding: PostScriptPageEncoder.encode([letter300], title: "Letter Mono", color: false), as: UTF8.self)
            #expect(monoPS.contains("0.00 0.00 translate"))
            #expect(monoPS.contains("612.00 792.00 scale"))
            #expect(monoPS.contains("1200 1553 1 [1200 0 0 -1553 0 1553]"))

            let colorPS = String(decoding: PostScriptPageEncoder.encode([letter300], title: "Letter Color", color: true), as: UTF8.self)
            #expect(colorPS.contains("0.00 0.00 translate"))
            #expect(colorPS.contains("612.00 792.00 scale"))
            #expect(colorPS.contains("600 776 8 [600 0 0 -776 0 776]"))
        }
    }
}

// MARK: - 4. AirPrint Bonjour TXT Record & PAP Status Mapping Tests

@Suite("AirPrint Bonjour TXT & Status Mapping")
struct AirPrintAdvertisementTests {
    /// Its own queue can hold the last reference, and waiting there for that queue ends the process.
    @Test("An advertiser that nobody keeps after stopping it goes away quietly")
    func advertiserStops() async throws {
        for _ in 1...200 {
            let advertiser = AirPrintBonjourAdvertiser()
            advertiser.start(printers: [], host: "127.0.0.1", port: 0)
            advertiser.stop()
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    @Test("A printer name from the LAN that starts with a dash is passed to avahi-publish-service after --", arguments: ["-h", "--host=other.local", "-a"])
    func avahiArgumentsEndOptionsBeforeName(displayName: String) throws {
        let printer = AirPrintBridgedPrinterConfig(
            displayName: displayName,
            appleTalkTarget: "\(displayName):LaserWriter",
            printerType: .laserWriter,
            zone: "*",
            address: "65280.42.251",
            colorSupported: false,
            enabled: true
        )
        let args = AirPrintAdvertisement.avahiPublishArguments(for: printer, host: "192.168.1.10", port: 8631)
        let endOfOptions = try #require(args.firstIndex(of: "--"))
        #expect(args[..<endOfOptions].allSatisfy { $0.hasPrefix("--") })
        #expect(Array(args[endOfOptions...].prefix(4)) == ["--", displayName, "_ipp._tcp", "8631"])
        #expect(args.first == "--subtype=_universal._sub._ipp._tcp")
        #expect(args.contains("ty=\(displayName)"))
    }

    @Test("Builds spec-compliant RFC 6763 AirPrint TXT records with mandatory keys and UUID stability")
    func txtRecordCompliance() {
        let printer = AirPrintBridgedPrinterConfig(
            displayName: "Office LaserWriter",
            appleTalkTarget: "Office LaserWriter:LaserWriter",
            printerType: .laserWriter,
            zone: "Engineering",
            address: "65280.42.251",
            colorSupported: false,
            enabled: true
        )
        let pairs = AirPrintAdvertisement.txtRecords(for: printer, host: "192.168.1.10", port: 8631)
        let dict = Dictionary(uniqueKeysWithValues: pairs.map { ($0.key, $0.value) })

        #expect(dict["txtvers"] == "1")
        #expect(dict["qtotal"] == "1")
        #expect(dict["rp"] == "printers/office-laserwriter")
        #expect(dict["ty"] == "Office LaserWriter")
        #expect(dict["pdl"] == "application/pdf,image/urf,image/pwg-raster,\(AirPrintJobRenderer.canDecodeJPEG ? "image/jpeg," : "")application/postscript,text/plain")
        #expect(dict["URF"] == "V1.4,CP1,W8,RS300,DM1")
        #expect(dict["Color"] == "F")
        #expect(dict["Duplex"] == "F")
        #expect(dict["UUID"] == printer.deterministicUUID)
        #expect(dict["UUID"]?.count == 36)
        #expect(dict["adminurl"] == "http://192.168.1.10:8631/printers/office-laserwriter")

        // Verify wire encoding obeys RFC 6763 §6.1 length-prefixed format.
        let wire = AirPrintAdvertisement.encodeTXTRecordWireData(for: printer, host: "192.168.1.10", port: 8631)
        var offset = 0
        var entryCount = 0
        while offset < wire.count {
            let len = Int(wire[offset])
            offset += 1 + len
            entryCount += 1
        }
        #expect(offset == wire.count)
        #expect(entryCount == pairs.count)

        // Color printer includes SRGB24 in URF and Color=T.
        let colorIW = AirPrintBridgedPrinterConfig(
            displayName: "Color ImageWriter II",
            appleTalkTarget: "Color IW:ImageWriter",
            printerType: .imageWriterII,
            colorSupported: true
        )
        let colorDict = Dictionary(uniqueKeysWithValues: AirPrintAdvertisement.txtRecords(for: colorIW, host: "192.168.1.10", port: 8631).map { ($0.key, $0.value) })
        #expect(colorDict["Color"] == "T")
        #expect(colorDict["URF"] == "V1.4,CP1,W8,SRGB24,RS300,DM1")
    }

    @Test("Maps ImageWriter binary PAP status bitmask and LaserWriter/DeskWriter ASCII status to IPP")
    func papStatusMapping() {
        let iwIdle = AirPrintBridge.mapPAPStatusToIPP(
            rawStatus: ImageWriterStatusBitmask.idleColor,
            textStatus: "",
            printerType: .imageWriterII
        )
        #expect(iwIdle.state == 3 && iwIdle.reasons == ["none"])

        let iwBusy = AirPrintBridge.mapPAPStatusToIPP(
            rawStatus: ImageWriterStatusBitmask.busyColor,
            textStatus: "",
            printerType: .imageWriterII
        )
        #expect(iwBusy.state == 4)

        let iwOutOfPaper = AirPrintBridge.mapPAPStatusToIPP(
            rawStatus: ImageWriterStatusBitmask.encode(outOfPaper: true, coverOpen: true),
            textStatus: "",
            printerType: .imageWriterLQ
        )
        #expect(iwOutOfPaper.state == 5)
        #expect(iwOutOfPaper.reasons.contains("media-empty-error"))
        #expect(iwOutOfPaper.reasons.contains("cover-open-error"))

        let dwBusy = AirPrintBridge.mapPAPStatusToIPP(
            rawStatus: Data("status:busy\r".utf8),
            textStatus: "status:busy\r",
            printerType: .deskWriter
        )
        #expect(dwBusy.state == 4)
    }

    @Test("Names in a printer's status text are not taken for its condition", arguments: [
        ("%%[ job: James; document: Letter; status: busy; source: AppleTalk ]%%", 4, "none"),
        ("job: Al; document: Jam recipes; status: busy", 4, "none"),
        ("job: Al; document: Paper out; cover open; status: idle", 3, "none"),
        ("job: Busy Bee; status: idle", 3, "none"),
        ("job: Al; status: PrinterError: paper jam; source: AppleTalk", 5, "media-jam-error"),
        ("%%[ PrinterError: out of paper ]%%", 5, "media-empty-error"),
        ("Paper jammed", 5, "media-jam-error"),
    ])
    func statusTextNames(text: String, state: Int, reason: String) {
        let status = AirPrintBridge.mapPAPStatusToIPP(rawStatus: Data(text.utf8), textStatus: text, printerType: .laserWriter)
        #expect(Int(status.state) == state)
        #expect(status.reasons.contains(reason) || (reason == "none" && !status.reasons.contains { $0.hasSuffix("-error") }))
    }
}

// MARK: - 5. End-to-End HTTP/1.1 IPP 2.0 Loopback Integration Tests

/// Thread-safe capture sink for verifying forwarded print jobs in loopback tests.
private actor CapturedForwardLog {
    struct Entry: Sendable {
        let printerSlug: String
        let printerType: ClassicPrinterType
        let jobName: String
        let wireData: Data
    }

    private var entries: [Entry] = []
    private var delay: Duration = .zero

    func setDelay(_ d: Duration) {
        delay = d
    }

    func record(printerSlug: String, printerType: ClassicPrinterType, jobName: String, wireData: Data) async throws {
        if delay > .zero {
            try await Task.sleep(for: delay)
        }
        entries.append(Entry(printerSlug: printerSlug, printerType: printerType, jobName: jobName, wireData: wireData))
    }

    func snapshot() -> [Entry] {
        entries
    }
}

/// Minimal SwiftNIO HTTP/1.1 client helper for IPP loopback tests (zero cooperative pool blocking!).
private func sendLoopbackHTTP(
    port: UInt16,
    method: HTTPMethod,
    path: String,
    body: Data = Data(),
    contentType: String = "application/ipp",
    expectContinue: Bool = false
) async throws -> (status: HTTPResponseStatus, headers: HTTPHeaders, body: Data, saw100Continue: Bool) {
    final class ClientHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = HTTPClientResponsePart
        typealias OutboundOut = HTTPClientRequestPart

        let method: HTTPMethod
        let path: String
        let host: String
        let contentType: String
        let body: Data
        let expectContinue: Bool
        let promise: EventLoopPromise<(HTTPResponseStatus, HTTPHeaders, Data, Bool)>

        var saw100 = false
        var finalHead: HTTPResponseHead?
        var responseData = Data()
        var bodySent = false

        init(
            method: HTTPMethod,
            path: String,
            host: String,
            contentType: String,
            body: Data,
            expectContinue: Bool,
            promise: EventLoopPromise<(HTTPResponseStatus, HTTPHeaders, Data, Bool)>
        ) {
            self.method = method
            self.path = path
            self.host = host
            self.contentType = contentType
            self.body = body
            self.expectContinue = expectContinue
            self.promise = promise
        }

        func channelActive(context: ChannelHandlerContext) {
            var headers = HTTPHeaders()
            headers.add(name: "Host", value: host)
            headers.add(name: "Connection", value: "close")
            if method == .POST {
                headers.add(name: "Content-Type", value: contentType)
                headers.add(name: "Content-Length", value: "\(body.count)")
                if expectContinue {
                    headers.add(name: "Expect", value: "100-continue")
                }
            }
            let head = HTTPRequestHead(version: .http1_1, method: method, uri: path, headers: headers)
            context.write(wrapOutboundOut(.head(head)), promise: nil)
            if !expectContinue {
                sendBodyAndEnd(context: context)
            } else {
                context.flush()
            }
        }

        private func sendBodyAndEnd(context: ChannelHandlerContext) {
            guard !bodySent else { return }
            bodySent = true
            if !body.isEmpty {
                var buf = context.channel.allocator.buffer(capacity: body.count)
                buf.writeBytes(body)
                context.write(wrapOutboundOut(.body(.byteBuffer(buf))), promise: nil)
            }
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            switch unwrapInboundIn(data) {
            case .head(let head):
                if head.status == .continue {
                    saw100 = true
                    sendBodyAndEnd(context: context)
                } else {
                    finalHead = head
                }
            case .body(var buf):
                if let bytes = buf.readBytes(length: buf.readableBytes) {
                    responseData.append(contentsOf: bytes)
                }
            case .end:
                if let head = finalHead {
                    promise.succeed((head.status, head.headers, responseData, saw100))
                    context.close(promise: nil)
                }
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            promise.fail(error)
            context.close(promise: nil)
        }

        func channelInactive(context: ChannelHandlerContext) {
            if let head = finalHead {
                promise.succeed((head.status, head.headers, responseData, saw100))
            } else {
                promise.fail(CancellationError())
            }
        }
    }

    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    do {
        let promise = group.next().makePromise(of: (HTTPResponseStatus, HTTPHeaders, Data, Bool).self)
        let handler = ClientHandler(
            method: method,
            path: path,
            host: "127.0.0.1:\(port)",
            contentType: contentType,
            body: body,
            expectContinue: expectContinue,
            promise: promise
        )
        let timeoutTask = group.next().scheduleTask(in: .seconds(5)) {
            struct HTTPTimeoutError: Error, CustomStringConvertible {
                let description: String
            }
            promise.fail(HTTPTimeoutError(description: "Timeout on \(method) \(path) expectContinue=\(expectContinue) saw100=\(handler.saw100) bodySent=\(handler.bodySent)"))
        }
        let bootstrap = ClientBootstrap(group: group)
            .channelInitializer { channel in
                // Use `syncOperations` on the channel's EventLoop so non-Sendable NIO HTTP handlers
                // (`HTTPRequestEncoder`, `ByteToMessageHandler`) compile cleanly under Swift 6,
                // and `.forward` so `HTTPResponseDecoder` delivers `100 Continue` to `ClientHandler`.
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(HTTPRequestEncoder())
                    try channel.pipeline.syncOperations.addHandler(
                        ByteToMessageHandler(HTTPResponseDecoder(informationalResponseStrategy: .forward))
                    )
                    try channel.pipeline.syncOperations.addHandler(handler)
                }
            }
        _ = try await bootstrap.connect(host: "127.0.0.1", port: Int(port)).get()
        let result = try await promise.futureResult.get()
        timeoutTask.cancel()
        try await group.shutdownGracefully()
        return (result.0, result.1, result.2, result.3)
    } catch {
        try? await group.shutdownGracefully()
        throw error
    }
}

/// In-memory bidirectional mock `AppleTalkDatagramIO` pair routing by node so a real
/// `PAPServer` (using both its SLS socket and dynamic connection socket) and `PAPClient`
/// can exchange live PAP frames over loopback in Swift tests!
private actor LoopbackNodeQueue {
    private var queue: [AppleTalkDatagram] = []
    private var closed = false

    func deliver(_ dg: AppleTalkDatagram) {
        queue.append(dg)
    }

    func popNext() -> (dgram: AppleTalkDatagram?, closed: Bool) {
        if !queue.isEmpty {
            return (queue.removeFirst(), false)
        }
        return (nil, closed)
    }

    func close() {
        closed = true
    }
}

private final class LoopbackEndpointIO: AppleTalkDatagramIO, @unchecked Sendable {
    let inbox = LoopbackNodeQueue()
    weak var peer: LoopbackEndpointIO?
    let localAddress: AppleTalkAddress

    init(localAddress: AppleTalkAddress) {
        self.localAddress = localAddress
    }

    func open(interface: String, promiscuous: Bool) async throws {}

    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        let dg = AppleTalkDatagram(
            sourceNet: localAddress.network,
            sourceNode: localAddress.node,
            sourceSocket: sourceSocket,
            destinationNet: destination.network,
            destinationNode: destination.node,
            destinationSocket: destination.socket,
            protocolType: protocolType,
            payload: payload
        )
        if let peer {
            await peer.inbox.deliver(dg)
        }
    }

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for p in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: p)
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        while !Task.isCancelled {
            let state = await inbox.popNext()
            if let dgram = state.dgram {
                return dgram
            }
            if state.closed {
                throw AppleTalkIOError.deviceClosed
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw CancellationError()
    }

    func close() async {
        await inbox.close()
    }
}

@Suite("AirPrint IPP 2.0 Server Loopback Integration")
struct AirPrintIPPServerIntegrationTests {
    private func makeOpGroup(uri: String, extra: [IPPAttribute] = []) -> IPPAttributeGroup {
        var attrs: [IPPAttribute] = [
            IPPAttribute(name: "attributes-charset", value: .charset("utf-8")),
            IPPAttribute(name: "attributes-natural-language", value: .naturalLanguage("en")),
            IPPAttribute(name: "printer-uri", value: .uri(uri)),
        ]
        attrs.append(contentsOf: extra)
        return IPPAttributeGroup(tag: .operationAttributes, attributes: attrs)
    }

    @Test("Full AirPrint IPP 2.0 lifecycle over HTTP/1.1 (Expect 100-continue, Get-Printer-Attributes, Validate-Job, Print-Job, Create-Job + Send-Document, Get-Jobs, Cancel-Job, HTML admin)")
    func fullIPPLifecycleLoopback() async throws {
        let log = CapturedForwardLog()
        let lwConfig = AirPrintBridgedPrinterConfig(
            displayName: "Office LaserWriter",
            appleTalkTarget: "Office LaserWriter:LaserWriter",
            printerType: .laserWriter,
            address: "65280.42.251",
            colorSupported: false,
            enabled: true
        )
        let iwConfig = AirPrintBridgedPrinterConfig(
            displayName: "Studio ImageWriter II",
            appleTalkTarget: "Studio IW:ImageWriter",
            printerType: .imageWriterII,
            address: "65280.43.250",
            colorSupported: true,
            enabled: true
        )
        let config = try AirPrintBridgeConfiguration.build(
            bindHost: "127.0.0.1",
            port: 0,
            enableBonjour: false,
            printers: [lwConfig, iwConfig]
        )

        let bridge = AirPrintBridge(
            configuration: config,
            deliverJob: { job in
                let rendered = try await AirPrintJobRenderer.renderAsync(
                    documentData: job.documentData,
                    declaredMimeType: job.documentFormat,
                    title: job.jobName,
                    targetPrinterType: job.printer.printerType,
                    colorMode: job.colorRequested && job.printer.colorSupported
                )
                try await log.record(
                    printerSlug: job.printer.id,
                    printerType: job.printer.printerType,
                    jobName: job.jobName,
                    wireData: rendered.wireData
                )
                return (rendered.wireData.count, rendered.pageCount, rendered.summary)
            }
        )

        let port = try await bridge.start()
        #expect(port > 0)
        defer {
            Task { await bridge.stop() }
        }

        // 1. GET /printers/office-laserwriter admin HTML status page
        let htmlResp = try await sendLoopbackHTTP(port: port, method: .GET, path: "/printers/office-laserwriter")
        #expect(htmlResp.status == .ok)
        let html = String(decoding: htmlResp.body, as: UTF8.self)
        #expect(html.contains("Office LaserWriter"))
        #expect(html.contains("ipp://"))

        // 2. Get-Printer-Attributes on Studio ImageWriter II (color AirPrint compliance check)
        let iwURI = "ipp://127.0.0.1:\(port)/printers/studio-imagewriter-ii"
        let gpaReq = IPPMessage(
            version: .v2_0,
            operation: .getPrinterAttributes,
            requestID: 1,
            groups: [makeOpGroup(uri: iwURI)]
        )
        let gpaHTTP = try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/studio-imagewriter-ii", body: gpaReq.encode())
        #expect(gpaHTTP.status == .ok)
        let gpaResp = try IPPMessage.decode(from: gpaHTTP.body)
        #expect(gpaResp.statusCode == .successfulOK)
        let pAttrs = try #require(gpaResp.printerAttributes)
        #expect(pAttrs.stringValue(for: "printer-name") == "Studio ImageWriter II")
        #expect(pAttrs.boolValue(for: "color-supported") == true)
        #expect(pAttrs.stringValues(for: "urf-supported").contains("SRGB24"))
        #expect(pAttrs.stringValues(for: "document-format-supported").contains("image/urf"))
        #expect(pAttrs.stringValues(for: "document-format-supported").contains("image/pwg-raster"))
        #expect(pAttrs.attribute(named: "media-col-default") != nil)
        #expect(pAttrs.attribute(named: "pwg-raster-document-resolution-supported") != nil)

        // 3. Validate-Job (valid vs unsupported document format)
        let validReq = IPPMessage(
            version: .v2_0,
            operation: .validateJob,
            requestID: 2,
            groups: [makeOpGroup(uri: iwURI, extra: [IPPAttribute(name: "document-format", value: .mimeMediaType("image/urf"))])]
        )
        let validResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/studio-imagewriter-ii", body: validReq.encode()).body)
        #expect(validResp.statusCode == .successfulOK)

        let badFmtReq = IPPMessage(
            version: .v2_0,
            operation: .validateJob,
            requestID: 3,
            groups: [makeOpGroup(uri: iwURI, extra: [IPPAttribute(name: "document-format", value: .mimeMediaType("video/mp4"))])]
        )
        let badFmtResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/studio-imagewriter-ii", body: badFmtReq.encode()).body)
        #expect(badFmtResp.statusCode == .clientErrorDocumentFormatNotSupported)

        // 4. Print-Job with Apple URF + Expect: 100-continue -> Studio ImageWriter II
        var samplePage = RasterPage(width: 32, height: 16, dpiX: 150, dpiY: 150)
        for y in 2..<14 {
            for x in 4..<28 {
                samplePage.setPixel(x: x, y: y, color: RasterColor.magenta)
            }
        }
        let urfPayload = AppleURFCodec.encode([samplePage], colorSpace: .sRGB)
        let printReq = IPPMessage(
            version: .v2_0,
            operation: .printJob,
            requestID: 4,
            groups: [makeOpGroup(uri: iwURI, extra: [
                IPPAttribute(name: "requesting-user-name", value: .nameWithoutLanguage("alice")),
                IPPAttribute(name: "job-name", value: .nameWithoutLanguage("iPhone Photo")),
                IPPAttribute(name: "document-format", value: .mimeMediaType("image/urf")),
            ])],
            data: urfPayload
        )
        let printHTTP = try await sendLoopbackHTTP(
            port: port,
            method: .POST,
            path: "/printers/studio-imagewriter-ii",
            body: printReq.encode(),
            expectContinue: true
        )
        #expect(printHTTP.saw100Continue)
        let printResp = try IPPMessage.decode(from: printHTTP.body)
        #expect(printResp.statusCode == .successfulOK)
        let jobID1 = try #require(printResp.jobAttributes?.intValue(for: "job-id"))

        // Wait briefly for async delivery to complete
        for _ in 0..<40 {
            if await log.snapshot().count >= 1 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let entriesAfter1 = await log.snapshot()
        #expect(entriesAfter1.count == 1)
        #expect(entriesAfter1[0].printerSlug == "studio-imagewriter-ii")
        #expect(entriesAfter1[0].printerType == .imageWriterII)
        let verifiedIW = ImageWriterDecoder(options: .init(model: .imageWriterII)).decode(entriesAfter1[0].wireData)
        #expect(!verifiedIW.pages.isEmpty && verifiedIW.pages[0].hasInk)

        // 5. Get-Job-Attributes verifies job completed
        let gjaReq = IPPMessage(
            version: .v2_0,
            operation: .getJobAttributes,
            requestID: 5,
            groups: [makeOpGroup(uri: iwURI, extra: [IPPAttribute(name: "job-id", value: .integer(jobID1))])]
        )
        let gjaResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/studio-imagewriter-ii", body: gjaReq.encode()).body)
        #expect(gjaResp.statusCode == .successfulOK)
        #expect(gjaResp.jobAttributes?.intValue(for: "job-state") == IPPJobState.completed.rawValue)

        // 6. Create-Job + Send-Document (PWG-Raster) -> Office LaserWriter
        let lwURI = "ipp://127.0.0.1:\(port)/printers/office-laserwriter"
        let createReq = IPPMessage(
            version: .v2_0,
            operation: .createJob,
            requestID: 6,
            groups: [makeOpGroup(uri: lwURI, extra: [
                IPPAttribute(name: "requesting-user-name", value: .nameWithoutLanguage("bob")),
                IPPAttribute(name: "job-name", value: .nameWithoutLanguage("Invoice")),
            ])]
        )
        let createResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/office-laserwriter", body: createReq.encode()).body)
        #expect(createResp.statusCode == .successfulOK)
        let jobID2 = try #require(createResp.jobAttributes?.intValue(for: "job-id"))

        let pwgPayload = PWGRasterCodec.encode([samplePage], colorSpace: .sGray, bitsPerColor: 8)
        let sendDocReq = IPPMessage(
            version: .v2_0,
            operation: .sendDocument,
            requestID: 7,
            groups: [makeOpGroup(uri: lwURI, extra: [
                IPPAttribute(name: "job-id", value: .integer(jobID2)),
                IPPAttribute(name: "document-format", value: .mimeMediaType("image/pwg-raster")),
                IPPAttribute(name: "last-document", value: .boolean(true)),
            ])],
            data: pwgPayload
        )
        let sendDocResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/office-laserwriter", body: sendDocReq.encode()).body)
        #expect(sendDocResp.statusCode == .successfulOK)

        for _ in 0..<40 {
            if await log.snapshot().count >= 2 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let entriesAfter2 = await log.snapshot()
        #expect(entriesAfter2.count == 2)
        #expect(entriesAfter2[1].printerSlug == "office-laserwriter")
        #expect(String(decoding: entriesAfter2[1].wireData, as: UTF8.self).hasPrefix("%!PS-Adobe-2.0"))

        // 7. Get-Jobs (which-jobs=completed)
        let getJobsReq = IPPMessage(
            version: .v2_0,
            operation: .getJobs,
            requestID: 8,
            groups: [makeOpGroup(uri: lwURI, extra: [IPPAttribute(name: "which-jobs", value: .keyword("completed"))])]
        )
        let getJobsResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/office-laserwriter", body: getJobsReq.encode()).body)
        #expect(getJobsResp.statusCode == .successfulOK)
        #expect(getJobsResp.groups.filter { $0.tag == .jobAttributes }.count == 1)

        // 8. Cancel-Job on an open Create-Job + Cancel-My-Jobs
        let createCancelReq = IPPMessage(
            version: .v2_0,
            operation: .createJob,
            requestID: 9,
            groups: [makeOpGroup(uri: lwURI, extra: [IPPAttribute(name: "requesting-user-name", value: .nameWithoutLanguage("charlie"))])]
        )
        let jobID3 = try #require(try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/office-laserwriter", body: createCancelReq.encode()).body).jobAttributes?.intValue(for: "job-id"))

        let cancelReq = IPPMessage(
            version: .v2_0,
            operation: .cancelJob,
            requestID: 10,
            groups: [makeOpGroup(uri: lwURI, extra: [IPPAttribute(name: "job-id", value: .integer(jobID3))])]
        )
        let cancelResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/office-laserwriter", body: cancelReq.encode()).body)
        #expect(cancelResp.statusCode == .successfulOK)

        let createCancelMyReq = IPPMessage(
            version: .v2_0,
            operation: .createJob,
            requestID: 11,
            groups: [makeOpGroup(uri: lwURI, extra: [IPPAttribute(name: "requesting-user-name", value: .nameWithoutLanguage("charlie"))])]
        )
        _ = try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/office-laserwriter", body: createCancelMyReq.encode())

        let cancelMyReq = IPPMessage(
            version: .v2_0,
            operation: .cancelMyJobs,
            requestID: 12,
            groups: [makeOpGroup(uri: lwURI, extra: [IPPAttribute(name: "requesting-user-name", value: .nameWithoutLanguage("charlie"))])]
        )
        let cancelMyResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/office-laserwriter", body: cancelMyReq.encode()).body)
        #expect(cancelMyResp.statusCode == .successfulOK)

        await bridge.stop()
    }

    @Test("End-to-end HTTP/IPP Print-Job forwards rendered PostScript through PAPClient into a live loopback PAPServer", .timeLimit(.minutes(5)))
    func endToEndIPPToPAPServerLoopback() async throws {
        let printerAddr = AppleTalkAddress(network: 65280, node: 42, socket: 251)
        let clientAddr = AppleTalkAddress(network: 65280, node: 10, socket: 0x24)

        let serverIO = LoopbackEndpointIO(localAddress: printerAddr)
        let clientIO = LoopbackEndpointIO(localAddress: clientAddr)
        serverIO.peer = clientIO
        clientIO.peer = serverIO

        actor ReceivedPAPBox {
            var jobs: [PAPReceivedJob] = []
            var clientDone = false
            var deliveryError: (any Error)?
            func append(_ j: PAPReceivedJob) { jobs.append(j) }
            func markClientDone() { clientDone = true }
            func fail(_ error: any Error) { deliveryError = error }
            func isFinished() -> Bool { (!jobs.isEmpty && clientDone) || deliveryError != nil }
            func all() -> [PAPReceivedJob] { jobs }
        }
        let receivedBox = ReceivedPAPBox()

        // Use fast loopback PAP timing (50ms arbitration window instead of 2s spec default) so
        // end-to-end delivery + CloseConn finishes quickly. The client gives up opening after five
        // tries, so the retry interval keeps its default: at 50ms, a CI runner that stalls for a
        // quarter of a second would lose the job.
        let testTiming = PAPTiming(
            printerBusyRetryInterval: .milliseconds(50),
            arbitrationDuration: .milliseconds(50),
            sendDataRetryInterval: .milliseconds(100),
            closeTimeout: .milliseconds(250)
        )
        let papConfig = PAPServerConfiguration(
            printerName: "Mock LaserWriter",
            printerType: .laserWriter,
            slsSocket: printerAddr.socket,
            timing: testTiming
        )
        let papServer = PAPServer(
            io: serverIO,
            interface: "lo0",
            localAddress: printerAddr,
            ownsIO: false,
            configuration: papConfig,
            onJobReceived: { job in
                await receivedBox.append(job)
            }
        )
        try await papServer.start()
        defer {
            Task {
                await papServer.stop()
                await serverIO.close()
                await clientIO.close()
            }
        }

        // Bridge configured with explicit AppleTalk net.node.socket addressing our live PAPServer.
        let bridgedPrinter = AirPrintBridgedPrinterConfig(
            displayName: "Mock LaserWriter",
            appleTalkTarget: "65280.42.251",
            printerType: .laserWriter,
            address: "65280.42.251",
            colorSupported: false,
            enabled: true
        )
        let bridgeConfig = try AirPrintBridgeConfiguration.build(
            bindHost: "127.0.0.1",
            port: 0,
            enableBonjour: false,
            printers: [bridgedPrinter]
        )

        let bridge = AirPrintBridge(
            configuration: bridgeConfig,
            deliverJob: { job in
                let rendered = try await AirPrintJobRenderer.renderAsync(
                    documentData: job.documentData,
                    declaredMimeType: job.documentFormat,
                    title: job.jobName,
                    targetPrinterType: job.printer.printerType,
                    colorMode: false
                )
                let papClient = PAPClient(io: clientIO, localSocket: clientAddr.socket, timing: testTiming)
                do {
                    try await papClient.sendJob(rendered.wireData, to: printerAddr)
                } catch {
                    await receivedBox.fail(error)
                    throw error
                }
                await receivedBox.markClientDone()
                return (rendered.wireData.count, rendered.pageCount, rendered.summary)
            }
        )

        let port = try await bridge.start()
        defer { Task { await bridge.stop() } }

        // Submit an AirPrint IPP Print-Job (plain text -> PostScript DSC 2.0 -> PAPClient -> PAPServer).
        let uri = "ipp://127.0.0.1:\(port)/printers/mock-laserwriter"
        let printReq = IPPMessage(
            version: .v2_0,
            operation: .printJob,
            requestID: 99,
            groups: [makeOpGroup(uri: uri, extra: [
                IPPAttribute(name: "job-name", value: .nameWithoutLanguage("Loopback PAP Proof")),
                IPPAttribute(name: "document-format", value: .mimeMediaType("text/plain")),
            ])],
            data: Data("Printed via AirPrint over AppleTalk PAP!\n".utf8)
        )
        let httpResp = try await sendLoopbackHTTP(port: port, method: .POST, path: "/printers/mock-laserwriter", body: printReq.encode())
        #expect(httpResp.status == .ok)
        let ippResp = try IPPMessage.decode(from: httpResp.body)
        #expect(ippResp.statusCode == .successfulOK)

        // Wait for both PAPServer job receipt and PAPClient clean CloseConn completion, however
        // slow the machine is; the time limit ends a delivery that never finishes.
        while await !receivedBox.isFinished() {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await receivedBox.deliveryError == nil)
        let papJobs = await receivedBox.all()
        #expect(papJobs.count == 1)
        let firstJob = try #require(papJobs.first)
        let receivedPS = String(decoding: firstJob.data, as: UTF8.self)
        #expect(receivedPS.hasPrefix("%!PS-Adobe-2.0"))
        #expect(receivedPS.contains("Printed via AirPrint over AppleTalk PAP!"))

        await bridge.stop()
        await papServer.stop()
    }

    @Test("Enforces RFC 8011 request validation, Get-Jobs default requested-attributes, PWG 5100.12/14 attributes, and per-printer FIFO PAP serialization")
    func rfc8011ConformanceAndFIFOQueue() async throws {
        actor ConcurrencyTracker {
            var active = 0
            var maxObserved = 0
            var order: [Int32] = []
            func begin(_ id: Int32) {
                active += 1
                if active > maxObserved { maxObserved = active }
                order.append(id)
            }
            func end() {
                active -= 1
            }
            func stats() -> (maxObserved: Int, order: [Int32]) {
                (maxObserved, order)
            }
        }
        let tracker = ConcurrencyTracker()

        let monoPrinter = AirPrintBridgedPrinterConfig(
            displayName: "Lab LaserWriter",
            appleTalkTarget: "Lab LaserWriter:LaserWriter",
            printerType: .laserWriter,
            address: "65280.50.251",
            colorSupported: false,
            enabled: true
        )
        let colorPrinter = AirPrintBridgedPrinterConfig(
            displayName: "Lab DeskWriter",
            appleTalkTarget: "Lab DeskWriter:DeskWriter",
            printerType: .deskWriter,
            address: "65280.51.251",
            colorSupported: true,
            enabled: true
        )
        let config = try AirPrintBridgeConfiguration.build(
            bindHost: "127.0.0.1",
            port: 0,
            enableBonjour: false,
            printers: [monoPrinter, colorPrinter]
        )

        let bridge = AirPrintBridge(
            configuration: config,
            deliverJob: { job in
                await tracker.begin(job.jobID)
                try await Task.sleep(for: .milliseconds(60))
                await tracker.end()
                return (job.documentData.count, 1, "Delivered \(job.jobID)")
            }
        )
        let port = try await bridge.start()
        defer { Task { await bridge.stop() } }

        let lwPath = "/printers/lab-laserwriter"
        let lwURI = "ipp://127.0.0.1:\(port)\(lwPath)"
        let dwPath = "/printers/lab-deskwriter"
        let dwURI = "ipp://127.0.0.1:\(port)\(dwPath)"

        // 1. RFC 8011 §4.1.1: request-id == 0 -> client-error-bad-request
        let badReqID = IPPMessage(version: .v2_0, operation: .getPrinterAttributes, requestID: 0, groups: [makeOpGroup(uri: lwURI)])
        let badReqIDResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: lwPath, body: badReqID.encode()).body)
        #expect(badReqIDResp.statusCode == .clientErrorBadRequest)
        #expect(badReqIDResp.printerAttributes == nil)

        // 2. RFC 8011 §4.1.4: missing operation attributes / wrong ordering -> client-error-bad-request
        let noOpGroup = IPPMessage(version: .v2_0, operation: .getPrinterAttributes, requestID: 1, groups: [])
        let noOpResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: lwPath, body: noOpGroup.encode()).body)
        #expect(noOpResp.statusCode == .clientErrorBadRequest)

        let reversedOpGroup = IPPMessage(
            version: .v2_0,
            operation: .getPrinterAttributes,
            requestID: 2,
            groups: [IPPAttributeGroup(tag: .operationAttributes, attributes: [
                IPPAttribute(name: "attributes-natural-language", value: .naturalLanguage("en")),
                IPPAttribute(name: "attributes-charset", value: .charset("utf-8")),
                IPPAttribute(name: "printer-uri", value: .uri(lwURI)),
            ])]
        )
        let reversedResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: lwPath, body: reversedOpGroup.encode()).body)
        #expect(reversedResp.statusCode == .clientErrorBadRequest)

        // 3. RFC 8011 §4.2: missing printer-uri -> client-error-bad-request
        let noURI = IPPMessage(
            version: .v2_0,
            operation: .getPrinterAttributes,
            requestID: 3,
            groups: [IPPAttributeGroup(tag: .operationAttributes, attributes: [
                IPPAttribute(name: "attributes-charset", value: .charset("utf-8")),
                IPPAttribute(name: "attributes-natural-language", value: .naturalLanguage("en")),
            ])]
        )
        let noURIResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: lwPath, body: noURI.encode()).body)
        #expect(noURIResp.statusCode == .clientErrorBadRequest)

        // 4. PWG 5100.12 §6.2 & PWG 5100.14 §5.2 attributes (mono vs color) + icon.png HTTP GET
        let gpaMono = try IPPMessage.decode(from: try await sendLoopbackHTTP(
            port: port,
            method: .POST,
            path: lwPath,
            body: IPPMessage(version: .v2_0, operation: .getPrinterAttributes, requestID: 4, groups: [makeOpGroup(uri: lwURI)]).encode()
        ).body)
        let monoAttrs = try #require(gpaMono.printerAttributes)
        #expect(monoAttrs.stringValue(for: "output-bin-default") == "face-down")
        #expect(monoAttrs.attribute(named: "media-size-supported") != nil)
        #expect(monoAttrs.intValue(for: "pages-per-minute") == 8)
        #expect(monoAttrs.attribute(named: "pages-per-minute-color") == nil)
        #expect(monoAttrs.stringValues(for: "document-format-supported").contains("image/jpeg") == AirPrintJobRenderer.canDecodeJPEG)
        #expect(monoAttrs.stringValue(for: "printer-device-id")?.contains("MFG:Apple;") == true)
        #expect(monoAttrs.attribute(named: "printer-config-change-date-time") != nil)
        #expect(monoAttrs.attribute(named: "printer-icons") != nil)

        let gpaColor = try IPPMessage.decode(from: try await sendLoopbackHTTP(
            port: port,
            method: .POST,
            path: dwPath,
            body: IPPMessage(version: .v2_0, operation: .getPrinterAttributes, requestID: 5, groups: [makeOpGroup(uri: dwURI)]).encode()
        ).body)
        let colorAttrs = try #require(gpaColor.printerAttributes)
        #expect(colorAttrs.intValue(for: "pages-per-minute-color") != nil)

        let iconHTTP = try await sendLoopbackHTTP(port: port, method: .GET, path: "\(lwPath)/icon.png")
        #expect(iconHTTP.status == .ok)
        #expect(iconHTTP.body.starts(with: Data([0x89, 0x50, 0x4E, 0x47])))

        // 5. RFC 8011 §3.3.1.1: Send-Document missing `last-document` -> client-error-bad-request
        let cjResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(
            port: port,
            method: .POST,
            path: lwPath,
            body: IPPMessage(version: .v2_0, operation: .createJob, requestID: 6, groups: [makeOpGroup(uri: lwURI)]).encode()
        ).body)
        let cjID = try #require(cjResp.jobAttributes?.intValue(for: "job-id"))
        // RFC 8011 §4.3.14.6–§4.3.14.7: Get-Job-Attributes on an unstarted job MUST return
        // `time-at-processing = no-value` and `time-at-completed = no-value`.
        let gjaUnstarted = try IPPMessage.decode(from: try await sendLoopbackHTTP(
            port: port,
            method: .POST,
            path: lwPath,
            body: IPPMessage(version: .v2_0, operation: .getJobAttributes, requestID: 60, groups: [makeOpGroup(uri: lwURI, extra: [IPPAttribute(name: "job-id", value: .integer(cjID))])]).encode()
        ).body)
        #expect(gjaUnstarted.jobAttributes?.attribute(named: "time-at-processing")?.values == [.noValue])
        #expect(gjaUnstarted.jobAttributes?.attribute(named: "time-at-completed")?.values == [.noValue])
        let missingLastDoc = IPPMessage(
            version: .v2_0,
            operation: .sendDocument,
            requestID: 7,
            groups: [makeOpGroup(uri: lwURI, extra: [
                IPPAttribute(name: "job-id", value: .integer(cjID)),
                IPPAttribute(name: "document-format", value: .mimeMediaType("text/plain")),
            ])],
            data: Data("hi".utf8)
        )
        let missingLastResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: lwPath, body: missingLastDoc.encode()).body)
        #expect(missingLastResp.statusCode == .clientErrorBadRequest)
        // Cancel open Create-Job cleanly
        _ = try await sendLoopbackHTTP(
            port: port,
            method: .POST,
            path: lwPath,
            body: IPPMessage(version: .v2_0, operation: .cancelJob, requestID: 8, groups: [makeOpGroup(uri: lwURI, extra: [IPPAttribute(name: "job-id", value: .integer(cjID))])]).encode()
        )

        // 6. Per-printer FIFO serialization: submit 3 concurrent jobs back-to-back
        var submittedIDs: [Int32] = []
        for idx in 0..<3 {
            let pReq = IPPMessage(
                version: .v2_0,
                operation: .printJob,
                requestID: Int32(20 + idx),
                groups: [makeOpGroup(uri: lwURI, extra: [
                    IPPAttribute(name: "job-name", value: .nameWithoutLanguage("Burst \(idx + 1)")),
                    IPPAttribute(name: "document-format", value: .mimeMediaType("text/plain")),
                ])],
                data: Data("Burst job \(idx + 1)\n".utf8)
            )
            let pResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: lwPath, body: pReq.encode()).body)
            #expect(pResp.statusCode == .successfulOK)
            submittedIDs.append(try #require(pResp.jobAttributes?.intValue(for: "job-id")))
        }

        // Wait for all 3 queued jobs to finish serially
        for _ in 0..<80 {
            let stats = await tracker.stats()
            if stats.order.count == 3 { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let stats = await tracker.stats()
        #expect(stats.maxObserved == 1)
        #expect(stats.order == submittedIDs)

        // 7. RFC 8011 §3.2.6.1: Get-Jobs without requested-attributes returns ONLY job-uri & job-id
        let gjDefaultReq = IPPMessage(
            version: .v2_0,
            operation: .getJobs,
            requestID: 30,
            groups: [makeOpGroup(uri: lwURI, extra: [IPPAttribute(name: "which-jobs", value: .keyword("completed"))])]
        )
        let gjDefaultResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: lwPath, body: gjDefaultReq.encode()).body)
        #expect(gjDefaultResp.statusCode == .successfulOK)
        let defaultGroups = gjDefaultResp.groups.filter { $0.tag == .jobAttributes }
        #expect(defaultGroups.count >= 3)
        for group in defaultGroups {
            let attrNames = Set(group.attributes.map(\.name))
            #expect(attrNames == Set(["job-uri", "job-id"]))
        }

        // And Get-Jobs with requested-attributes=all returns full job attributes
        let gjAllReq = IPPMessage(
            version: .v2_0,
            operation: .getJobs,
            requestID: 31,
            groups: [makeOpGroup(uri: lwURI, extra: [
                IPPAttribute(name: "which-jobs", value: .keyword("completed")),
                IPPAttribute(name: "requested-attributes", value: .keyword("all")),
            ])]
        )
        let gjAllResp = try IPPMessage.decode(from: try await sendLoopbackHTTP(port: port, method: .POST, path: lwPath, body: gjAllReq.encode()).body)
        let allGroup = try #require(gjAllResp.groups.first(where: { $0.tag == .jobAttributes }))
        #expect(allGroup.attribute(named: "job-state") != nil)
        #expect(allGroup.attribute(named: "job-name") != nil)

        await bridge.stop()
    }
}
