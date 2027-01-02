// EpsonStylusTests.swift
// PAPProtocolTests
//
// Printing to an EPSON Stylus with a LocalTalk card: its name type, its language, and a printer that never ends a
// job.

import AppleTalkCore
import Foundation
import TestSupport
import Testing

@testable import PAPProtocol

/// A PAP printer that takes jobs, but never ends its side of the connection, as an EPSON Stylus Color 800 did
/// (netatalk-admins, September 1997, messages 801 and 809). Only EOF from the printer is missing: it asks for data
/// with `SendData`, releases what it got and answers `CloseConn`. It can lose the last packet once, and then asks
/// for it again after `retry`.
private actor EndlessPrinterIO: AppleTalkDatagramIO {
    private static let printer = AppleTalkAddress(network: 1, node: 9, socket: 200)
    private let replies: AsyncStream<AppleTalkDatagram>
    private let reply: AsyncStream<AppleTalkDatagram>.Continuation
    private let retry: Duration?
    private var hasLostPacket = false
    private var sequence: UInt16 = 1
    private(set) var job = Data()
    private(set) var hasWholeJob = false
    private(set) var isClosed = false

    init(losesLastPacketFor retry: Duration? = nil) {
        self.retry = retry
        (replies, reply) = AsyncStream.makeStream()
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func close() async { reply.finish() }

    func readDDP() async throws -> AppleTalkDatagram? {
        var iterator = replies.makeAsyncIterator()
        return await iterator.next()
    }

    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        let header = try #require(ATPHeader(data: payload))
        let connID = UInt8(header.userBytes >> 24)
        func answer(_ payload: Data) {
            reply.yield(AppleTalkDatagram(
                sourceNet: Self.printer.network, sourceNode: Self.printer.node, sourceSocket: Self.printer.socket,
                destinationNet: 1, destinationNode: 2, destinationSocket: sourceSocket,
                protocolType: PAPConstants.ddpProtocolType, payload: payload
            ))
        }
        func askForData() {
            answer(PAPWire.buildSendData(transactionID: 1000 + sequence, connID: connID, sequenceNumber: sequence))
        }

        if PAPWire.parseOpenConn(header) != nil {
            answer(PAPWire.buildOpenConnReply(
                transactionID: header.transactionID, connID: connID, serverSocket: Self.printer.socket,
                result: .noError, status: "status: idle"
            ))
            askForData()
        } else if let data = PAPWire.parseData(header) {
            if data.eof, let retry, !hasLostPacket {
                hasLostPacket = true
                try await Task.sleep(for: retry)
                if !isClosed { askForData() }
                return
            }
            job.append(data.payload)
            if data.endOfMessage {
                answer(PAPWire.buildATPRelease(transactionID: header.transactionID))
            }
            if data.eof {
                hasWholeJob = true
            } else if data.endOfMessage {
                sequence += 1
                askForData()
            }
        } else if header.userBytes >> 16 & 0xFF == 6 { // CloseConn
            isClosed = true
            answer(PAPWire.buildCloseConnReply(transactionID: header.transactionID, connID: connID))
        }
    }
}

@Suite("EPSON Stylus")
struct EpsonStylusTests {
    @Test("It is found as EPSONLQ2, and AfterTalk can print to it but not pretend to be one")
    func type() throws {
        #expect(ClassicPrinterType.from(nbpType: "EPSONLQ2") == .epsonStylus)
        #expect(ClassicPrinterType.from(cliToken: "epson") == .epsonStylus)
        #expect(ClassicPrinterType.allSupportedNBPTypes.contains("EPSONLQ2"))
        #expect(PrinterDrivers.supportedTypes.contains(.epsonStylus))
        #expect(try PrintServerServiceConfiguration.parsePrinterTypes(["all"]).contains(.epsonStylus) == false)
        #expect(throws: PrintServerConfigError.printerCannotBeHosted(.epsonStylus)) {
            try PrintServerServiceConfiguration.build(printerTypeTokens: ["epson"])
        }
    }

    @Test("A printer that never ends its side gets the whole job, and the connection is closed after the wait",
          .timeLimit(.minutes(5)))
    func endlessPrinter() async throws {
        let io = EndlessPrinterIO()
        let job = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        try await PAPClient(io: io).sendJob(
            job, to: AppleTalkAddress(network: 1, node: 9, socket: 200), endOfJobWait: .milliseconds(100)
        )
        #expect(await io.job == job)
        #expect(await io.hasWholeJob)
        #expect(await io.isClosed)
    }

    @Test("A last packet that got lost is sent again, even when the printer asks after the wait", .timeLimit(.minutes(5)))
    func lostLastPacket() async throws {
        let io = EndlessPrinterIO(losesLastPacketFor: .milliseconds(400))
        let job = Data((0..<300).map { UInt8(truncatingIfNeeded: $0) })
        try await PAPClient(io: io).sendJob(
            job, to: AppleTalkAddress(network: 1, node: 9, socket: 200), endOfJobWait: .milliseconds(50)
        )
        #expect(await io.job == job)
        #expect(await io.hasWholeJob)
    }

    @Test("Text is printed with the printer's own font")
    func text() {
        #expect(ESCP2Encoder.encodeText("Hi\r\n\tthere é\n") == Data("\u{1B}@Hi\r\n\tthere ?\r\n\u{0C}\u{1B}@".utf8))
    }

    @Test("Each ink gets its own band, and blank paper is skipped")
    func image() {
        var page = RasterPage(width: 16, height: 100, dpiX: 360, dpiY: 360)
        page.setPixel(x: 0, y: 50, color: RasterColor(r: 0, g: 0, b: 0))
        page.setPixel(x: 15, y: 50, color: RasterColor(r: 255, g: 255, b: 0))

        // The first 48 lines are blank. Line 50 is the third of its band of 24.
        func band(_ row: [UInt8]) -> [UInt8] {
            [0x1B, 0x2E, 1, 10, 10, 24, 16, 0]
                + (0..<24).flatMap { $0 == 2 ? VintagePrinterEncoder.compressPCL3TIFFPackBits(row)
                    : VintagePrinterEncoder.compressPCL3TIFFPackBits([0, 0]) } + [0x0D]
        }
        let start: [UInt8] = [0x1B, 0x40, 0x1B, 0x28, 0x47, 1, 0, 1, 0x1B, 0x28, 0x55, 1, 0, 10]
        let skip: [UInt8] = [0x1B, 0x28, 0x76, 2, 0, 48, 0]
        let end: [UInt8] = [0x0C, 0x1B, 0x40]
        let black: [UInt8] = [0x1B, 0x72, 0] + band([0x80, 0])
        let yellow: [UInt8] = [0x1B, 0x72, 4] + band([0, 0x01])
        #expect([UInt8](ESCP2Encoder.encodeImage(page, color: true)) == start + skip + black + yellow + end)
        #expect([UInt8](ESCP2Encoder.encodeImage(page, color: false)) == start + skip + band([0x80, 0]) + end)
    }

    @Test("A picture is printed at its own size, or smaller when it doesn't fit")
    func sizes() async throws {
        try await onOwnThreads {
            let area = try #require(ClassicPrinterType.epsonStylus.rasterFormat)
            // An inch of a 300 dpi page, and a whole Letter page that loses its margins.
            let inch = RasterPage(width: 300, height: 300, dpiX: 300, dpiY: 300).sized(maxWidth: area.width, dpi: area.dpi)
            #expect((inch.width, inch.height) == (360, 360) && inch.dpiX == 360)
            let letter = RasterPage(width: 2550, height: 3300, dpiX: 300, dpiY: 300).sized(maxWidth: area.width, dpi: area.dpi)
            #expect((letter.width, letter.height) == (2880, 3727))
            // A tall photo must not run onto a second sheet.
            let tall = RasterPage(width: 90, height: 1600, dpiX: 72, dpiY: 72)
                .sized(maxWidth: area.width, maxHeight: area.height, dpi: area.dpi)
            #expect((tall.width, tall.height) == (203, 3600))
        }
    }

    @Test("A PNG file prints with its shades, on every printer that prints dots",
          arguments: [ClassicPrinterType.imageWriterII, .imageWriterLQ, .deskWriter, .epsonStylus, .colorStyleWriter4500, .colorStyleWriter6500])
    func grayPicture(_ type: ClassicPrinterType) async throws {
        try await onOwnThreads {
            // One inch of light gray, a quarter of the dots. Without dithering the page would be blank.
            let gray = RasterPage(width: 72, height: 72, dpiX: 72, dpiY: 72,
                                  background: RasterColor(r: 191, g: 191, b: 191))
            let dpi = try #require(type.rasterFormat).dpi
            let dots = gray.sized(maxWidth: 10_000, dpi: dpi).dithered(color: false)
            #expect(dots.width == dpi)
            let black = stride(from: 0, to: dots.rgba.count, by: 4).count { dots.rgba[$0] == 0 }
            #expect(abs(Double(black) / Double(dots.width * dots.height) - 0.25) < 0.02)

            let file = FileManager.default.temporaryDirectory.appending(path: "gray-\(UUID().uuidString).png")
            try RasterPageEncoder.encodePNG(gray).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let job = try PrintOutputBackend.prepareJob(from: file, for: type)
            #expect(job.contains { $0 == 0x1B })
            #expect(job.count > 600)
        }
    }
}
