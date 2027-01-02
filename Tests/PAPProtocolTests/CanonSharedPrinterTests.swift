import Foundation
import Synchronization
import TestSupport
import Testing
@testable import AppleTalkCore
@testable import PAPProtocol

/// Printing to a Canon printer that a Mac shares (printer notes §4.6).
@Suite struct CanonSharedPrinterTests {
    @Test("A shared BJC-4550 is found by its NBP type and has its own driver")
    func discovery() throws {
        let type = try #require(ClassicPrinterType.from(nbpType: "BJC-4550.Backgrounder"))
        #expect(type == .canonShared)
        #expect(ClassicPrinterType.from(cliToken: "bjc4550") == type)
        #expect(type.virtual == nil)
        #expect(try PrinterDrivers.driver(for: type) is CanonSharedPrinterDriver)
    }

    /// Two pages of text.
    private static func job() throws -> Data {
        var file = StyleWriterPrintFile(for: .canonShared)
        try file.appendText("one\u{0C}two")
        return file.job(title: "report")
    }

    @Test("The pages lie where the index says, each with a table of its ink")
    func spool() throws {
        let job = try Self.job()
        let file = try #require(StyleWriterPrintFile(dataFork: job))
        #expect(file.model == .canonShared)
        let spool = try CanonSpool(job: job)
        #expect(spool.data.prefix(512) == Data(count: 512))
        #expect(spool.pages.map(\.id) == [-8192, -7840, 0, 1, 2])
        #expect(number(spool.pages[0].data) == file.pages.map(\.count).max())
        #expect(number(spool.pages[2].data) == 2)
        var end = 512
        for (page, picture) in zip(spool.pages.dropFirst(3), file.pages) {
            let start = number(page.data.prefix(4))
            #expect(start == end)
            end = number(page.data.suffix(4))
            #expect(spool.data[start..<end] == picture)
            let ink = Data(spool.data[end..<(end + 53_056)])
            end += 53_056
            #expect(Array(ink.prefix(10)) == [0, 0, 0x0E, 0xE7, 0, 0, 0, 0, 0x0B, 0x90]) // Rows 0 to 3815, 2960 dots
            #expect(Array(ink[51_000..<51_024]) == [
                0, 0, 5, 0xBE, 0, 0, 0, 1, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0, 1, 0, 0, 0, 0, 0, 0,
            ])
        }
        #expect(end == spool.data.count)
    }

    @Test("The print record is as recorded from Canon's driver for US Letter, with the number of pages")
    func printRecord() throws {
        let record = try CanonSpool(job: Self.job()).names[0].data
        #expect(record.map { String(format: "%02x", $0) }.joined() == """
            00020000004800480000000002fb0250fff8fff70310025bb302052803fc0000000001680168000000000ee70b90016800500b40\
            000000000001010100000001270f0001010100000000000000000000000001060064000d00006a92063200020001270f0100a200\
            12200000010000000000000000000000
            """)
    }

    @Test("Rows with a color image are marked as such")
    func color() async throws {
        try await onOwnThreads {
            var image = RasterPage(width: 40, height: 40, dpiX: 72, dpiY: 72)
            for y in 0..<40 { for x in 0..<40 { image.setPixel(x: x, y: y, color: RasterColor(r: 200, g: 40, b: 90)) } }
            for color in [false, true] {
                var file = StyleWriterPrintFile(for: .canonShared)
                try file.appendImage(image, isSheet: false, color: color)
                let spool = try CanonSpool(job: file.job(title: "photo"))
                let ink = Data(spool.data.suffix(53_056))
                #expect(ink[5] == (color ? 255 : 0))
                #expect(Array(ink[51_006..<51_008]) == (color ? [0xFF, 0xFF] : [0, 1]))
            }
        }
    }

    @Test("Files that are no print jobs, or have too many pages, are refused")
    func invalidJob() throws {
        // A saved file with 501 empty pages, each a 0, a picture of 2 bytes and the offset of the page.
        var file = Data(StyleWriterPrintFile(for: .canonShared).dataFork())
        for _ in 0...500 {
            let start = UInt32(file.count)
            file.append(Data(count: 6))
            file.append(contentsOf: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: start >> UInt32($0)) })
        }
        file.replaceSubrange(2..<6, with: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: file.count >> $0) })
        file.replaceSubrange(10..<12, with: [1, 0xF5])
        #expect(StyleWriterPrintFile(dataFork: file)?.pages.count == 501)
        #expect(throws: CanonSharedPrinterDriver.Failure.invalidJob) { try CanonSpool(job: file) }
        #expect(throws: CanonSharedPrinterDriver.Failure.invalidJob) { try CanonSpool(job: Data("text".utf8)) }
    }

    @Test("The Mac gets the whole job in the recorded order, after the jobs before it", .timeLimit(.minutes(5)))
    func printsToMac() async throws {
        let job = try Self.job()
        try await withMac { driver, printer, link, mac in
            async let sent: Void = driver.send(
                job, to: printer, over: link, status: { mac.note($0) }, progress: { mac.noteProgress($0, $1) }
            )
            let connection = try await mac.listener.accept()
            let hello = try await message(from: connection)
            #expect(hello.count == 302)
            #expect(Array(hello.prefix(12)) == [0, 0, 1, 0] + [UInt8](repeating: 0, count: 8))
            #expect(hello.dropFirst(12).prefix(10).elementsEqual([9] + Array("AfterTalk".utf8)))
            #expect(hello.dropFirst(46).prefix(7).elementsEqual([6] + Array("report".utf8)))
            try await reply(jobsAhead: 2, on: connection)
            try await reply(jobsAhead: 1, on: connection)
            try await reply(jobsAhead: 0, on: connection)

            let spool = try CanonSpool(job: job)
            var data = Data()
            var next = try await message(from: connection)
            while next[2] == 0 {
                #expect(number(next[8..<12]) == next.count - 302 && next.count <= 302 + 3072)
                data.append(next.dropFirst(302))
                next = try await message(from: connection)
            }
            #expect(data == spool.data)
            #expect(Array(next[1...2]) == [1, 1])
            for resources in [spool.names, spool.pages] {
                let message = try await message(from: connection)
                #expect(Array(message[1...2]) == [1, 4])
                #expect(number(message[4..<8]) == resources.count)
                #expect(message.dropFirst(302) == CanonSpool.message(resources))
            }
            let check = try await message(from: connection)
            #expect(Array(check[1...2]) == [1, 0xFF] && number(check[4..<8]) == data.count)
            try await reply(jobsAhead: 0, on: connection)
            #expect(try await Array(message(from: connection)[1...2]) == [1, 2])
            try await sent
            #expect(mac.notes == ["Waiting for 2 other jobs", "Waiting for another job"])
            #expect(mac.progress == data.count)
        }
    }

    @Test("A Mac that can't store the job says why", .timeLimit(.minutes(5)))
    func fullDisk() async throws {
        let job = try Self.job()
        try await withMac { driver, printer, link, mac in
            let sent = Task { try await driver.send(job, to: printer, over: link, status: nil, progress: nil) }
            let connection = try await mac.listener.accept()
            _ = try await message(from: connection)
            try await reply(jobsAhead: 0, on: connection)
            try? await connection.sendAttention(code: 0, data: Data([0xFF, 0xDE])) // dskFulErr
            await #expect(throws: CanonSharedPrinterDriver.Failure.macError(-34)) { try await sent.value }
        }
    }

    @Test("A queue that doesn't move on ends the job instead of blocking other printers", .timeLimit(.minutes(5)))
    func stuckQueue() async throws {
        let job = try Self.job()
        try await withMac(answerWait: .milliseconds(200)) { driver, printer, link, mac in
            let sent = Task { try await driver.send(job, to: printer, over: link, status: nil, progress: nil) }
            let connection = try await mac.listener.accept()
            _ = try await message(from: connection)
            try await reply(jobsAhead: 1, on: connection)
            await #expect(throws: CanonSharedPrinterDriver.Failure.queueStuck) { try await sent.value }
        }
    }

    // MARK: - A pretend Mac

    private final class Mac: Sendable {
        let listener: ADSPListener
        private let state = Mutex((notes: [String](), progress: 0))

        init(listener: ADSPListener) { self.listener = listener }
        var notes: [String] { state.withLock { $0.notes } }
        var progress: Int { state.withLock { $0.progress } }
        func note(_ text: String) { state.withLock { $0.notes.append(text) } }
        func noteProgress(_ sent: Int, _ total: Int) { state.withLock { $0.progress = sent } }
    }

    private func withMac(
        answerWait: Duration = .seconds(60),
        _ body: (CanonSharedPrinterDriver, AppleTalkAddress, PrinterLink, Mac) async throws -> Void
    ) async throws {
        let hub = VirtualEthernet()
        defer { hub.closeAll() }
        let server = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x03, 0x00, 0x01])
        let client = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x03, 0x00, 0x02])
        defer {
            server.close()
            client.close()
        }
        let listening = try await server.openSocket()
        let listener = await ADSPListener.listen(on: listening)
        let socket = try await client.openSocket()
        try await body(
            CanonSharedPrinterDriver(answerWait: answerWait), listening.address, PrinterLink(io: socket, localAddress: socket.address),
            Mac(listener: listener)
        )
        await listener.close()
    }

    private func message(from connection: ADSPConnection) async throws -> Data {
        var message = Data()
        while true {
            let part = try #require(await connection.receive())
            message.append(part.data)
            if part.eom { return message }
        }
    }

    private func reply(jobsAhead: UInt8, on connection: ADSPConnection) async throws {
        var reply = Data(count: 302)
        reply[2] = 4
        reply[11] = jobsAhead
        try await connection.send(reply, eom: true)
    }

    private func number(_ bytes: Data) -> Int { bytes.reduce(0) { $0 << 8 | Int($1) } }
}
