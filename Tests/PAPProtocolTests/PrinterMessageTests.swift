// PrinterMessageTests.swift
// PAPProtocolTests
//
// What printers report, and which files they get.

import AppleTalkCore
import Foundation
import TestSupport
import Testing
@testable import PAPProtocol

@Suite("Messages and files of printers", .timeLimit(.minutes(5)))
struct PrinterMessageTests {
    private final class Words: @unchecked Sendable {
        private let lock = NSLock()
        private var words: [String] = []
        func add(_ word: String) { lock.withLock { words.append(word) } }
        var all: [String] { lock.withLock { words } }
    }

    @Test("Errors and conditions are found in what the interpreter says, in parts of any size", arguments: [1, 7, 4_096])
    func messages(partSize: Int) {
        let said = Data("""
        page 1%%[ PrinterError: out of paper ]%%\r\n%%[ status: busy; source: AppleTalk ]%%
        %%[ Error: undefined; OffendingCommand: foo ]%%\r%%[ Flushing: rest of job (to end-of-file) will be ignored ]%%
        %%[ Error: later ]%%
        """.utf8)
        var messages = PrinterMessages()
        var conditions: [String] = []
        for start in stride(from: 0, to: said.count, by: partSize) {
            let end = min(start + partSize, said.count)
            conditions += messages.append(said.subdata(in: start..<end), isLast: end == said.count)
        }
        #expect(conditions == ["out of paper"])
        #expect(messages.error == "undefined; OffendingCommand: foo")
    }

    /// Runs `body` with a client and a printer that answers the two bytes `ESC ?` with `answer`.
    private func withPrinter(
        answer: String, _ body: (PAPClient, VirtualEthernet, AppleTalkAddress) async throws -> Void
    ) async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }
        let serverNode = AppleTalkNode(device: hub.attach(), mac: [2, 0xAA, 0xBC, 1, 0, 1])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [2, 0xAA, 0xBC, 1, 0, 2])
        defer {
            serverNode.close()
            clientNode.close()
        }
        let server = PAPServer(node: serverNode, configuration: PAPServerConfiguration(
            printerName: "Lab LQ", printerType: .imageWriterLQ, imageWriterLQDeviceIDResponse: answer
        ))
        let address = try await server.start()
        try await body(PAPClient(node: clientNode), hub, address)
        await server.stop()
    }

    @Test("A job that the printer gave up on is a failure, and an empty paper tray is not")
    func failedJob() async throws {
        let words = Words()
        try await withPrinter(answer: "%%[ PrinterError: out of paper ]%%\r%%[ Error: undefined ]%%\r") { client, _, address in
            await #expect(throws: PAPError.jobFailed(message: "undefined")) {
                try await client.sendJob(Data([0x1B, 0x3F]), to: address, statusHandler: { words.add($0) })
            }
            #expect(words.all.contains("out of paper"))
        }
        try await withPrinter(answer: "LQC\r") { client, _, address in
            try await client.sendJob(Data([0x1B, 0x3F]), to: address)
        }
    }

    @Test("An address is looked up to learn the printer's type")
    func typeOfAddress() async throws {
        try await withPrinter(answer: "LQC\r") { _, hub, address in
            let text = "\(address.network).\(address.node).\(address.socket)"
            let mac: [UInt8] = [2, 0xAA, 0xBC, 1, 0, 3]
            let device = hub.attach(mac: mac)
            defer { device.close() }
            let io = LocalAppleTalkService(device: device, mac: mac)
            let (own, _) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: "test", io: io, replySocket: 0x20, fetchZoneList: false,
                probeTimeout: .milliseconds(100), queryTimeout: .milliseconds(100)
            )
            func resolve(_ types: [String], at target: String = text) async throws -> ResolvedPAPPrinter {
                try await PAPPrinterResolver.resolve(
                    target: target, nbpTypes: types, io: io, localAddress: own, replySocket: 0x20, router: nil
                )
            }
            let found = try await resolve(["LaserWriter", "imagewriter lq", "LQ", "DeskWriter"])
            #expect(found.name == "Lab LQ" && found.address == address)
            #expect(ClassicPrinterType.from(nbpType: found.nbpType) == .imageWriterLQ)
            let local = try await resolve(["LaserWriter", "LQ"], at: "0.\(address.node).\(address.socket)")
            #expect(local.name == found.name && local.address == address)
            // The name that is asked for need not be the one that the printer uses.
            #expect(try await resolve(["LaserWriter", "imagewriter lq"]).address == address)
            // All kinds are asked for at once. One after the other took 3 seconds for each kind that isn't there.
            let start = ContinuousClock.now
            #expect(try await resolve(ClassicPrinterType.allSupportedNBPTypes, at: "Lab LQ").address == address)
            #expect(ContinuousClock.now - start < .seconds(2.5))
            // A caller that asked for other kinds of printers doesn't get this one.
            await #expect(throws: PAPPrinterResolutionError.self) { try await resolve(["LaserWriter", "DeskWriter"]) }
            // One kind needs no lookup.
            #expect(try await resolve(["LaserWriter"]).nbpType == "LaserWriter")
        }
    }

    @Test("An ImageWriter's flags are shown in words", arguments: [
        ([0x80, 0x00], "Ready"), ([0x80, 0x80], "Busy"),
        ([ImageWriterStatusBitmask.outOfPaperBit | ImageWriterStatusBitmask.coverOpenBit, 0x00], "Out of Paper, Cover Open"),
        (Array("OK".utf8), "OK"), (Array("status: idle".utf8), "status: idle"),
    ] as [([UInt8], String)])
    func statusWords(bytes: [UInt8], text: String) {
        #expect(PAPWire.statusText(Data(bytes)) == text)
    }

    // MARK: - Files

    private func job(_ name: String, _ data: Data, for printer: ClassicPrinterType) async throws -> Data {
        let folder = try PrintToolRunner.makePrivateTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(name)
        try data.write(to: file)
        return try await PrinterDrivers.driver(for: printer).makeJob(from: file, for: printer, color: false)
    }

    @Test("A LaserWriter gets a picture as PostScript")
    func picture() async throws {
        let page = RasterPage(width: 16, height: 16, dpiX: 72, dpiY: 72, background: .pureBlack)
        // A point of the page for every pixel, rounded to dots of the printer.
        for name in ["black.png", "black"] {
            let job = String(decoding: try await job(name, RasterPageEncoder.encodePNG(page), for: .laserWriter), as: UTF8.self)
            #expect(job.hasPrefix("%!PS-Adobe-2.0"))
            #expect(job.contains("15.84 15.84 scale") && job.contains("readhexstring pop } image"), "\(job.prefix(600))")
            #expect(job.contains("\n00000000") && job.contains("showpage"))
        }
    }

    @Test("PDF and PostScript files are refused by printers that print neither", arguments: [
        ClassicPrinterType.styleWriter, .deskWriter, .imageWriterII,
    ])
    func pageDescriptions(printer: ClassicPrinterType) async throws {
        for (name, text) in [("a.pdf", "%PDF-1.4\n"), ("a", "%PDF-1.4\n"), ("a.ps", "%!PS\nshowpage\n")] {
            await #expect(throws: PrintBackendError.self, "\(name)") { try await job(name, Data(text.utf8), for: printer) }
        }
    }

    @Test("A byte order mark is not printed", arguments: [ClassicPrinterType.laserWriter, .deskWriter, .imageWriterII])
    func byteOrderMark(printer: ClassicPrinterType) async throws {
        let plain = try await job("a.txt", Data("Hello".utf8), for: printer)
        #expect(try await job("a.txt", Data([0xEF, 0xBB, 0xBF] + Array("Hello".utf8)), for: printer) == plain)
    }
}
