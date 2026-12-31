// PrintLimitsTests.swift
// PAPProtocolTests
//
// Regression tests for hostile numbers, oversize jobs, unsupported formats and external tools.

import Foundation
import Testing
import AppleTalkCore
@testable import PAPProtocol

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
        #expect(send(.writeDataForkRequest, write) != nil)
        #expect(send(.writeDataForkRequest, write) != nil)
        // Committing the job makes the space available again.
        #expect(try #require(send(.commitJobRequest, token + Data([0, 0]))?.committedJob).dataFork.count == 800)
        #expect(send(.writeDataForkRequest, write) != nil)
        #expect(send(.writeDataForkRequest, write) != nil)
        #expect(send(.writeDataForkRequest, write) == nil)
    }

    #if !os(WASI)
    // MARK: - External tools

    @Test("A tool that hangs is stopped", .timeLimit(.minutes(1)))
    func toolTimeout() async throws {
        let result = try await PrintToolRunner.runBlocking {
            PrintToolRunner.run(
                executablePath: "/bin/sh", arguments: ["-c", "sleep 50"], limits: .init(timeout: 0.5)
            )
        }
        #expect(!result.succeeded)
        #expect(result.stopReason != nil)
    }

    @Test("A tool that writes too much is stopped", .timeLimit(.minutes(1)))
    func toolOutputLimit() async throws {
        let result = try await PrintToolRunner.runBlocking {
            PrintToolRunner.run(
                executablePath: "/bin/sh", arguments: ["-c", "while :; do echo xxxxxxxxxxxxxxxx; done"],
                limits: .init(timeout: 30, maxOutputBytes: 10_000)
            )
        }
        #expect(!result.succeeded)
        #expect(result.stdout.count <= 10_000)
    }

    @Test("Cancelling a print task stops its tool", .timeLimit(.minutes(1)))
    func toolCancellation() async throws {
        let start = ContinuousClock.now
        let task = Task {
            try await PrintToolRunner.runBlocking {
                PrintToolRunner.run(executablePath: "/bin/sh", arguments: ["-c", "sleep 50"])
            }
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        _ = await task.result
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    @Test("Output of a normal tool is complete and percent signs are escaped for Ghostscript")
    func toolSuccess() async throws {
        let result = try await PrintToolRunner.runBlocking {
            PrintToolRunner.run(executablePath: "/bin/sh", arguments: ["-c", "echo hello; echo oops >&2"])
        }
        #expect(result.succeeded)
        #expect(result.stdout == Data("hello\n".utf8))
        #expect(result.stderr == Data("oops\n".utf8))
        #expect(PrintToolRunner.ghostscriptOutputPath("/a/50%d.pdf") == "/a/50%%d.pdf")
    }

    @Test("The shared server budget limits connections and bytes")
    func serverBudget() {
        let budget = ServerResourceBudget(maxConnections: 1, maxBytes: 100)
        #expect(budget.openConnection())
        #expect(!budget.openConnection())
        budget.closeConnection()
        #expect(budget.openConnection())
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
}
