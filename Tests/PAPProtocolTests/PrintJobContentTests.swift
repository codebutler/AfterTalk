// What ends up on paper: complete jobs only, each with its own settings, and nothing past the edges.

import Foundation
import NIOCore
import NIOPosix
import Testing
import TestSupport
@testable import PAPProtocol

@Suite("Contents of print jobs", .timeLimit(.minutes(5)))
struct PrintJobContentTests {
    private actor Jobs {
        private(set) var all: [Data] = []
        func add(_ data: Data) { all.append(data) }
    }

    private enum Ending: CaseIterable { case finished, reset, serverStops }

    @Test("A job of unknown length prints only if the client finished it", arguments: Ending.allCases)
    private func unknownLength(ending: Ending) async throws {
        let jobs = Jobs()
        let server = LPRServer(
            configuration: LPRServerConfiguration(printerName: "S", bindHost: "127.0.0.1", port: 0),
            onJobReceived: { await jobs.add($0.data) }
        )
        let port = try await server.start()
        let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(.allowRemoteHalfClosure, value: true)
            .connect(host: "127.0.0.1", port: Int(port)).get()
        for text in ["\u{02}lp\n", "\u{03}0 dfA001x\n", "%!PS-Adobe-2.0\n(half a docu"] {
            try await client.writeAndFlush(ByteBuffer(string: text)).get()
            try await Task.sleep(for: .milliseconds(100))
        }
        switch ending {
        case .finished:
            try await client.close(mode: .output).get()
        case .reset:
            // Closing with a linger time of 0 resets the connection.
            try await #require(client as? any SocketOptionProvider).setSoLinger(linger(l_onoff: 1, l_linger: 0)).get()
            try await client.close().get()
        case .serverStops:
            break
        }
        try await Task.sleep(for: .milliseconds(300))
        await server.stop()
        try? await client.close().get()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await jobs.all == (ending == .finished ? [Data("%!PS-Adobe-2.0\n(half a docu".utf8)] : []))
    }

    @Test("Several jobs on one connection keep their order, owner and copies")
    func severalJobs() {
        var session = LPRSessionStateMachine()
        var actions = session.feed(Data("\u{02}lp\n".utf8))
        for (number, user, copies) in [("001", "alice", 3), ("002", "bob", 1)] {
            let control = "Hmac\nP\(user)\nJjob-\(user)\n" + String(repeating: "ldfA\(number)mac\n", count: copies)
            actions += session.feed(Data("\u{02}\(control.utf8.count) cfA\(number)mac\n\(control)\0".utf8))
            actions += session.feed(Data("\u{03}6 dfA\(number)mac\ndoc\(number)\0".utf8))
        }
        actions += session.finishEOF()
        let jobs = actions.compactMap { action -> String? in
            guard case .emitJob(let job) = action else { return nil }
            return "\(job.controlFile?.user ?? "-") \(String(decoding: job.data, as: UTF8.self))"
        }
        #expect(jobs == ["alice doc001", "alice doc001", "alice doc001", "bob doc002"])
    }

    @Test("The server delivers the jobs of one connection in order, however long each takes")
    func jobsAreDeliveredInOrder() async throws {
        let jobs = Jobs()
        let server = LPRServer(
            configuration: LPRServerConfiguration(printerName: "S", bindHost: "127.0.0.1", port: 0),
            onJobReceived: { job in
                if job.data == Data("doc001".utf8) { try? await Task.sleep(for: .milliseconds(300)) }
                await jobs.add(job.data)
            }
        )
        let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: Int(try await server.start())).get()
        var session = "\u{02}lp\n"
        for number in ["001", "002"] {
            let control = "Hmac\nPbob\nldfA\(number)mac\n"
            session += "\u{02}\(control.utf8.count) cfA\(number)mac\n\(control)\0\u{03}6 dfA\(number)mac\ndoc\(number)\0"
        }
        try await client.writeAndFlush(ByteBuffer(string: session)).get()
        try await Task.sleep(for: .milliseconds(200))
        try await client.close().get()
        try await Task.sleep(for: .milliseconds(200))
        await server.stop()
        #expect(await jobs.all == [Data("doc001".utf8), Data("doc002".utf8)])
    }

    @Test("A status text is not sent for ImageWriters, whose status is two bytes")
    func imageWriterStatus() {
        let service = PrintServerServiceConfiguration(
            printerTypes: [.imageWriterII, .imageWriterLQ, .laserWriter], idleStatus: "status: ready", busyStatus: "status: busy"
        )
        for printer in service.buildPAPConfigurations() {
            if printer.printerType == .laserWriter {
                #expect(printer.idleStatusBytes == Data("status: ready".utf8))
            } else {
                #expect(printer.idleStatusBytes == printer.printerType.virtual?.idleStatusBytes)
                #expect(printer.busyStatusBytes == printer.printerType.virtual?.busyStatusBytes)
            }
        }
    }

    @Test("A wide picture is reduced to the width of the paper")
    func widePicture() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("wide-\(UUID()).ppm")
        defer { try? FileManager.default.removeItem(at: file) }
        try (Data("P6\n1200 80\n255\n".utf8) + Data(count: 1200 * 80 * 3)).write(to: file)
        let job = try PrintOutputBackend.prepareJob(from: file, for: .imageWriterII, colorMode: false)
        // ESC G and four digits: the number of columns that follow.
        let columns = String(decoding: job, as: Unicode.ASCII.self).components(separatedBy: "\u{1B}G").dropFirst().map { $0.prefix(4) }
        #expect(!columns.isEmpty)
        #expect(columns.allSatisfy { $0 == "0576" })
    }

    // MARK: Text

    private func pages(_ text: String) throws -> [[String]] {
        let document = String(decoding: try PrintOutputBackend.wrapPlainTextAsPostScript(text), as: UTF8.self)
        return document.components(separatedBy: "%%Page: ").dropFirst().map { page in
            page.components(separatedBy: "\n").filter { $0.hasSuffix(" show") }
        }
    }

    @Test("Form feeds start new pages")
    func formFeeds() throws {
        let result = try pages("\u{FEFF}one\n\u{0C}two\n\u{0C}")
        #expect(result == [["lm 720 moveto (one) show"], ["lm 720 moveto (two) show"]])
    }

    @Test("A line printer page stays on one sheet, inside the margins")
    func linePrinterPages() throws {
        let page = (1...66).map { "line \($0)" }.joined(separator: "\n")
        let result = try pages(page + "\n\u{0C}" + page)
        #expect(result.map(\.count) == [66, 66])
        #expect(result[0].last == "lm 84 moveto (line 66) show")
        #expect(try pages(page + "\n\u{0C}").map(\.count) == [66])
        // Without form feeds the pages hold 54 lines, as before.
        #expect(try pages(page).map(\.count) == [54, 12])
    }

    @Test("Every separator in a job's title is replaced, also one with an accent", arguments: ["/", ":", "\\", "%"])
    func titleSeparators(separator: String) throws {
        let folder = try makeTempDir("titles")
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("a/b", isDirectory: true)
        let result = try PrintOutputBackend.process(
            data: Data("%!PS\n".utf8), title: "..\(separator)\u{301}x", mode: .savePostScript(directory: output)
        )
        #expect(result.outputURL?.deletingLastPathComponent().standardizedFileURL.path == output.standardizedFileURL.path)
        #expect(result.outputURL?.lastPathComponent.unicodeScalars.contains { separator.unicodeScalars.contains($0) } == false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).count == 1)
    }

    private enum TextPrinter: CaseIterable {
        case imageWriterII, imageWriterLQ, deskWriter

        /// Whether each page that comes out has something on it.
        func pagesWithInk(_ text: String) -> [Bool] {
            switch self {
            case .imageWriterII:
                ImageWriterDecoder(options: .init(model: .imageWriterII))
                    .decode(VintagePrinterEncoder.encodeTextForImageWriterII(text)).pages.map(\.hasInk)
            case .imageWriterLQ:
                ImageWriterDecoder(options: .init(model: .imageWriterLQ))
                    .decode(VintagePrinterEncoder.encodeTextForImageWriterLQ(text)).pages.map(\.hasInk)
            case .deskWriter:
                PCL3Decoder().decode(VintagePrinterEncoder.encodeTextForDeskWriter(text)).pages.map(\.hasInk)
            }
        }
    }

    @Test("Text after more than a page of empty lines is printed", arguments: TextPrinter.allCases)
    private func textAfterEmptyLines(printer: TextPrinter) {
        let blank = String(repeating: "\n", count: 70)
        let lines = String(repeating: "Some text\n", count: 20)
        #expect(printer.pagesWithInk(blank + lines) == [true])
        #expect(printer.pagesWithInk("First\u{0C}" + blank + lines) == [true, true])
    }

    @Test("Text of any length ends without an empty page", arguments: TextPrinter.allCases)
    private func noEmptyLastPage(printer: TextPrinter) async {
        await onOwnThreads {
            for count in 55...70 {
                let pages = printer.pagesWithInk(String(repeating: "Some text\n", count: count))
                #expect(pages.allSatisfy { $0 }, "\(count) lines")
            }
            #expect(printer.pagesWithInk("Some text\u{0C}") == [true])
            #expect(printer.pagesWithInk("Some text\u{0C}\n") == [true])
            // An empty page in the middle was asked for, also after a page that was full.
            let full = String(repeating: "Some text\n", count: (55...70).first {
                printer.pagesWithInk(String(repeating: "Some text\n", count: $0) + "x").count == 2
            } ?? 0)
            #expect(printer.pagesWithInk(full + "\n\u{0C}Two") == [true, false, true])
            // Blank lines at the end are no request for one.
            #expect(printer.pagesWithInk(full + "\n\n") == [true])
            #expect(printer.pagesWithInk("One\u{0C}\u{0C}Two") == [true, false, true])
        }
    }

    @Test("Full pages of text are not followed by an empty one", arguments: [(53, 1), (54, 1), (55, 2), (108, 2)])
    func textPages(lines: Int, pages: Int) throws {
        let text = (1...lines).map { "line \($0)\n" }.joined()
        #expect(try PostScriptMetadata.parse(PrintOutputBackend.wrapPlainTextAsPostScript(text)).pages == pages)
    }

    @Test("A title with escapes is read as the text it stands for")
    func escapedTitle() {
        let job = #"%!PS-Adobe-3.0\#r%%Title: (Report \(1\)\012end)\#r%%For: Ann\#r%%EndComments\#r"#
        let metadata = PostScriptMetadata.parse(Data(job.utf8))
        #expect(metadata.title == "Report (1) end")
        #expect(metadata.forUser == "Ann")
    }

    @Test("ESC/P 2 text has no empty page at the end")
    func escp2Text() {
        let job = ESCP2Encoder.encodeText("Hello\u{0C}")
        #expect(job.range(of: Data("Hello".utf8)) != nil)
        #expect(job.filter { $0 == 0x0C }.count == 1)
    }

    @Test("StyleWriter tags are found wherever they are, in the order of the job")
    func styleWriterTags() {
        let job = Data("xxPixMPixMBitBitM".utf8) + Data(repeating: 0, count: 1000) + Data("Text".utf8)
        #expect(StyleWriterDecoder().detectQuickDrawStreamTags(in: job) == [.pixmap, .bitmap, .text])
        #expect(StyleWriterDecoder().detectQuickDrawStreamTags(in: Data("Pix".utf8)).isEmpty)
    }

    @Test("Text that is not UTF-8 is read as MacRoman")
    func macRomanText() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        func job(_ text: Data) throws -> Data {
            try text.write(to: file)
            return try PrintOutputBackend.prepareJob(from: file, for: .laserWriter)
        }
        #expect(try job(Data([0x63, 0x61, 0x66, 0x8E, 0x0D])) == job(Data("café\r".utf8)))
    }

    /// Jobs of text without form feeds count on the sheet's length of 66 lines.
    @Test("Every ImageWriter sheet starts at the same height", arguments: [false, true])
    func imageWriterSheets(formFeeds: Bool) {
        var job = ""
        for sheet in 1...4 {
            for line in 1...(formFeeds ? 54 : 66) { job += (line <= 54 ? "P\(sheet)L\(line)" : "") + "\r\n" }
            if formFeeds { job += "\u{0C}" }
        }
        var tops: [Int] = []
        let decoder = ImageWriterDecoder(options: ImageWriterDecoderOptions(model: .imageWriterII, greenBarPaper: false))
        _ = decoder.decode(Data(job.utf8), limits: .streaming) { page in
            tops.append((0..<page.height).first { y in (0..<page.width).contains { page.pixel(x: $0, y: y).r < 128 } } ?? -1)
        }
        #expect(tops.count == 4)
        #expect(Set(tops).count == 1)
    }

    @Test("A form feed ends a sheet that has print only in its top margin")
    func formFeedInMargin() {
        // The 65th line feed moves the paper to the next sheet, above its first line.
        let job = "A" + String(repeating: "\r\n", count: 65) + "B\u{0C}C\u{0C}"
        let decoder = ImageWriterDecoder(options: ImageWriterDecoderOptions(model: .imageWriterII, greenBarPaper: false))
        var sheets = 0
        _ = decoder.decode(Data(job.utf8), limits: .streaming) { _ in sheets += 1 }
        #expect(sheets == 3)
    }

    @Test("Changing the form length without printing does not go on without end", .timeLimit(.minutes(1)))
    func formLengthChanges() {
        let job = String(repeating: "\u{1B}H3168\u{1B}H3167", count: 200_000)
        let decoder = ImageWriterDecoder(options: ImageWriterDecoderOptions(model: .imageWriterII, greenBarPaper: false))
        #expect(decoder.decode(Data(job.utf8), limits: .streaming) { _ in }.isTruncated)
    }

    @Test("A saved job gets the name of what it holds", arguments: [
        ("Hello\r\nWorld\n", "txt"), ("%!PS-Adobe-3.0\nshowpage\n", "ps"), ("100 100 moveto (x) show showpage\n", "ps"),
        ("%PDF-1.4\n", "pdf"), ("\u{1B}%-12345X@PJL\n%!PS\n", "ps"),
    ])
    func savedName(text: String, fileExtension: String) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("aft-names-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = Data(text.utf8)
        let result = try PrintOutputBackend.process(
            data: data, title: "T", receivedAt: .now, mode: .savePostScript(directory: directory), printerType: .laserWriter
        )
        let url = try #require(result.outputURL)
        #expect(url.pathExtension == fileExtension)
        #expect(try Data(contentsOf: url) == data)
    }
}
