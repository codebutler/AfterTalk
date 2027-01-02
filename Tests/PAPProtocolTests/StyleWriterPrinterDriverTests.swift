import Foundation
import TestSupport
import Testing
@testable import AppleTalkCore
@testable import PAPProtocol
import ClassicMacFormats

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
    func text() async throws {
        try await onOwnThreads {
            var file = StyleWriterPrintFile()
            try file.appendText(String(repeating: "x", count: 91))
            #expect(file.pages.count == 1)
            #expect(file.pages[0].range(of: Data([90] + [UInt8](repeating: 0x78, count: 90))) != nil)
            try file.appendText((1...66).map { "Line \($0)" }.joined(separator: "\n"))
            #expect(file.pages.count == 3)
            try file.appendText("One\u{0C}Two\n")
            #expect(file.pages.count == 5)
            #expect(StyleWriterPrintFile(dataFork: file.dataFork()) == file)

            var empty = StyleWriterPrintFile()
            try empty.appendText("")
            #expect(empty.pages.count == 1, "An empty document prints a blank page")
        }
    }

    @Test("Images arrive in the picture in their colors, or as black dots", arguments: [false, true])
    func image(color: Bool) async throws {
        try await onOwnThreads {
            var image = RasterPage(width: 72, height: 72, dpiX: 72, dpiY: 72)
            for y in 0..<72 { for x in 0..<72 { image.setPixel(x: x, y: y, color: RasterColor(r: 200, g: 40, b: 90)) } }
            var file = StyleWriterPrintFile()
            try file.appendImage(image, isSheet: false, color: color)
            let picture = try #require(MacPICTDecoder.decode(file.pages[0]))
            #expect((picture.width, picture.height) == (576, 752))
            let pixels = (20..<50).flatMap { y in (20..<50).map { x in (y * picture.width + x) * 4 } }
            if color {
                #expect(pixels.allSatisfy { Array(picture.rgba[$0..<($0 + 3)]) == [200, 40, 90] })
            } else {
                // This color is a gray of 94, so 37 of 100 dots stay white.
                #expect(pixels.allSatisfy { [0, 255].contains(picture.rgba[$0]) })
                let white = pixels.filter { picture.rgba[$0] == 255 }.count
                #expect((240...420).contains(white), "\(white) of 900 pixels are white")
            }
            let outside = (200 * picture.width + 200) * 4
            #expect(Array(picture.rgba[outside..<(outside + 3)]) == [255, 255, 255])
        }
    }

    @Test("Narrow stripes keep their place, also at the right edge", arguments: [0, 100, 570], [false, true])
    func stripes(left: Int, color: Bool) async throws {
        try await onOwnThreads {
            var image = RasterPage(width: 576, height: 80, dpiX: 72, dpiY: 72)
            for y in 0..<80 { for x in left..<(left + 6) { image.setPixel(x: x, y: y, color: RasterColor(r: 0, g: 0, b: 0)) } }
            var file = StyleWriterPrintFile()
            try file.appendImage(image, isSheet: false, color: color)
            let picture = try #require(MacPICTDecoder.decode(file.pages[0]))
            for y in [0, 39, 40, 79] {
                let dark = (0..<576).filter { picture.rgba[(y * picture.width + $0) * 4] < 100 }
                #expect(dark == Array(left..<(left + 6)))
            }
        }
    }

    @Test("Too many pages are refused, and a sheet outside the printable area prints blank")
    func limits() async throws {
        try await onOwnThreads {
            var file = StyleWriterPrintFile()
            #expect(throws: PrintBackendError.self) {
                try file.appendText(String(repeating: "\u{0C}", count: StyleWriterPrintFile.maxPages + 1))
            }
            #expect(file.pages.count == StyleWriterPrintFile.maxPages)

            var small = StyleWriterPrintFile()
            try small.appendImage(RasterPage(width: 10, height: 10, dpiX: 72, dpiY: 72, background: .black), isSheet: true, color: false)
            #expect(small.pages.count == 1)
        }
    }

    @Test("Text in MacRoman keeps its accents, a PNG prints, and PostScript is refused")
    func inputFiles() async throws {
        try await onOwnThreads {
            let folder = try PrintToolRunner.makePrivateTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: folder) }
            func job(_ name: String, _ data: Data) async throws -> Data {
                let file = folder.appendingPathComponent(name)
                try data.write(to: file)
                return try await StyleWriterPrinterDriver().makeJob(from: file, for: .styleWriter, color: false)
            }
            let line = Data([4, 0x43, 0x61, 0x66, 0x8E]) // "Café" as a Pascal string
            #expect(try await job("mac.txt", line.dropFirst()).range(of: line) != nil)
            #expect(try await job("utf8.txt", Data("Caf\u{E9}".utf8)).range(of: line) != nil)
            for width in [20, 5_120] { // 5,120: as wide as the picture of a 5K screen
                let page = RasterPage(width: width, height: 20, dpiX: 72, dpiY: 72, background: .black)
                #expect(StyleWriterPrintFile(dataFork: try await job("a.png", RasterPageEncoder.encodePNG(page)))?.pages.count == 1)
            }
            for name in ["a.ps", "a"] {
                await #expect(throws: PrintBackendError.self) { try await job(name, Data("%!PS\nshowpage".utf8)) }
            }
        }
    }

    @Test("A tab stops at the right edge, and the text goes on in the next line")
    func tabs() throws {
        var file = StyleWriterPrintFile()
        try file.appendText(String(repeating: "x", count: 88) + "\tend")
        let page = try #require(file.pages.first)
        #expect(page.range(of: Data([90]) + Data(String(repeating: "x", count: 88).utf8) + Data("  ".utf8)) != nil)
        #expect(page.range(of: Data([3]) + Data("end".utf8)) != nil)
    }

    @Test("A space that doesn't fit doesn't indent the next line")
    func wrappedSpaces() throws {
        var file = StyleWriterPrintFile()
        try file.appendText(String(repeating: "x", count: 90) + "  end")
        let page = try #require(file.pages.first)
        #expect(page.range(of: Data([3]) + Data("end".utf8)) != nil)
    }

    @Test("The resource fork names the document and its owner")
    func resources() {
        let fork = StyleWriterPrintFile.resourceFork(title: "Caf\u{E9} menu", user: "Ada", pages: 3)
        let names = StyleWriterPrintFile.names(inResourceFork: fork)
        #expect(names.title == "Caf\u{E9} menu")
        #expect(names.user == "Ada")
        // The sizes in Apple's file
        #expect(ResourceFork.getResource(from: fork, type: "STR ", id: -8189)?.count == 80)
        #expect(ResourceFork.getResource(from: fork, type: "STR ", id: -7998)?.prefix(4) == Data([3]) + Data("Ada".utf8))
        #expect(ResourceFork.getResource(from: fork, type: "PREC", id: 126)?.count == 25)
        #expect(ResourceFork.getResource(from: fork, type: "PREC", id: 126)?.prefix(6) == Data([0, 1, 0, 0, 0, 3]), "3 pages")
        #expect(ResourceFork.getResource(from: fork, type: "PREC", id: -6900)?.count == 120)
        #expect(ResourceFork.getResource(from: fork, type: "PSEL", id: -8191)?.count == 274)
        // In Apple's file the two print records differ in the flag at byte 69 and the first word of `printX`.
        let inResources = [UInt8](ResourceFork.getResource(from: fork, type: "PREC", id: -6900) ?? Data())
        #expect(zip([UInt8](StyleWriterPrintFile.Model.styleWriter.record), inResources).enumerated().filter { $1.0 != $1.1 }.map(\.offset) == [69, 82])
        #expect(StyleWriterPrintFile.names(inResourceFork: Data()).title == nil)
    }

    @Test("A printed file arrives with both forks, its title and its owner", .timeLimit(.minutes(5)))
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

    @Test("A job names the color driver of the Mac that shares the printer", .timeLimit(.minutes(5)))
    func colorDriver() async throws {
        // `PREC 0` of `Color SW 1500` 2.2.1: version 15, wDev 0x6302, and 2 in prXInfo.
        var record: [UInt8] = Array(StyleWriterPrintFile.Model.styleWriter.record)
        (record[1], record[24], record[59]) = (15, 0x63, 2)
        let resources = [
            GrayShareSpoolResource(type: "PREC", id: 124, data: Data([22]) + Data("Color StyleWriter 1500".utf8)),
            GrayShareSpoolResource(type: "STR ", id: -4096, data: Data([16]) + Data("StyleWriter1200".utf8) + Data([0xC5])),
            GrayShareSpoolResource(type: "PREC", id: 0, data: Data(record)),
        ]
        try await withServer(password: nil, resources: resources) { driver, printer, link, received in
            var file = StyleWriterPrintFile()
            try file.appendText("Hello")
            try await driver.send(file.job(title: "T"), to: printer, over: link, status: nil, progress: nil)
            let print = try #require(await received.first { _ in true })
            let forks = try #require(StyleWriterPrintFile.forks(of: print.data))
            #expect(StyleWriterPrintFile(dataFork: forks.data)?.pages == file.pages)
            func resource(_ type: String, _ id: Int16) -> [UInt8] {
                Array(ResourceFork.getResource(from: forks.resources, type: type, id: id) ?? Data())
            }
            #expect(resource("PREC", 124) == [22] + Array("Color StyleWriter 1500".utf8))
            #expect(resource("PREC", 126)[8..<12].elementsEqual("chle".utf8))
            #expect(resource("PSEL", -8191)[70..<86].elementsEqual([15] + Array("StyleWriter1200".utf8)))
            #expect(print.metadata.title == "T")
            // printX as recorded from this driver. In the data fork, its first word also has 0x4000.
            let words: [UInt8] = [0x30, 0, 0, 0x10, 0, 0, 0, 0, 0, 0, 0x10, 0]
            let inResources = resource("PREC", -6900)
            #expect(Array(inResources[82..<94]) == words)
            #expect(Array(inResources[102..<104]) == [0, 32])
            #expect(Array(inResources[118..<120]) == [0x19, 1])
            let inData = Array(forks.data.dropFirst(12).prefix(120))
            #expect(Array(inData[0..<2]) == [0, 15])
            #expect(zip(inData, inResources).enumerated().filter { $1.0 != $1.1 }.map(\.offset) == [69, 82])
        }
    }

    @Test("A saved job keeps the icon of its application for another driver")
    func keepsIcon() throws {
        let icon = Data(repeating: 0x5A, count: 64)
        let first = StyleWriterPrintFile.Driver(name: "A", nbpType: "A", record: StyleWriterPrintFile.Model.styleWriter.record)
        let job = (
            data: StyleWriterPrintFile().dataFork(),
            resources: StyleWriterPrintFile.resourceFork(
                title: "T", user: "U", pages: 0, driver: first, record: first.record, icon: icon
            )
        )
        let forks = StyleWriterPrintFile.forks(job, for: StyleWriterPrintFile.Model.styleWriter.driver)
        #expect(ResourceFork.getResource(from: forks.resources, type: "ics#", id: 131).map { Data($0) } == icon)
        #expect(ResourceFork.getResource(from: forks.resources, type: "PREC", id: 124)?.first == 14)
    }

    @Test("A printer with a password says so", .timeLimit(.minutes(5)))
    func password() async throws {
        try await withServer(password: "secret") { driver, printer, link, _ in
            try await #expect(driver.status(of: printer, over: link).text == "Shared by a Mac, needs a password")
            var file = StyleWriterPrintFile()
            try file.appendText("Hello")
            await #expect(throws: GrayShareClientError.passwordRequired) {
                try await driver.send(file.job(title: "T"), to: printer, over: link, status: nil, progress: nil)
            }
        }
    }

    private func withServer(
        password: String?,
        resources: [GrayShareSpoolResource] = GrayShareServerConfiguration.defaultDriverResources,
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
            node: serverNode, configuration: GrayShareServerConfiguration(
                printerName: "StyleWriter", password: password, driverResources: resources
            )
        ) { continuation.yield($0.asReceivedPrintJob()) }
        let address = try await server.start()
        let socket = try await clientNode.openSocket()
        try await body(
            StyleWriterPrinterDriver(), address, PrinterLink(io: socket, localAddress: socket.address), received
        )
        await server.stop()
    }
}
