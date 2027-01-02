// LaserWriterUtilityTests.swift
// PAPProtocolTests
//
// Comprehensive unit tests and in-process AppleTalkNode / QueuedFrameDevice
// bidirectional PAP loopback tests for LaserWriter Utility (#354):
// - Pure-Swift PostScript string escaping & 31-byte MacRoman NBP name validation
// - Diagnostics, font list, startup page, rename, and executive output parsers
// - PFB binary-to-ASCII (hex wrapping, segment validation, error handling)
// - Classic Mac LWFN `'POST'` resource fork unpacking (chunk types 0..5, MacBinary, AppleDouble)
// - RAM & Disk `exitserver` font download payload wrapping
// - Full end-to-end bidirectional PAP loopback tests against `PAPServer` + `VirtualLaserWriterState`

import Foundation
import Testing
import TestSupport
@testable import AppleTalkCore
@testable import ClassicMacArchives
@testable import PAPProtocol
@testable import Utilities

// MARK: - In-Process Virtual Ethernet Hub

/// Helper to build a minimal valid Classic Mac resource fork containing `'POST'` resources.
private func makeTestResourceFork(postChunks: [(id: Int16, typeByte: UInt8, payload: Data)]) -> Data {
    // Resource fork layout per Inside Macintosh: More Macintosh Toolbox, Ch. 1:
    // Header (16B) + padding to offset 256 + Resource Data Area + Resource Map
    let dataOffset: UInt32 = 256
    var dataArea = Data()
    var entryOffsets: [Int] = []

    for chunk in postChunks {
        entryOffsets.append(dataArea.count)
        var resBytes = Data()
        resBytes.append(chunk.typeByte)
        resBytes.append(0x00) // reserved flags byte
        resBytes.append(chunk.payload)

        var len = UInt32(resBytes.count).bigEndian
        withUnsafeBytes(of: &len) { dataArea.append(contentsOf: $0) }
        dataArea.append(resBytes)
    }

    // Resource Map:
    // 16B reserved header copy + 4B next handle + 2B fileRef + 2B attrs + 2B typeListOffset (28) + 2B nameListOffset
    let typeListOffset: UInt16 = 28
    // Type list: 2B (typeCount - 1 = 0) + 8B single 'POST' type entry (type[4], count-1[2], refListOffset[2] = 10)
    // Reference list: 12B * postChunks.count
    let refListOffset: UInt16 = 10
    let nameListOffset: UInt16 = typeListOffset + 2 + 8 + UInt16(postChunks.count * 12)

    var map = Data(count: 24) // 16B header copy + 4B handle + 2B ref + 2B attrs
    var tlOff = typeListOffset.bigEndian
    withUnsafeBytes(of: &tlOff) { map.append(contentsOf: $0) }
    var nlOff = nameListOffset.bigEndian
    withUnsafeBytes(of: &nlOff) { map.append(contentsOf: $0) }

    // Type count - 1 = 0 (1 type: 'POST')
    var typeCountMinus1 = UInt16(0).bigEndian
    withUnsafeBytes(of: &typeCountMinus1) { map.append(contentsOf: $0) }
    map.append(contentsOf: "POST".utf8)
    var resCountMinus1 = UInt16(postChunks.count - 1).bigEndian
    withUnsafeBytes(of: &resCountMinus1) { map.append(contentsOf: $0) }
    var rlOff = refListOffset.bigEndian
    withUnsafeBytes(of: &rlOff) { map.append(contentsOf: $0) }

    // Reference list entries (12B each)
    for (idx, chunk) in postChunks.enumerated() {
        var idBE = UInt16(bitPattern: chunk.id).bigEndian
        withUnsafeBytes(of: &idBE) { map.append(contentsOf: $0) }
        var nameOff = UInt16(0xFFFF).bigEndian
        withUnsafeBytes(of: &nameOff) { map.append(contentsOf: $0) }
        var attrAndOffset = (UInt32(entryOffsets[idx]) & 0x00FF_FFFF).bigEndian
        withUnsafeBytes(of: &attrAndOffset) { map.append(contentsOf: $0) }
        var handle = UInt32(0).bigEndian
        withUnsafeBytes(of: &handle) { map.append(contentsOf: $0) }
    }

    let mapOffset = dataOffset + UInt32(dataArea.count)
    let dataLength = UInt32(dataArea.count)
    let mapLength = UInt32(map.count)

    var fork = Data()
    for field in [dataOffset, mapOffset, dataLength, mapLength] {
        var be = field.bigEndian
        withUnsafeBytes(of: &be) { fork.append(contentsOf: $0) }
    }
    fork.append(Data(count: Int(dataOffset) - 16))
    fork.append(dataArea)
    fork.append(map)
    return fork
}

/// Helper to build a PFB segment (0x80 + type + 4B LE length + payload).
private func makePFBSegment(type: UInt8, payload: Data = Data()) -> Data {
    var seg = Data([0x80, type])
    if type != 0x03 {
        let len = UInt32(payload.count)
        seg.append(UInt8(len & 0xFF))
        seg.append(UInt8((len >> 8) & 0xFF))
        seg.append(UInt8((len >> 16) & 0xFF))
        seg.append(UInt8((len >> 24) & 0xFF))
        seg.append(payload)
    }
    return seg
}

// MARK: - Pure-Swift Escaping, Validation & Parsing Tests

@Suite("LaserWriter Utility Pure-Swift Codecs & Parsers")
struct LaserWriterUtilityCodecTests {

    @Test("Safe PostScript string escaping handles delimiters, backslashes, control chars, and MacRoman")
    func postScriptStringEscaping() {
        #expect(
            LaserWriterPostScriptBuilder.escapePostScriptString("Lab (2nd Floor)\\Main")
                == "Lab \\(2nd Floor\\)\\\\Main"
        )
        #expect(
            LaserWriterPostScriptBuilder.escapePostScriptString("Line1\rLine2\nTab\tEnd")
                == "Line1\\rLine2\\nTab\\tEnd"
        )
        // MacRoman é is 0x8E -> octal \216
        #expect(
            LaserWriterPostScriptBuilder.escapePostScriptString("Café")
                == "Caf\\216"
        )
        // Verify injection attempt is neutralized inside literal string
        let evil = ") setprintername (Hacked"
        let escaped = LaserWriterPostScriptBuilder.escapePostScriptString(evil)
        #expect(escaped == "\\) setprintername \\(Hacked")
    }

    @Test("NBP 31-byte printer name validation accepts valid names and rejects invalid ones")
    func nbpPrinterNameValidation() throws {
        // Exact 31-byte name passes
        let exact31 = String(repeating: "A", count: 31)
        let bytes = try LaserWriterPostScriptBuilder.validateNBPPrinterName(exact31)
        #expect(bytes.count == 31)

        // 32-byte name fails
        let tooLong = String(repeating: "A", count: 32)
        #expect(throws: LaserWriterUtilityError.self) {
            try LaserWriterPostScriptBuilder.validateNBPPrinterName(tooLong)
        }

        // Empty / whitespace-only fails
        #expect(throws: LaserWriterUtilityError.self) {
            try LaserWriterPostScriptBuilder.validateNBPPrinterName("   ")
        }

        // Forbidden NBP delimiters & wildcards fail
        for bad in ["Lab:Printer", "Lab@Zone", "Printer=1", "Laser*", "Approx≈Name", "Bad\u{07}Bell"] {
            #expect(throws: LaserWriterUtilityError.self) {
                try LaserWriterPostScriptBuilder.validateNBPPrinterName(bad)
            }
        }
    }

    @Test("Rename and startup-page commands wrap exitserver safely")
    func adminCommandBuilders() throws {
        let startOn = String(decoding: LaserWriterPostScriptBuilder.buildSetStartupPageCommand(enabled: true), as: UTF8.self)
        #expect(startOn.contains("serverdict begin 0 exitserver"))
        #expect(startOn.contains("true setdostartpage"))

        let startOff = String(decoding: LaserWriterPostScriptBuilder.buildSetStartupPageCommand(enabled: false, password: 42), as: UTF8.self)
        #expect(startOff.contains("serverdict begin 42 exitserver"))
        #expect(startOff.contains("false setdostartpage"))

        let renameData = try LaserWriterPostScriptBuilder.buildRenamePrinterCommand(newName: "Design (IIg)", password: 7)
        let renamePS = String(decoding: renameData, as: UTF8.self)
        #expect(renamePS.contains("serverdict begin 7 exitserver"))
        #expect(renamePS.contains("(Design \\(IIg\\)) setprintername"))
    }

    @Test("Diagnostics parser extracts product, version, revision, level, pagecount, VM, startup page, and name")
    func diagnosticsParsing() {
        let rawReply = """
        @@PRODUCT:(LaserWriter Pro 630)\r\
        @@VERSION:(2010.130)\r\
        @@REVISION:2\r\
        @@LANGLEVEL:2\r\
        @@PAGECOUNT:48291\r\
        @@VMMAX:8388608\r\
        @@VMUSED:2097152\r\
        @@VMLEVEL:0\r\
        @@DOSTARTPAGE:true\r\
        @@PRINTERNAME:(Studio \\(Main\\))\r
        """
        let diag = LaserWriterPostScriptBuilder.parseDiagnosticsOutput(
            Data(rawReply.utf8),
            papStatus: "status: idle"
        )
        #expect(diag.product == "LaserWriter Pro 630")
        #expect(diag.version == "2010.130")
        #expect(diag.revision == "2")
        #expect(diag.languageLevel == 2)
        #expect(diag.pageCount == 48_291)
        #expect(diag.vmTotalBytes == 8_388_608)
        #expect(diag.vmUsedBytes == 2_097_152)
        #expect(diag.vmFreeBytes == 6_291_456)
        #expect(diag.vmSaveLevel == 0)
        #expect(diag.doStartPage == true)
        #expect(diag.printerName == "Studio (Main)")
        #expect(diag.papStatus == "status: idle")
        #expect(diag.formattedPostScriptVersion == "2010.130 (Rev 2, Level 2)")
    }

    @Test("Font list parser handles slash-prefixed, bare, duplicate, and *-terminated output")
    func fontListParsing() {
        let reply = """
        %%[ status: busy ]%%\r\
        /Times-Roman\r\
        Helvetica\r\
        /Courier\r\
        /Times-Roman\r\
        AvantGarde-Book\r\
        *\r\
        /IgnoredAfterTerminator\r
        """
        let fonts = LaserWriterPostScriptBuilder.parseFontListOutput(Data(reply.utf8))
        #expect(fonts == ["AvantGarde-Book", "Courier", "Helvetica", "Times-Roman"])
    }

    @Test("Executive output parser separates stdout from PostScript error framing")
    func executiveOutputParsing() {
        let reply = """
        (LaserWriter 16/600 PS)\r\
        1247\r\
        %%[ Error: undefined; OffendingCommand: bogusop ]%%\r\
        %%[ Flushing: rest of job (to end-of-file) will be ignored ]%%\r
        """
        let exec = LaserWriterPostScriptBuilder.parseExecutiveOutput(Data(reply.utf8))
        #expect(exec.stdout == "(LaserWriter 16/600 PS)\n1247")
        #expect(exec.stderr.contains("Error: undefined"))
        #expect(exec.hasPostScriptError == true)
    }

    @Test("PFB converter unpacks ASCII + Binary segments into 64-col hex PFA and extracts /FontName")
    func pfbToAsciiConversion() throws {
        let headerASCII = "%!PS-AdobeFont-1.0: Garamond-Retro 001.000\r/FontName /Garamond-Retro def\rcurrentfile eexec\r"
        let binaryBytes = Data((0..<40).map { UInt8($0 & 0xFF) }) // 40 bytes -> 80 hex chars (64 + 16)
        let trailerASCII = "0000000000000000\rcleartomark\r"

        var pfb = Data()
        pfb.append(makePFBSegment(type: 0x01, payload: Data(headerASCII.utf8)))
        pfb.append(makePFBSegment(type: 0x02, payload: binaryBytes))
        pfb.append(makePFBSegment(type: 0x01, payload: Data(trailerASCII.utf8)))
        pfb.append(makePFBSegment(type: 0x03))

        let converted = try PostScriptFontConverter.convert(data: pfb, filename: "Garamond.pfb")
        #expect(converted.sourceFormat == .pfb)
        #expect(converted.fontName == "Garamond-Retro")

        let text = String(decoding: converted.postScriptData, as: UTF8.self)
        #expect(text.contains("/FontName /Garamond-Retro def\n"))
        #expect(text.contains("000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F\n"))
        #expect(text.contains("2021222324252627\n"))
        #expect(text.contains("cleartomark\n"))
    }

    @Test("PFB converter rejects truncated or corrupted segments")
    func pfbMalformedRejection() {
        // Claims 100 bytes but only provides 4
        var truncated = Data([0x80, 0x02, 100, 0, 0, 0])
        truncated.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF])
        #expect(throws: PostScriptFontError.self) {
            try PostScriptFontConverter.convertPFB(truncated)
        }
    }

    @Test("An LWFN font that names its data fork again and again is refused")
    func lwfnRepeatedDataFork() throws {
        func font(_ count: Int16) -> Data {
            MacBinary.encode(ClassicMacFile(
                filename: "Font", fileType: Utilities.FourCharCode(0x4C57_464E), creator: Utilities.FourCharCode(0x4153_5046),
                dataFork: Data("%!PS-AdobeFont-1.0: X\r".utf8) + Data(repeating: 0x25, count: 100_000),
                resourceFork: makeTestResourceFork(postChunks: (0..<count).map { (id: 501 + $0, typeByte: 4, payload: Data()) })
            ), version: .v2)
        }
        #expect(try PostScriptFontConverter.convert(data: font(1), filename: "Font.bin").postScriptData.count > 100_000)
        #expect(throws: PostScriptFontError.self) {
            try PostScriptFontConverter.convert(data: font(50), filename: "Font.bin")
        }
    }

    @Test("Classic Mac LWFN 'POST' resource fork unpacker handles comment, ASCII, multi-chunk Binary, and EOF")
    func lwfnResourceForkUnpacking() throws {
        let rsrc = makeTestResourceFork(postChunks: [
            (id: 501, typeByte: 0, payload: Data("Comment ignored".utf8)),
            (id: 502, typeByte: 1, payload: Data("%!PS-AdobeFont-1.0: ChicagoPS 1.0\r/FontName /ChicagoPS def\rcurrentfile eexec\r".utf8)),
            (id: 503, typeByte: 2, payload: Data([0xAA, 0xBB, 0xCC, 0xDD])),
            (id: 504, typeByte: 2, payload: Data([0x11, 0x22, 0x33, 0x44])),
            (id: 505, typeByte: 1, payload: Data("cleartomark\r".utf8)),
            (id: 506, typeByte: 5, payload: Data()),
            (id: 507, typeByte: 1, payload: Data("TRAILING_IGNORED\r".utf8)),
        ])

        // 1. Direct raw resource fork
        let rawConverted = try PostScriptFontConverter.convert(data: rsrc)
        #expect(rawConverted.sourceFormat == .lwfnResourceFork)
        #expect(rawConverted.fontName == "ChicagoPS")
        let psText = String(decoding: rawConverted.postScriptData, as: UTF8.self)
        #expect(psText.contains("AABBCCDD11223344\n"))
        #expect(psText.contains("cleartomark\n"))
        #expect(!psText.contains("TRAILING_IGNORED"))
        #expect(!psText.contains("Comment ignored"))

        // 2. Wrapped inside MacBinary II container
        let macFile = ClassicMacFile(
            filename: "ChicaPS",
            fileType: Utilities.FourCharCode(0x4C57_464E), // 'LWFN'
            creator: Utilities.FourCharCode(0x4153_5046),  // 'ASPF'
            dataFork: Data(),
            resourceFork: rsrc
        )
        let macBinData = MacBinary.encode(macFile, version: .v2)
        let mbConverted = try PostScriptFontConverter.convert(data: macBinData, filename: "ChicaPS.bin")
        #expect(mbConverted.sourceFormat == .lwfnMacBinary)
        #expect(mbConverted.fontName == "ChicagoPS")
        #expect(mbConverted.postScriptData == rawConverted.postScriptData)

        // 3. Wrapped inside AppleDouble sidecar (`._ChicaPS`)
        let appleDoubleData = AppleDouble.build(finderInfo: Data(count: 32), resourceFork: rsrc)
        let adConverted = try PostScriptFontConverter.convert(data: appleDoubleData, filename: "._ChicaPS")
        #expect(adConverted.sourceFormat == .lwfnAppleDouble)
        #expect(adConverted.fontName == "ChicagoPS")

        // 4. RAM and Disk exitserver wrapping
        let ramWrapped = String(decoding: try PostScriptFontConverter.wrapForDownload(rawConverted, destination: .ram), as: UTF8.self)
        #expect(ramWrapped.contains("serverdict begin 0 exitserver"))
        #expect(ramWrapped.contains("@@FONT_LOADED:"))

        let diskWrapped = String(decoding: try PostScriptFontConverter.wrapForDownload(rawConverted, destination: .disk), as: UTF8.self)
        #expect(diskWrapped.contains("%disk0%fonts/ChicagoPS"))
        #expect(diskWrapped.contains("@@FONT_SAVED_DISK:"))
        // Verify PostScript `currentfile readline` ordering: `loop` -> font payload -> sentinel -> `closefile` -> status.
        let loopRange = try #require(diskWrapped.range(of: "} loop"))
        let fontRange = try #require(diskWrapped.range(of: "/FontName /ChicagoPS def"))
        let sentinelRange = try #require(diskWrapped.range(of: "\n%AfterTalkEndFontData"))
        let closeRange = try #require(diskWrapped.range(of: "aftDiskTarget closefile"))
        let statusRange = try #require(diskWrapped.range(of: "@@FONT_SAVED_DISK:"))
        #expect(loopRange.upperBound < fontRange.lowerBound)
        #expect(fontRange.upperBound < sentinelRange.lowerBound)
        #expect(sentinelRange.upperBound < closeRange.lowerBound)
        #expect(closeRange.upperBound < statusRange.lowerBound)
    }
}

// MARK: - End-to-End Bidirectional PAP Loopback Tests

@Suite("LaserWriter Utility Bidirectional PAP Loopback")
struct LaserWriterUtilityLoopbackTests {

    @Test("Full LaserWriter Utility session over AppleTalk PAP: info, fonts, startup-page, rename, font download, exec")
    func fullUtilityLoopbackOverPAP() async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }

        let fastTiming = PAPTiming(
            // The limits are long, because a busy Mac runner can stand still for 45 s.
            openConnRetryInterval: .seconds(2),
            printerBusyRetryInterval: .milliseconds(100),
            arbitrationDuration: .milliseconds(20),
            sendDataRetryInterval: .milliseconds(300),
            tickleInterval: .seconds(5),
            connectionTimeout: .seconds(120),
            statusTimeout: .seconds(60),
            statusRetryInterval: .milliseconds(200),
            closeTimeout: .milliseconds(150)
        )

        let serverNode = AppleTalkNode(
            device: hub.attach(),
            mac: [0x02, 0x00, 0x5E, 0x00, 0x10, 0x01]
        )
        let clientNode = AppleTalkNode(
            device: hub.attach(),
            mac: [0x02, 0x00, 0x5E, 0x00, 0x10, 0x02]
        )

        _ = try await serverNode.start()
        _ = try await clientNode.start()
        defer {
            serverNode.close()
            clientNode.close()
        }

        let customProfile = PostScriptPrinterProfile(
            product: "LaserWriter IIg",
            version: "2010.113",
            revision: "1",
            languageLevel: 2,
            freeVM: 6_291_456,
            fonts: ["Courier", "Helvetica", "Symbol", "Times-Roman"],
            pageCount: 9_876,
            vmTotalBytes: 8_388_608,
            doStartPage: true
        )
        let serverConfig = PAPServerConfiguration(
            printerName: "Lab LaserWriter IIg",
            printerType: .laserWriter,
            timing: fastTiming,
            printerProfile: customProfile
        )
        let papServer = PAPServer(node: serverNode, configuration: serverConfig)
        let sls = try await papServer.start()
        defer { Task { await papServer.stop() } }

        let client = PAPClient(node: clientNode, timing: fastTiming)
        let utility = LaserWriterUtility(client: client, sls: sls)

        // 1. Diagnostics query
        let diag = try await utility.queryDiagnostics()
        #expect(diag.product == "LaserWriter IIg")
        #expect(diag.version == "2010.113")
        #expect(diag.revision == "1")
        #expect(diag.languageLevel == 2)
        #expect(diag.pageCount == 9_876)
        #expect(diag.vmTotalBytes == 8_388_608)
        #expect(diag.vmFreeBytes == 6_291_456)
        #expect(diag.doStartPage == true)
        #expect(diag.printerName == "Lab LaserWriter IIg")
        #expect(diag.papStatus == "status: idle")

        // 2. Installed fonts list
        let initialFonts = try await utility.listFonts()
        #expect(initialFonts == ["Courier", "Helvetica", "Symbol", "Times-Roman"])

        // 3. Toggle startup page off & verify
        let confirmedOff = try await utility.setStartupPage(enabled: false)
        #expect(confirmedOff == false)
        let queriedStartPage = try await utility.queryStartupPage()
        #expect(queriedStartPage == false)

        // 4. Rename printer & verify diagnostics reflects new name
        try await utility.renamePrinter(to: "PrintShop IIg")
        let afterRename = try await utility.queryDiagnostics()
        #expect(afterRename.printerName == "PrintShop IIg")

        // 5. Download a Type 1 PFA font to RAM (with progress callback) & a second font to Disk
        let pfa = """
        %!PS-AdobeFont-1.0: Charcoal-Display 001.000
        /FontName /Charcoal-Display def
        currentfile eexec
        AABBCCDD
        cleartomark
        """
        let converted = try PostScriptFontConverter.convert(data: Data(pfa.utf8), filename: "Charcoal.pfa")
        final class ProgressBox: @unchecked Sendable {
            private let lock = NSLock()
            var lastSent = 0
            var total = 0
            func record(_ s: Int, _ t: Int) {
                lock.withLock {
                    lastSent = s
                    total = t
                }
            }
        }
        let progressBox = ProgressBox()
        let dlResult = try await utility.downloadFont(
            converted,
            destination: .ram,
            progress: { sent, total in progressBox.record(sent, total) }
        )
        #expect(!dlResult.hasPostScriptError)
        #expect(progressBox.total > 0)
        #expect(progressBox.lastSent == progressBox.total)

        let diskPFA = """
        %!PS-AdobeFont-1.0: Geneva-Disk 001.000
        /FontName /Geneva-Disk def
        currentfile eexec
        11223344
        cleartomark
        """
        let diskFont = try PostScriptFontConverter.convert(data: Data(diskPFA.utf8), filename: "GenevaDisk.pfa")
        let diskResult = try await utility.downloadFont(diskFont, destination: .disk)
        #expect(!diskResult.hasPostScriptError)
        #expect(diskResult.stdout.contains("@@FONT_SAVED_DISK:"))

        let fontsAfterDL = try await utility.listFonts()
        #expect(fontsAfterDL.contains("Charcoal-Display"))
        #expect(fontsAfterDL.contains("Geneva-Disk"))

        // 6. Execute interactive PostScript console snippets (valid & error)
        let calcExec = try await utility.execute("6 7 mul == statusdict begin pagecount == end")
        #expect(!calcExec.hasPostScriptError)
        #expect(calcExec.stdout == "42\n9876")

        let errExec = try await utility.execute("nonexistentoperator ==")
        #expect(errExec.hasPostScriptError)
        #expect(errExec.stderr.contains("Error: undefined"))
    }
}

// MARK: - PostScript Syntax Highlighter Tests

@Suite("PostScript Syntax Highlighter")
struct PostScriptSyntaxHighlighterTests {

    private func tokenText(_ tok: PostScriptHighlightToken, in source: String) -> String {
        let bytes = Array(source.utf8)
        return String(decoding: bytes[tok.utf8Range], as: UTF8.self)
    }

    private func assertContiguousCoverage(_ tokens: [PostScriptHighlightToken], for source: String) {
        let totalBytes = source.utf8.count
        if totalBytes == 0 {
            #expect(tokens.isEmpty)
            return
        }
        #expect(tokens.first?.utf8Range.lowerBound == 0)
        #expect(tokens.last?.utf8Range.upperBound == totalBytes)
        for idx in 1..<tokens.count {
            #expect(tokens[idx - 1].utf8Range.upperBound == tokens[idx].utf8Range.lowerBound)
        }
    }

    @Test("Tokenizes comments, DSC comments, and PostScript error diagnostics")
    func commentsAndErrorDiagnostics() {
        let source = """
        %!PS-Adobe-2.0
        % Regular comment with Café
        %%[ Error: undefined; OffendingCommand: bogus ]%%
        """
        let tokens = PostScriptSyntaxHighlighter.tokenize(source)
        assertContiguousCoverage(tokens, for: source)

        let comments = tokens.filter { $0.kind == .comment }.map { tokenText($0, in: source) }
        let errors = tokens.filter { $0.kind == .errorDiagnostic }.map { tokenText($0, in: source) }

        #expect(comments == ["%!PS-Adobe-2.0", "% Regular comment with Café"])
        #expect(errors == ["%%[ Error: undefined; OffendingCommand: bogus ]%%"])
    }

    @Test("Tokenizes nested parenthesized strings, escapes, hex strings, and ASCII85 strings")
    func stringLiterals() {
        let source = "(Hello (nested \\(escaped\\)) world) <48656C6C6F> <~87cURD]j~>"
        let tokens = PostScriptSyntaxHighlighter.tokenize(source)
        assertContiguousCoverage(tokens, for: source)

        let strings = tokens.filter { $0.kind == .string }.map { tokenText($0, in: source) }
        #expect(strings == [
            "(Hello (nested \\(escaped\\)) world)",
            "<48656C6C6F>",
            "<~87cURD]j~>",
        ])
    }

    @Test("Tokenizes literal names, numbers, radix integers, operators, and structural delimiters")
    func namesNumbersOperatorsDelimiters() {
        let source = """
        statusdict begin
          /Helvetica-Bold findfont 12.5 scalefont setfont
          -3.14 16#FF 2#1010 1.5e-2
          << /PageSize [612 792] >> setpagedevice
          /product where { pop product == } ifelse
          //systemdict customIdent 16#ZZ
        end flush
        """
        let tokens = PostScriptSyntaxHighlighter.tokenize(source)
        assertContiguousCoverage(tokens, for: source)

        let names = tokens.filter { $0.kind == .name }.map { tokenText($0, in: source) }
        #expect(names == ["/Helvetica-Bold", "/PageSize", "/product", "//systemdict"])

        let numbers = tokens.filter { $0.kind == .number }.map { tokenText($0, in: source) }
        #expect(numbers == ["12.5", "-3.14", "16#FF", "2#1010", "1.5e-2", "612", "792"])

        let operators = tokens.filter { $0.kind == .operator }.map { tokenText($0, in: source) }
        #expect(operators.contains("statusdict"))
        #expect(operators.contains("begin"))
        #expect(operators.contains("findfont"))
        #expect(operators.contains("scalefont"))
        #expect(operators.contains("setfont"))
        #expect(operators.contains("setpagedevice"))
        #expect(operators.contains("where"))
        #expect(operators.contains("pop"))
        #expect(operators.contains("product"))
        #expect(operators.contains("=="))
        #expect(operators.contains("ifelse"))
        #expect(operators.contains("end"))
        #expect(operators.contains("flush"))

        let delimiters = tokens.filter { $0.kind == .delimiter }.map { tokenText($0, in: source) }
        #expect(delimiters == ["<<", "[", "]", ">>", "{", "}"])

        // Invalid radix number `16#ZZ` and user identifier `customIdent` stay plain
        let plains = tokens.filter { $0.kind == .plain }.map { tokenText($0, in: source) }.joined()
        #expect(plains.contains("customIdent"))
        #expect(plains.contains("16#ZZ"))
    }
}
