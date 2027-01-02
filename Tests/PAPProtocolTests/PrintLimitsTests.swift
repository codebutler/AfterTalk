// PrintLimitsTests.swift
// PAPProtocolTests
//
// Regression tests for hostile numbers, oversize jobs, unsupported formats and external tools.

import Foundation
import TestSupport
import Testing
import AppleTalkCore
@testable import PAPProtocol
import Utilities

@Suite("Print Limits")
struct PrintLimitsTests {

    // MARK: - PostScript

    @Test("A huge %%Pages value cannot overflow the page counter")
    func declaredPages() {
        let metadata = PostScriptMetadata.parse(Data("%!PS-Adobe-2.0\r%%Pages: 9223372036854775807\r%%EndComments\r".utf8))
        #expect(metadata.pages == 100_000)
        var state = VirtualLaserWriterState()
        state.recordPrintedPages(.max)
        state.recordPrintedPages(.max)
        #expect(state.pageCount == .max)
    }

    @Test("A job of nothing but line ends is read without a list of its lines", .timeLimit(.minutes(5)))
    func manyLines() async {
        await onOwnThreads {
            let job = Data("%!PS-Adobe-2.0\r\n%%Title: (Report)\n".utf8) + Data(repeating: 0x0A, count: 8_000_000)
                + Data("%%Page: 1 1\r%%+ more\r%%Page: 2 2\n%%Trailer\n%%Pages: 2".utf8)
            let metadata = PostScriptMetadata.parse(job)
            #expect(metadata.title == "Report")
            #expect(metadata.pages == 2)
            #expect(!metadata.isQueryJob)
        }
    }

    @Test("idiv reports PostScript errors instead of trapping", arguments: [
        ("7 2 idiv =", "3"), ("-7 2 idiv =", "-3"), ("1 0 idiv =", "undefinedresult"),
        ("1e300 1 idiv =", "rangecheck"), ("-9223372036854775808 -1 idiv =", "undefinedresult"),
    ])
    func integerDivision(program: String, expected: String) {
        var state = VirtualLaserWriterState()
        let reply = state.handleUtilityPayload(Data(program.utf8))
        #expect(String(decoding: reply, as: UTF8.self).contains(expected))
    }

    @Test("An unmatched parenthesis is a syntax error, not an endless loop", .timeLimit(.minutes(1)), arguments: [
        "Smith :) print", "1 ) =\r", ")", "(a) ) ) print",
    ])
    func unmatchedParenthesis(program: String) {
        var state = VirtualLaserWriterState()
        let reply = state.handleUtilityPayload(Data(program.utf8))
        #expect(String(decoding: reply, as: UTF8.self).contains(program.hasPrefix("Smith") ? "undefined" : "syntaxerror"))
    }

    @Test("A console program cannot fill the memory", .timeLimit(.minutes(1)))
    func consoleLimits() {
        func reply(_ program: String) -> String {
            var state = VirtualLaserWriterState()
            return String(decoding: state.handleUtilityPayload(Data(program.utf8)), as: UTF8.self)
        }
        #expect(reply(String(repeating: "1 ", count: 501) + "pstack").contains("stackoverflow"))
        let flood = reply(String(repeating: "1 ", count: 400) + String(repeating: "pstack ", count: 5_000))
        #expect(flood.contains("limitcheck"))
        #expect(flood.utf8.count < 300_000)
        // Windows and Unix line ends separate words like a CR does.
        #expect(reply("3\r\n4\r\nadd =\r\n").contains("7"))
    }

    // MARK: - Output names

    @Test("A long title in a script with long encodings gives a valid file name")
    func longTitle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AfterTalkPrintNames-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}" // one character, 25 bytes
        let url = try PrintOutputBackend.process(
            data: Data("%!PS".utf8), title: String(repeating: family, count: 64), receivedAt: Date(),
            mode: .saveRaw(directory: directory), printerType: .laserWriter
        ).outputURL
        #expect(try #require(url).lastPathComponent.utf8.count <= 255)
    }

    @Test("Jobs with one title finishing in the same second all keep their own file", arguments: [
        ClassicPrinterType.laserWriter, .imageWriterII,
    ])
    func sameTitleSameSecond(printer: ClassicPrinterType) async throws {
        try await onOwnThreads {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AfterTalkPrintNames-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let now = Date()
            for mode in [PrintOutputMode.saveRaw(directory: directory), .savePDF(directory: directory), .savePNG(directory: directory)] {
                try? FileManager.default.removeItem(at: directory)
                let urls = try await withThrowingTaskGroup(of: URL?.self) { group in
                    for job in 0..<20 {
                        group.addTask {
                            try await PrintOutputBackend.processAsync(
                                data: Data((printer == .laserWriter ? "%!PS job \(job)" : "job \(job)\r").utf8),
                                title: "Memo", receivedAt: now, mode: mode, printerType: printer
                            ).outputURL
                        }
                    }
                    return try await group.reduce(into: [URL?]()) { $0.append($1) }.compactMap { $0 }
                }
                #expect(Set(urls.map(\.path)).count == 20)
                let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                #expect(files.count == 20, "\(mode)")
                let contents = try files.map { try Data(contentsOf: $0) }
                #expect(contents.allSatisfy { !$0.isEmpty })
                if case .saveRaw = mode { #expect(Set(contents).count == 20) }
            }
        }
    }

    // MARK: - Raster decoders

    @Test("Decoders stop at the page limit")
    func pageLimit() {
        let limits = RasterJobLimits(maxPages: 3, maxTotalPixels: .max)
        var pages = 0
        let imageWriter = ImageWriterDecoder().decode(
            Data(String(repeating: "x\u{0C}", count: 10).utf8), limits: limits
        ) { _ in pages += 1 }
        #expect(pages == 3)
        #expect(imageWriter.isTruncated)

        pages = 0
        let deskWriter = PCL3Decoder().decode(
            Data(String(repeating: "x\u{0C}", count: 10).utf8), limits: limits
        ) { _ in pages += 1 }
        #expect(pages == 3)
        #expect(deskWriter.isTruncated)
    }

    @Test("A single page larger than the per-page cap is refused, even as the first page")
    func perPageCap() {
        // maxPixelsPerPage bounds one page's RGBA buffer, applied even to the first page (which the
        // job-wide total always accepts). A 100-px page fits; a 101-px one does not.
        var budget = RasterJobBudget(limits: RasterJobLimits(maxPages: 10, maxTotalPixels: .max, maxPixelsPerPage: 100))
        let atCap = budget.reservePage(width: 10, height: 10)    // 100 px, exactly the cap
        let overCap = budget.reservePage(width: 11, height: 10)  // 110 px, over the cap
        #expect(atCap)
        #expect(!overCap)
        #expect(budget.isExhausted)

        // A first page alone, over the cap, is refused rather than allocated.
        var firstPageBudget = RasterJobBudget(limits: RasterJobLimits(maxPages: 10, maxTotalPixels: .max, maxPixelsPerPage: 100))
        let firstOverCap = firstPageBudget.reservePage(width: 1_000, height: 1_000)
        #expect(!firstOverCap)
    }

    @Test("Repeat commands of a few bytes take no more time than what they print", .timeLimit(.minutes(5)), arguments: [
        "\u{1B}V9999\u{0}", "\u{1B}U9999\u{0}\u{0}\u{0}", "\u{1B}V9999\u{FF}",
    ])
    func repeatedColumns(command: String) async {
        await onOwnThreads {
            let bytes = Data(command.unicodeScalars.map { UInt8($0.value) })
            let job = Data("\u{1B}n".utf8) + Data(Array(repeating: bytes, count: 200_000).joined())
            let decoder = ImageWriterDecoder(options: .init(model: .imageWriterLQ))
            #expect(decoder.decode(job).pages.count <= 1)
            // One repeat command prints the same as its columns one by one.
            let repeated = decoder.decode(Data("\u{1B}V0300\u{81}\r\n".unicodeScalars.map { UInt8($0.value) })).pages
            let single = decoder.decode(Data("\u{1B}G0300".utf8) + Data(repeating: 0x81, count: 300) + Data("\r\n".utf8)).pages
            #expect(repeated.map(\.rgba) == single.map(\.rgba))
            #expect(repeated.first?.hasInk == true)
        }
    }

    @Test("A PCL 3 job can't ask for more than the printers' 600 dpi")
    func resolution() {
        let page = PCL3Decoder().decode(Data("\u{1B}*t1200Rx".utf8)).pages.first
        #expect(page.map { $0.dpiX <= 600 } == true)
    }

    @Test("Text with very many pages is refused", arguments: [
        String(repeating: "\u{0C}", count: 2_000), String(repeating: "\n", count: 100_000), String(repeating: "x\n", count: 60_000),
    ])
    func textPages(text: String) throws {
        #expect(throws: PrintBackendError.self) { try PrintOutputBackend.wrapPlainTextAsPostScript(text) }
        let most = try PrintOutputBackend.wrapPlainTextAsPostScript(String(repeating: "\u{0C}x", count: 999))
        #expect(PostScriptMetadata.parse(most).pages == 1_000)
        #expect(throws: PrintBackendError.self) {
            try PrintOutputBackend.wrapPlainTextAsPostScript(String(repeating: "\u{0C}x", count: 1_000))
        }
    }

    @Test("A file name has no control characters from the title")
    func controlCharacters() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AfterTalkPrintNames-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        func name(_ title: String) throws -> String {
            try #require(PrintOutputBackend.process(
                data: Data("%!PS".utf8), title: title, mode: .saveRaw(directory: directory), printerType: .laserWriter
            ).outputURL).lastPathComponent
        }
        #expect(try name("Me\u{1B}]0;x\u{7}mo\u{202E}").hasPrefix("Me]0;xmo-2"))
        #expect(try name("\u{1B}\u{7}").hasPrefix("Print Job-2"))
        #expect(try name("Caf\u{E9} \u{65E5}\u{672C}").hasPrefix("Caf\u{E9} \u{65E5}\u{672C}-2"))
    }

    @Test("Dithering keeps the brightness, in gray and in color", arguments: [true, false])
    func dithering(color: Bool) {
        var page = RasterPage(width: 64, height: 64, dpiX: 72, dpiY: 72)
        for index in page.rgba.indices where index % 4 != 3 { page.rgba[index] = 64 }
        let dithered = page.dithered(color: color)
        #expect(dithered.hasInk)
        #expect(dithered.rgba.allSatisfy { $0 == 0 || $0 == 255 })
        for channel in 0..<3 {
            let sum = stride(from: channel, to: dithered.rgba.count, by: 4).reduce(0) { $0 + Int(dithered.rgba[$1]) }
            #expect(abs(sum / (64 * 64) - 64) < 4)
        }
    }

    @Test("A job of font queries gets a limited answer")
    func fontQueries() {
        let query = "%%?BeginFontListQuery\r%%?EndFontListQuery: *\r"
        let one = PostScriptQueryResponder().respond(to: Data(("%!PS-Adobe-3.0 Query\r" + query).utf8)).count
        #expect(one > 0)
        let many = PostScriptQueryResponder().respond(to: Data(("%!PS-Adobe-3.0 Query\r" + String(repeating: query, count: 20_000)).utf8)).count
        #expect(many <= 1 << 20)
    }

    @Test("A PostScript job can't use all memory or reach other temporary files", .timeLimit(.minutes(2)), .enabled(if: SubprocessRunner.findExecutable("gs") != nil))
    func ghostscriptLimits() throws {
        let folder = try PrintToolRunner.makePrivateTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let victim = FileManager.default.temporaryDirectory.appendingPathComponent("AfterTalk-victim-\(UUID().uuidString).txt")
        try Data("mine".utf8).write(to: victim)
        defer { try? FileManager.default.removeItem(at: victim) }
        func run(_ program: String) throws -> SubprocessRunner.Result {
            let input = folder.appendingPathComponent("job.ps")
            try Data("%!PS\n\(program)\n".utf8).write(to: input)
            return try #require(PrintToolRunner.runGhostscript(arguments: ["-sDEVICE=pdfwrite", "-sOutputFile=\(folder.path)/out.pdf", input.path]))
        }
        #expect(try run("72 72 moveto showpage").succeeded)
        // Temporary files count as output.
        let writer = folder.appendingPathComponent("writer.ps")
        try Data("%!PS\nnull (w) .tempfile exch pop { dup 65535 string writestring } loop\n".utf8).write(to: writer)
        let filled = PrintToolRunner.runGhostscript(
            arguments: ["-sDEVICE=nullpage", writer.path], limits: .init(timeout: 60, maxOutputBytes: 20 << 20)
        )
        #expect(filled?.succeeded == false)
        #expect(filled?.stopReason == .outputTooLarge)
        let theft = try run("(\(victim.path)) (r) file 100 string readstring pop print (\(victim.path)) deletefile")
        #expect(!theft.succeeded)
        #expect(!String(decoding: theft.stdout, as: UTF8.self).contains("mine"))
        #expect(try Data(contentsOf: victim) == Data("mine".utf8))
        #expect(try !run("/a [] def { /a [ a 60000 array 60000 array 60000 array ] def } loop").succeeded)
    }

    @Test("A page budget refuses pages beyond its pixel limit")
    func pixelBudget() {
        var budget = RasterJobBudget(limits: RasterJobLimits(maxPages: 100, maxTotalPixels: 250))
        let reserved = (0..<3).map { _ in budget.reservePage(width: 10, height: 10) }
        #expect(reserved == [true, true, false])
        #expect(budget.isExhausted)
    }

    @Test("A job that draws far more than its pages hold is ended")
    func drawingWork() {
        var budget = RasterJobBudget(limits: RasterJobLimits(maxPages: 100, maxTotalPixels: .max))
        let isReserved = budget.reservePage(width: 1_000, height: 1_000)
        #expect(isReserved)
        // Ten passes over the page are fine.
        for _ in 0..<10 { _ = budget.chargeWork(1_000_000) }
        #expect(!budget.isExhausted)
        for _ in 0..<60 { _ = budget.chargeWork(1_000_000) }
        #expect(budget.isExhausted)
        let isAccepted = budget.chargeWork(1)
        #expect(!isAccepted)
    }

    @Test("Text ends its lines with CR, and long text goes on on the next page")
    func macText() {
        let decoder = StyleWriterDecoder()
        let one = decoder.decode(Data("one\rtwo\rthree".utf8)).pages
        let same = decoder.decode(Data("one\ntwo\nthree".utf8)).pages
        #expect(one.count == 1 && one[0].rgba == same[0].rgba)
        let crlf = decoder.decode(Data("one\r\ntwo\r\nthree".utf8)).pages
        #expect(crlf.count == 1 && crlf[0].rgba == one[0].rgba)
        // A blank first page is left out, and what follows it is printed.
        let late = decoder.decode(Data((String(repeating: "\r", count: 200) + "Hi").utf8)).pages
        #expect(late.count == 1 && late[0].rgba.contains { $0 < 128 })
        // One paragraph without any line end.
        #expect(decoder.decode(Data(String(repeating: "word ", count: 4_000).utf8)).pages.count > 1)
    }

    @Test("PCL3 data that contains a QuickDraw tag by chance is still PCL3")
    func tagInsidePCL3() {
        var job = VintagePrinterEncoder.encodeTextForDeskWriter(String(repeating: "Hello ", count: 50))
        job.append(contentsOf: Array("\u{1B}*b4WText".utf8))
        #expect(StyleWriterDecoder().decode(job).detectedFormat == .pcl3Raster)
    }

    // MARK: - Document formats

    @Test("Binary files are refused instead of printed as text", arguments: [
        ("a.pdf", ClassicPrinterType.imageWriterII, Array("%PDF-1.4\n".utf8)),
        ("a.png", .laserWriter, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 1]),
        ("a.bin", .laserWriter, [0, 1, 2, 3, 0, 0xFF, 0xFE, 0]),
    ])
    func binaryInput(name: String, printer: ClassicPrinterType, bytes: [UInt8]) throws {
        let folder = try PrintToolRunner.makePrivateTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(name)
        try Data(bytes).write(to: file)
        #expect(throws: PrintBackendError.self) { try PrintOutputBackend.prepareJob(from: file, for: printer) }
    }

    @Test("A printer without a driver is refused with the reason")
    func noDriver() throws {
        try PrinterDrivers.$registered.withValue([PAPPrinterDriver()]) {
            let error = try #require(throws: PrintBackendError.self) { try PrinterDrivers.driver(for: .styleWriter) }
            #expect(error == .printerNotSupported(.styleWriter))
            #expect(error.description.contains("Color StyleWriter"))
        }
    }

    @Test("Text files still print on every printer", arguments: [ClassicPrinterType.laserWriter, .imageWriterII, .deskWriter])
    func textInput(printer: ClassicPrinterType) throws {
        let folder = try PrintToolRunner.makePrivateTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("note.txt")
        try Data("Caf\u{E9}\tmenu\r\n".utf8).write(to: file)
        #expect(try !PrintOutputBackend.prepareJob(from: file, for: printer).isEmpty)
    }

    // MARK: - LPR

    @Test("A control file cannot ask for thousands of prints")
    func lprDirectiveLimit() {
        func actions(copies: Int) -> [LPRSessionAction] {
            let control = Data(("Hmac\nPann\n" + String(repeating: "ldfA001mac\n", count: copies)).utf8)
            var session = LPRSessionStateMachine()
            _ = session.feed(Data([0x02] + Array("lp\n".utf8)))
            return session.feed(Data([0x02] + Array("\(control.count) cfA001mac\n".utf8)) + control + Data([0]))
        }
        #expect(!actions(copies: 1_000).contains(.sendNak))
        #expect(actions(copies: 1_001).suffix(2) == [.sendNak, .closeConnection])
    }

    @Test("The LPR size limit covers all files of a connection")
    func lprConnectionLimit() {
        var session = LPRSessionStateMachine(maxDataFileBytes: 100)
        _ = session.feed(Data([0x02] + Array("lp\n".utf8)))
        func sendFile(_ size: Int) -> [LPRSessionAction] {
            session.feed(Data([0x03] + Array("\(size) dfA001mac\n".utf8)) + Data(count: size + 1))
        }
        #expect(!sendFile(60).contains(.sendNak))
        #expect(sendFile(60).contains(.sendNak))
    }

    // MARK: - GrayShare

    @Test("A GrayShare client without the password cannot commit a job")
    func grayShareAuthentication() throws {
        var handler = GrayShareSessionHandler(
            configuration: GrayShareServerConfiguration(printerName: "StyleWriter", password: "secret"),
            sourceAddress: AppleTalkAddress(network: 1, node: 2, socket: 130)
        )
        func send(_ opcode: GrayShareOpcode, _ payload: [UInt8]) throws -> GrayShareSessionHandler.DispatchResult {
            var message = GrayShareRequestHeader(opcode: opcode.rawValue, txID: 1, payloadLength: UInt32(payload.count)).encode()
            message.append(contentsOf: payload)
            let result = handler.handleMessage(message)
            return try #require(result)
        }
        _ = try send(.openRequest, [])
        // The session token from the open reply doubles as a spool token.
        let commit = try send(.commitJobRequest, [0x47, 0x53, 0, 1, 0, 0])
        #expect(commit.committedJob == nil)
        #expect(GrayShareReplyHeader.decode(commit.replyFrame)?.errorCode == GrayShareErrorCode.badPassword)
    }

    @Test("A computer that guesses GrayShare passwords is locked out, and others are not")
    func grayShareWrongPasswords() throws {
        let throttle = LoginThrottle()
        /// The server's answer to one password, in a new session of the computer with this node number.
        func answer(node: UInt8, socket: UInt8, password: String) throws -> Int16? {
            var handler = GrayShareSessionHandler(
                configuration: GrayShareServerConfiguration(printerName: "StyleWriter", password: "secret"),
                sourceAddress: AppleTalkAddress(network: 1, node: node, socket: socket),
                loginThrottle: throttle
            )
            func send(_ opcode: GrayShareOpcode, _ payload: Data) -> GrayShareSessionHandler.DispatchResult? {
                handler.handleMessage(
                    GrayShareRequestHeader(opcode: opcode, txID: 1, payloadLength: UInt32(payload.count)).encode() + payload
                )
            }
            _ = try #require(send(.openRequest, Data()))
            let token = Data([0x47, 0x53, 0, 1])
            let scrambled = GraySharePasswordCipher.transform(encodePascalStr32(password), seed: 0x4753_0001)
            let reply = try #require(send(.authenticateRequest, token + encodePascalStr32("Mac") + scrambled))
            return GrayShareReplyHeader.decode(reply.replyFrame)?.errorCode
        }
        #expect(try answer(node: 2, socket: 130, password: "Secret") == GrayShareErrorCode.noError)
        for socket in 0..<UInt8(LoginThrottle.maxFailuresPerClient) {
            #expect(try answer(node: 2, socket: 131 + socket, password: "wrong") == GrayShareErrorCode.badPassword)
        }
        #expect(try answer(node: 2, socket: 150, password: "secret") == GrayShareErrorCode.badPassword)
        #expect(try answer(node: 3, socket: 150, password: "secret") == GrayShareErrorCode.noError)
    }

    @Test("A GrayShare client that writes more than the spool limit loses its session")
    func grayShareSpoolLimit() throws {
        var handler = GrayShareSessionHandler(
            configuration: GrayShareServerConfiguration(printerName: "StyleWriter", maxSpoolBytes: 1_000)
        )
        func send(_ opcode: GrayShareOpcode, _ payload: Data) -> GrayShareSessionHandler.DispatchResult? {
            handler.handleMessage(
                GrayShareRequestHeader(opcode: opcode, txID: 1, payloadLength: UInt32(payload.count)).encode() + payload
            )
        }
        let token = Data([0x47, 0x53, 0, 1])
        let write = token + Data(count: 400)
        _ = try #require(send(.openRequest, Data()))
        #expect(send(.writeForkRequest, write) != nil)
        #expect(send(.writeForkRequest, write) != nil)
        // Committing the job makes the space available again.
        #expect(try #require(send(.commitJobRequest, token + Data([0, 0]))?.committedJob).dataFork.count == 800)
        #expect(send(.writeForkRequest, write) != nil)
        #expect(send(.writeForkRequest, write) != nil)
        #expect(send(.writeForkRequest, write) == nil)
    }

    #if !os(WASI)
    // MARK: - External tools

    @Test("Cancelling a print task stops its tool", .timeLimit(.minutes(5)))
    func toolCancellation() async throws {
        let start = ContinuousClock.now
        let task = Task {
            try await PrintToolRunner.runBlocking {
                SubprocessRunner.run(executablePath: "/bin/sh", arguments: ["-c", "sleep 250"])
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        _ = await task.result
        #expect(ContinuousClock.now - start < .seconds(120))
    }

    @Test("Percent signs are escaped for Ghostscript")
    func ghostscriptPath() {
        #expect(PrintToolRunner.ghostscriptOutputPath("/a/50%d.pdf") == "/a/50%%d.pdf")
    }

    @Test("The shared server budget limits connections and bytes")
    func serverBudget() {
        let budget = ServerResourceBudget(maxConnections: 4, maxBytes: 100)
        #expect(budget.openConnection(from: "a") && budget.openConnection(from: "a"))
        // One client gets half of the slots.
        #expect(!budget.openConnection(from: "a"))
        #expect(budget.openConnection(from: "b") && budget.openConnection(from: "c"))
        #expect(!budget.openConnection(from: "d"))
        budget.closeConnection(from: "a")
        #expect(budget.openConnection(from: "d"))
        #expect(budget.reserve(60))
        #expect(!budget.reserve(60))
        budget.release(60)
        #expect(budget.reserve(100))
    }
    #endif
}

@Suite("Print jobs that fail, and console queries")
struct FailedPrintJobTests {
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("failed-job-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The Mac was told that the job printed, so it can't send it again.
    @Test("The original of a job that can't be spooled or saved is kept")
    func originalIsKept() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = Data("%!PS-Adobe-3.0\nshowpage\n".utf8)
        // A plain file in place of the output folder: nothing can be saved there.
        let blocked = folder.appendingPathComponent("not a folder")
        try Data().write(to: blocked)
        let modes: [PrintOutputMode] = [
            .cupsPrinter(name: "no-such-queue-\(UUID().uuidString)"), .savePostScript(directory: blocked),
        ]
        for (index, mode) in modes.enumerated() {
            let recovery = folder.appendingPathComponent("recovery \(index)")
            do {
                _ = try PrintOutputBackend.process(
                    data: data, title: "Letter", receivedAt: Date(), mode: mode, printerType: .laserWriter,
                    options: PrintProcessingOptions(recoveryDirectory: recovery)
                )
                Issue.record("\(mode) did not fail")
            } catch PrintBackendError.originalKept(let reason, let path) {
                #expect(!reason.isEmpty)
                #expect(path.hasPrefix(recovery.path))
                #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == data)
            }
        }
    }

    @Test("Only PostScript is taken for a console query")
    func consoleQueries() {
        let state = VirtualLaserWriterState()
        for query in [
            "statusdict begin pagecount == flush end", "(Hello) print flush", "version == flush",
            "/x 3 def x 4 add =", "% a comment\nvmstatus pstack flush", "nonexistentoperator ==", "mistyped\rflush\r",
        ] {
            #expect(state.isUtilityPayload(Data(query.utf8)), "\(query)")
        }
        for document in [
            "Please print this letter.", "Total = 12 dollars", "Dear Ann,\r= see page two\r",
            "if (a == b) { print(a) }", "Please print", "He had a royal flush", "U29tZSB0ZXh0IQ==",
        ] {
            #expect(!state.isUtilityPayload(Data(document.utf8)), "\(document)")
        }
    }

    @Test("A font download is refused, because the next job could not use the font")
    func fontDownload() {
        var state = VirtualLaserWriterState()
        let fonts = state.fonts
        let job = "%!PS-Adobe-3.0 ExitServer\rserverdict begin 0 exitserver\r%!PS-AdobeFont-1.0: Zapfoid\r/FontName /Zapfoid def\r"
            + "currentfile eexec\r0011\rcleartomark\r"
        #expect(state.isUtilityPayload(Data(job.utf8)))
        #expect(String(decoding: state.handleUtilityPayload(Data(job.utf8)), as: UTF8.self).contains("Error: VMerror"))
        #expect(state.fonts == fonts)
    }
}
