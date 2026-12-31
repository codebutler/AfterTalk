import Foundation
import TestSupport
import Testing
@testable import AppleTalkCore
@testable import PAPProtocol
import Utilities

/// Printing to a StyleWriter that a Mac shares.
@Suite struct StyleWriterPrinterDriverTests {
    /// Two pages with "Hello StyleWriter" and "Second line", as Apple's `StyleWriter II` 1.2 sent them on System 7.5.5.
    static let recorded = Data(base64Encoded: """
        AAEAAAHKAAAAAAACAAwAAABIAEgAAAAAAvACQP/t/+8DBAJSZAIFKAP8AQAAAAFoAWgAAAAADrALQAABAQAAZAABAAAAAQAAAAAA
        AScPAAEAAQDYAjoAAAAAAAAAAEAAAAAAAAAAAAAAAP+d/6cPFAuaAAgAAAAAAAEAAAAAAAAAAAAAAAAAAAAoAAAAAALwAkAAEQL/
        DAD/////AAAAAAAAAAACQAAAAvAAAAAAAAAAoQDUAAIAAAABAAoAAAAAAtACQAAsAAkAAwZHZW5ldmEAAAMAAwANAAwALgAEAAAA
        AAAQQhhRAEIYUQAAKzJkEUhlbGxvIFN0eWxlV3JpdGVyACwACAAUBVRpbWVzAAMAFAANABgAKmQLU2Vjb25kIGxpbmUAAP8AAACE
        AAAAAAAoAAAAAALwAkAAEQL/DAD/////AAAAAAAAAAACQAAAAvAAAAAAAAAAoQDUAAIAAAAsAAkAAwZHZW5ldmEAAAMAAwANAAwA
        LgAEAAAAAAAQQhhRAEIYUQAAKABk/fIRSGVsbG8gU3R5bGVXcml0ZXIALAAIABQFVGltZXMAAwAUAA0AGAAqZAtTZWNvbmQgbGlu
        ZQAA/wAAASw=
        """, options: .ignoreUnknownCharacters)!

    @Test("A file from Apple's driver can be read and written again")
    func recordedFile() throws {
        let file = try #require(StyleWriterPrintFile(dataFork: Self.recorded))
        #expect(file.pages.count == 2)
        // The driver leaves the address of the application's idle procedure in the print record.
        var expected = Self.recorded
        expected.replaceSubrange((12 + 70)..<(12 + 74), with: Data(count: 4))
        #expect(file.dataFork() == expected)
    }

    @Test("Damaged files are refused", arguments: [0, 1, 131, 200, 457])
    func damaged(length: Int) {
        #expect(StyleWriterPrintFile(dataFork: Self.recorded.prefix(length)) == nil)
    }

    @Test("Page offsets that point nowhere are refused", arguments: [UInt8(0), 0x01, 0xFF])
    func wrongOffset(byte: UInt8) {
        var bytes = Self.recorded
        bytes[bytes.count - 2] = byte ^ 0x80
        #expect(StyleWriterPrintFile(dataFork: bytes) == nil)
    }

    @Test("Text wraps at the right edge and fills several pages")
    func text() {
        var file = StyleWriterPrintFile()
        file.appendText(String(repeating: "x", count: 91))
        #expect(file.pages.count == 1)
        #expect(file.pages[0].range(of: Data([90] + [UInt8](repeating: 0x78, count: 90))) != nil)
        file.appendText((1...66).map { "Line \($0)" }.joined(separator: "\n"))
        #expect(file.pages.count == 3)
        file.appendText("One\u{0C}Two\n")
        #expect(file.pages.count == 5)
        #expect(StyleWriterPrintFile(dataFork: file.dataFork()) == file)

        var empty = StyleWriterPrintFile()
        empty.appendText("")
        #expect(empty.pages.count == 1, "An empty document prints a blank page")
    }

    @Test("Images arrive in the picture with their grays or colors", arguments: [false, true])
    func image(color: Bool) throws {
        var image = RasterPage(width: 72, height: 72, dpiX: 72, dpiY: 72)
        for y in 0..<72 { for x in 0..<72 { image.setPixel(x: x, y: y, color: RasterColor(r: 200, g: 40, b: 90)) } }
        var file = StyleWriterPrintFile()
        file.appendImage(image, isSheet: false, color: color)
        let picture = try #require(MacPICTDecoder.decode(file.pages[0]))
        #expect((picture.width, picture.height) == (576, 752))
        let at = (30 * picture.width + 30) * 4
        let expected: [UInt8] = color ? [200, 40, 90] : [94, 94, 94]
        #expect(Array(picture.rgba[at..<(at + 3)]) == expected)
        let outside = (200 * picture.width + 200) * 4
        #expect(Array(picture.rgba[outside..<(outside + 3)]) == [255, 255, 255])
    }

    @Test("The resource fork names the document and its owner")
    func resources() {
        let fork = StyleWriterPrintFile.resourceFork(title: "Caf\u{E9} menu", user: "Ada")
        let names = StyleWriterPrintFile.names(inResourceFork: fork)
        #expect(names.title == "Caf\u{E9} menu")
        #expect(names.user == "Ada")
        // The sizes in Apple's file
        #expect(ResourceFork.getResource(from: fork, type: "STR ", id: -8189)?.count == 80)
        #expect(ResourceFork.getResource(from: fork, type: "STR ", id: -7998)?.prefix(4) == Data([3]) + Data("Ada".utf8))
        #expect(ResourceFork.getResource(from: fork, type: "PREC", id: 126)?.count == 25)
        #expect(ResourceFork.getResource(from: fork, type: "PREC", id: -6900) == StyleWriterPrintFile.printRecord)
        #expect(ResourceFork.getResource(from: fork, type: "PSEL", id: -8191)?.count == 274)
        #expect(StyleWriterPrintFile.names(inResourceFork: Data()).title == nil)
    }

    @Test("A printed file arrives with both forks, its title and its owner", .timeLimit(.minutes(1)))
    func printsToServer() async throws {
        let folder = try PrintToolRunner.makePrivateTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let note = folder.appendingPathComponent("Note.txt")
        try Data("Hello".utf8).write(to: note)

        try await withServer(password: nil) { driver, printer, link, received in
            let job = try await driver.makeJob(from: note, for: .styleWriter, color: false)
            try await #expect(driver.status(of: printer, over: link).text == "Shared by a Mac")
            try await driver.send(job, to: printer, over: link, status: nil, progress: nil)
            let print = try #require(await received.first { _ in true })
            #expect(print.data == job)
            #expect(print.metadata.title == "Note.txt")
            #expect(print.metadata.forUser == "AfterTalk")
            #expect(StyleWriterDecoder().decode(print.data).detectedFormat == .printFile)

            // A saved job can be printed again.
            let saved = folder.appendingPathComponent("job.swraw")
            try print.data.write(to: saved)
            try await #expect(driver.makeJob(from: saved, for: .styleWriter, color: false) == job)
        }
    }

    @Test("A printer with a password says so", .timeLimit(.minutes(1)))
    func password() async throws {
        try await withServer(password: "secret") { driver, printer, link, _ in
            try await #expect(driver.status(of: printer, over: link).text == "Shared by a Mac, needs a password")
            var file = StyleWriterPrintFile()
            file.appendText("Hello")
            await #expect(throws: GrayShareClientError.passwordRequired) {
                try await driver.send(file.job(title: "T"), to: printer, over: link, status: nil, progress: nil)
            }
        }
    }

    private func withServer(
        password: String?,
        _ body: (StyleWriterPrinterDriver, AppleTalkAddress, PrinterLink, AsyncStream<PAPReceivedJob>) async throws -> Void
    ) async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }
        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x03, 0x00, 0x01])
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x03, 0x00, 0x02])
        defer {
            serverNode.close()
            clientNode.close()
        }
        let (received, continuation) = AsyncStream.makeStream(of: PAPReceivedJob.self)
        let server = GrayShareServer(
            node: serverNode, configuration: GrayShareServerConfiguration(printerName: "StyleWriter", password: password)
        ) { continuation.yield($0.asReceivedPrintJob()) }
        let address = try await server.start()
        let socket = try await clientNode.openSocket()
        try await body(
            StyleWriterPrinterDriver(), address, PrinterLink(io: socket, localAddress: socket.address), received
        )
        await server.stop()
    }
}
