// LPRServerTests.swift
// PAPProtocolTests
//
// Comprehensive unit tests and end-to-end TCP loopback tests for the
// RFC 1179 LPR/LPD virtual print server (Issue #62).

import Foundation
import Testing
@testable import PAPProtocol
#if !os(WASI)
import NIOCore
import NIOPosix
#endif

// MARK: - Mock Print Output Backend

private final class MockPrintOutputBackend: PrintJobOutputBackend, @unchecked Sendable {
    struct RecordedCall: Equatable, Sendable {
        let data: Data
        let title: String?
        let mode: PrintOutputMode
    }

    private let lock = NSLock()
    private var calls: [RecordedCall] = []

    func process(data: Data, title: String?, receivedAt: Date, mode: PrintOutputMode) throws -> PrintOutputResult {
        lock.withLock {
            calls.append(RecordedCall(data: data, title: title, mode: mode))
        }
        return PrintOutputResult(
            outputURL: URL(fileURLWithPath: "/tmp/mock/\(title ?? "job").pdf"),
            format: "PDF",
            detail: "Mock saved \(title ?? "job").pdf"
        )
    }

    var recordedCalls: [RecordedCall] {
        lock.withLock { calls }
    }
}

private final class LPRJobCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [LPRReceivedJob] = []

    func append(_ job: LPRReceivedJob) {
        lock.withLock { jobs.append(job) }
    }

    var all: [LPRReceivedJob] {
        lock.withLock { jobs }
    }
}

// MARK: - Minimal NIO TCP Client for Loopback Testing

#if !os(WASI)
private final class RawTCPAccumulator: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let lock = NSLock()
    private var received = Data()
    private var eof = false
    private var waiters: [(minBytes: Int, waitForEOF: Bool, cont: CheckedContinuation<Data, Error>)] = []

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buf = unwrapInboundIn(data)
        guard let bytes = buf.readBytes(length: buf.readableBytes), !bytes.isEmpty else { return }
        let satisfied = lock.withLock { () -> [(Data, CheckedContinuation<Data, Error>)] in
            received.append(contentsOf: bytes)
            return popSatisfiedLocked()
        }
        for (chunk, cont) in satisfied {
            cont.resume(returning: chunk)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let channelEvent = event as? ChannelEvent, case .inputClosed = channelEvent {
            markEOF()
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        markEOF()
    }

    private func markEOF() {
        let satisfied = lock.withLock { () -> [(Data, CheckedContinuation<Data, Error>)] in
            guard !eof else { return [] }
            eof = true
            var ready = popSatisfiedLocked()
            // Resume any remaining waiters with whatever bytes arrived before EOF
            let remaining = waiters
            waiters.removeAll()
            for w in remaining {
                let chunk = received
                received.removeAll()
                ready.append((chunk, w.cont))
            }
            return ready
        }
        for (chunk, cont) in satisfied {
            cont.resume(returning: chunk)
        }
    }

    func readExact(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            let immediate: Data? = lock.withLock {
                if received.count >= count {
                    let chunk = Data(received.prefix(count))
                    received.removeFirst(count)
                    return chunk
                }
                if eof {
                    let chunk = received
                    received.removeAll()
                    return chunk
                }
                waiters.append((minBytes: count, waitForEOF: false, cont: cont))
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
            }
        }
    }

    func readToEOF() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            let immediate: Data? = lock.withLock {
                if eof {
                    let chunk = received
                    received.removeAll()
                    return chunk
                }
                waiters.append((minBytes: Int.max, waitForEOF: true, cont: cont))
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
            }
        }
    }

    private func popSatisfiedLocked() -> [(Data, CheckedContinuation<Data, Error>)] {
        var ready: [(Data, CheckedContinuation<Data, Error>)] = []
        var stillWaiting: [(minBytes: Int, waitForEOF: Bool, cont: CheckedContinuation<Data, Error>)] = []
        for w in waiters {
            if w.waitForEOF {
                if eof {
                    let chunk = received
                    received.removeAll()
                    ready.append((chunk, w.cont))
                } else {
                    stillWaiting.append(w)
                }
            } else if received.count >= w.minBytes {
                let chunk = Data(received.prefix(w.minBytes))
                received.removeFirst(w.minBytes)
                ready.append((chunk, w.cont))
            } else {
                stillWaiting.append(w)
            }
        }
        waiters = stillWaiting
        return ready
    }
}

private struct LoopbackLPRClient {
    let group: MultiThreadedEventLoopGroup
    let channel: any Channel
    let accumulator: RawTCPAccumulator

    static func connect(port: UInt16) async throws -> LoopbackLPRClient {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let acc = RawTCPAccumulator()
        do {
            let bootstrap = ClientBootstrap(group: group)
                .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .channelInitializer { ch in
                    ch.eventLoop.makeCompletedFuture {
                        try ch.pipeline.syncOperations.addHandler(acc)
                    }
                }
            let ch = try await bootstrap.connect(host: "127.0.0.1", port: Int(port)).get()
            return LoopbackLPRClient(group: group, channel: ch, accumulator: acc)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
    }

    func send(_ data: Data) async throws {
        var buf = channel.allocator.buffer(capacity: data.count)
        buf.writeBytes(data)
        try await channel.writeAndFlush(buf).get()
    }

    func halfCloseWrite() async throws {
        try await channel.close(mode: .output).get()
    }

    func readAck() async throws -> UInt8 {
        let d = try await accumulator.readExact(1)
        return d.first ?? 0xFF
    }

    func readAllUntilEOF() async throws -> Data {
        try await accumulator.readToEOF()
    }

    func close() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }
}
#endif

// MARK: - Test Suite

@Suite("RFC 1179 LPR Virtual Print Server Tests")
struct LPRServerTests {

    // MARK: - 1. Protocol Command & Subcommand Parsing

    @Test("Daemon command parsing: 0x01..0x05, CRLF tolerance, and invalid opcodes")
    func testDaemonCommandParsing() {
        #expect(LPRDaemonCommand.parse(Data([0x01] + Array("lp".utf8))) == .printWaitingJobs(queue: "lp"))
        #expect(LPRDaemonCommand.parse(Data([0x02] + Array("laserwriter\r".utf8))) == .receiveJob(queue: "laserwriter"))
        #expect(LPRDaemonCommand.parse(Data([0x02])) == .receiveJob(queue: ""))
        #expect(
            LPRDaemonCommand.parse(Data([0x03] + Array("lp eric 42".utf8)))
                == .sendQueueStateShort(queue: "lp", list: ["eric", "42"])
        )
        #expect(
            LPRDaemonCommand.parse(Data([0x04] + Array("raw".utf8)))
                == .sendQueueStateLong(queue: "raw", list: [])
        )
        #expect(
            LPRDaemonCommand.parse(Data([0x05] + Array("lp root 101 102".utf8)))
                == .removeJobs(queue: "lp", agent: "root", list: ["101", "102"])
        )
        #expect(LPRDaemonCommand.parse(Data()) == nil)
        #expect(LPRDaemonCommand.parse(Data([0x09, 0x6C, 0x70])) == nil)
    }

    @Test("Receive subcommand parsing: abort, control file, fixed & 0-length data file")
    func testReceiveSubcommandParsing() {
        #expect(LPRReceiveSubcommand.parse(Data([0x01])) == .abortJob)
        #expect(LPRReceiveSubcommand.parse(Data([0x01, 0x0D])) == .abortJob)

        #expect(
            LPRReceiveSubcommand.parse(Data([0x02] + Array("128 cfA001mac9".utf8)))
                == .receiveControlFile(byteCount: 128, fileName: "cfA001mac9")
        )
        // Also tolerate an optional leading space after the opcode byte
        #expect(
            LPRReceiveSubcommand.parse(Data([0x02] + Array(" 64 cfA002mac8\r".utf8)))
                == .receiveControlFile(byteCount: 64, fileName: "cfA002mac8")
        )
        #expect(
            LPRReceiveSubcommand.parse(Data([0x03] + Array("4096 dfA001mac9".utf8)))
                == .receiveDataFile(byteCount: 4096, fileName: "dfA001mac9")
        )
        #expect(
            LPRReceiveSubcommand.parse(Data([0x03] + Array("0 dfA001mac9".utf8)))
                == .receiveDataFile(byteCount: 0, fileName: "dfA001mac9")
        )

        // Malformed subcommands
        #expect(LPRReceiveSubcommand.parse(Data([0x02] + Array("-5 cfA001".utf8))) == nil)
        #expect(LPRReceiveSubcommand.parse(Data([0x03] + Array("notanumber dfA001".utf8))) == nil)
        #expect(LPRReceiveSubcommand.parse(Data([0x03] + Array("100".utf8))) == nil)
        #expect(LPRReceiveSubcommand.parse(Data([0x07] + Array("10 foo".utf8))) == nil)
    }

    // MARK: - 2. Control File Parsing (H, P, J, N, f/l/o, U, MacRoman)

    @Test("Control file parser extracts H, P, J, N, C, L, T, U, and f/l/o print directives")
    func testControlFileParsing() {
        let cfText = [
            "Hmac9.local",
            "Peric",
            "JQuarterly Report",
            "NReport.ps",
            "CClassicMac",
            "Leric",
            "TAnnual Summary",
            "ldfA001mac9.local",
            "odfA002mac9.local",
            "fdfA003mac9.local",
            "UdfA001mac9.local",
        ].joined(separator: "\n") + "\n"

        let cf = LPRControlFile.parse(Data(cfText.utf8))
        #expect(cf.host == "mac9.local")
        #expect(cf.user == "eric")
        #expect(cf.jobName == "Quarterly Report")
        #expect(cf.sourceFileName == "Report.ps")
        #expect(cf.className == "ClassicMac")
        #expect(cf.bannerUser == "eric")
        #expect(cf.prTitle == "Annual Summary")
        #expect(cf.unlinks == ["dfA001mac9.local"])
        #expect(cf.printDirectives == [
            LPRPrintDirective(format: "l", fileName: "dfA001mac9.local"),
            LPRPrintDirective(format: "o", fileName: "dfA002mac9.local"),
            LPRPrintDirective(format: "f", fileName: "dfA003mac9.local"),
        ])

        // MacRoman fallback (0x8E = 'é' in MacRoman)
        var macRomanCF = Data("HQuadra800\r\nPAkira\r\nJCaf".utf8)
        macRomanCF.append(0x8E)
        macRomanCF.append(contentsOf: " Menu\r\n".utf8)
        let parsedMR = LPRControlFile.parse(macRomanCF)
        #expect(parsedMR.host == "Quadra800")
        #expect(parsedMR.user == "Akira")
        #expect(parsedMR.jobName == "Café Menu")
    }

    // MARK: - 3. Deterministic State Machine Tests

    @Test("State machine handles control + fixed data file delivered 1 byte at a time")
    func testStateMachineFragmentedFixedJob() {
        var sm = LPRSessionStateMachine()
        let cfBytes = Data("Hmac81\nPeric\nJLetter to Mom\nNLetter.ps\nldfA001mac81\n".utf8)
        let psBytes = Data("%!PS-Adobe-2.0\n%%Title: (Letter to Mom)\nshowpage\n%%EOF\n".utf8)

        var wire = Data()
        wire.append(0x02)
        wire.append(contentsOf: "laserwriter\n".utf8)
        wire.append(0x02)
        wire.append(contentsOf: "\(cfBytes.count) cfA001mac81\n".utf8)
        wire.append(cfBytes)
        wire.append(0x00)
        wire.append(0x03)
        wire.append(contentsOf: "\(psBytes.count) dfA001mac81\n".utf8)
        wire.append(psBytes)
        wire.append(0x00)

        var allActions: [LPRSessionAction] = []
        for byte in wire {
            allActions.append(contentsOf: sm.feed(Data([byte])))
        }
        allActions.append(contentsOf: sm.finishEOF())

        // Expect 5 ACKs: receiveJob, receiveControlFile header, controlFile body, receiveDataFile header, dataFile body
        let ackCount = allActions.filter { $0 == .sendAck }.count
        #expect(ackCount == 5)

        let emitted = allActions.compactMap { action -> LPRCompletedRawJob? in
            if case .emitJob(let job) = action { return job }
            return nil
        }
        #expect(emitted.count == 1)
        #expect(emitted[0].queue == "laserwriter")
        #expect(emitted[0].dataFileName == "dfA001mac81")
        #expect(emitted[0].data == psBytes)
        #expect(emitted[0].controlFile?.host == "mac81")
        #expect(emitted[0].controlFile?.user == "eric")
        #expect(emitted[0].controlFile?.jobName == "Letter to Mom")
        #expect(allActions.last == .closeConnection)
    }

    @Test("State machine supports data file BEFORE control file and 0-length EOF streaming")
    func testStateMachineZeroLengthEOFStreaming() {
        var sm = LPRSessionStateMachine()
        let cfBytes = Data("HPowerMac7100\nPalice\nJApple LPR Stream\nldfA012pm7100\n".utf8)
        let psBytes = Data("%!PS-Adobe-3.0\n%%Title: (Streamed Doc)\n100 100 moveto (Hi) show\nshowpage\n%%EOF\n".utf8)

        #expect(sm.feed(Data([0x02] + Array("lp\n".utf8))) == [.sendAck])
        #expect(sm.feed(Data([0x02] + Array("\(cfBytes.count) cfA012pm7100\n".utf8))) == [.sendAck])
        #expect(sm.feed(cfBytes + Data([0x00])) == [.sendAck])

        // 0-length data file header -> ACK, then stream chunks until EOF
        #expect(sm.feed(Data([0x03] + Array("0 dfA012pm7100\n".utf8))) == [.sendAck])
        #expect(sm.feed(Data(psBytes.prefix(20))) == [])
        #expect(sm.feed(Data(psBytes.dropFirst(20))) == [])

        let eofActions = sm.finishEOF()
        #expect(eofActions.contains(.sendAck))
        #expect(eofActions.contains(.closeConnection))
        let emitted = eofActions.compactMap { action -> LPRCompletedRawJob? in
            if case .emitJob(let j) = action { return j }
            return nil
        }
        #expect(emitted.count == 1)
        #expect(emitted[0].data == psBytes)
        #expect(emitted[0].controlFile?.jobName == "Apple LPR Stream")

        // Second finishEOF is a safe no-op
        #expect(sm.finishEOF().isEmpty)
    }

    @Test("State machine abort subcommand (0x01) discards buffered control and data files")
    func testStateMachineAbortDiscardsJob() {
        var sm = LPRSessionStateMachine()
        let cfBytes = Data("Hmac9\nPeric\nJAborted Doc\n".utf8)
        let psBytes = Data("%!PS-Adobe-2.0\nshowpage\n".utf8)

        #expect(sm.feed(Data([0x02] + Array("lp\n".utf8))) == [.sendAck])
        #expect(sm.feed(Data([0x02] + Array("\(cfBytes.count) cfA001\n".utf8))) == [.sendAck])
        #expect(sm.feed(cfBytes + Data([0x00])) == [.sendAck])
        #expect(sm.feed(Data([0x03] + Array("\(psBytes.count) dfA001\n".utf8))) == [.sendAck])
        #expect(sm.feed(psBytes + Data([0x00])) == [.sendAck])

        // Abort!
        #expect(sm.feed(Data([0x01, 0x0A])) == [.sendAck])

        let eofActions = sm.finishEOF()
        #expect(eofActions == [.closeConnection])
    }

    @Test("State machine queue status (0x03 / 0x04), print waiting (0x01), and invalid terminator NAK")
    func testStateMachineQueueStatusAndErrors() {
        // Short status
        var smShort = LPRSessionStateMachine()
        #expect(
            smShort.feed(Data([0x03] + Array("laserwriter\n".utf8)))
                == [.sendQueueStatus(queue: "laserwriter", long: false, list: []), .closeConnection]
        )

        // Long status
        var smLong = LPRSessionStateMachine()
        #expect(
            smLong.feed(Data([0x04] + Array("laserwriter eric\n".utf8)))
                == [.sendQueueStatus(queue: "laserwriter", long: true, list: ["eric"]), .closeConnection]
        )

        // Print waiting jobs
        var smWait = LPRSessionStateMachine()
        #expect(smWait.feed(Data([0x01] + Array("lp\n".utf8))) == [.sendAck, .closeConnection])

        // Non-zero terminator byte after data file -> NAK + close
        var smBadTerm = LPRSessionStateMachine()
        #expect(smBadTerm.feed(Data([0x02] + Array("lp\n".utf8))) == [.sendAck])
        #expect(smBadTerm.feed(Data([0x03] + Array("4 dfA001\n".utf8))) == [.sendAck])
        #expect(smBadTerm.feed(Data([0x41, 0x42, 0x43, 0x44, 0xFF])) == [.sendNak, .closeConnection])
    }

    // MARK: - 4. End-to-End TCP Loopback Tests (Ephemeral Port + Mock PrintOutputBackend)

    #if !os(WASI)
    @Test("End-to-end TCP loopback: fixed-size job feeds mock PrintOutputBackend with full metadata")
    func testLoopbackFixedSizeJobToMockBackend() async throws {
        let mockBackend = MockPrintOutputBackend()
        let collector = LPRJobCollector()
        let outputMode = PrintOutputMode.savePDF(directory: URL(fileURLWithPath: "/tmp/aftertalk-lpr-mock"))

        let server = LPRServer(
            configuration: LPRServerConfiguration(
                printerName: "Loopback LaserWriter",
                bindHost: "127.0.0.1",
                port: 0
            ),
            onJobReceived: { job in
                collector.append(job)
                _ = try? mockBackend.process(
                    data: job.data,
                    title: job.title,
                    receivedAt: job.receivedAt,
                    mode: outputMode
                )
            }
        )
        let port = try await server.start()
        #expect(port > 0)

        let psDoc = Data("""
        %!PS-Adobe-2.0
        %%Title: (DSC Fallback Title)
        %%Creator: LaserWriter 8.6.5
        %%For: Eric
        %%Pages: 1
        %%EndComments
        %%Page: 1 1
        showpage
        %%EOF
        """.utf8)
        let controlFile = Data("Hmac9.local\nPeric\nJMac OS 9 Memo\nNMemo.ps\nldfA001mac9.local\n".utf8)

        let client = try await LoopbackLPRClient.connect(port: port)
        do {
            // 1. Receive job on queue "laserwriter"
            try await client.send(Data([0x02] + Array("laserwriter\n".utf8)))
            #expect(try await client.readAck() == 0x00)

            // 2. Control file
            try await client.send(Data([0x02] + Array("\(controlFile.count) cfA001mac9.local\n".utf8)))
            #expect(try await client.readAck() == 0x00)
            try await client.send(controlFile + Data([0x00]))
            #expect(try await client.readAck() == 0x00)

            // 3. Data file
            try await client.send(Data([0x03] + Array("\(psDoc.count) dfA001mac9.local\n".utf8)))
            #expect(try await client.readAck() == 0x00)
            try await client.send(psDoc + Data([0x00]))
            #expect(try await client.readAck() == 0x00)

            await client.close()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }

        // Wait for async job delivery
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline && mockBackend.recordedCalls.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }

        let jobs = collector.all
        #expect(jobs.count == 1)
        #expect(jobs[0].queue == "laserwriter")
        #expect(jobs[0].title == "Mac OS 9 Memo")
        #expect(jobs[0].user == "eric")
        #expect(jobs[0].host == "mac9.local")
        #expect(jobs[0].userHostDisplay == "eric@mac9.local")
        #expect(jobs[0].data == psDoc)
        #expect(jobs[0].metadata.creator == "LaserWriter 8.6.5")

        let calls = mockBackend.recordedCalls
        #expect(calls.count == 1)
        #expect(calls[0].title == "Mac OS 9 Memo")
        #expect(calls[0].data == psDoc)
        #expect(calls[0].mode == outputMode)

        await server.stop()
    }

    @Test("End-to-end TCP loopback: 0-length streaming data file until EOF (Apple LaserWriter 8.5.1+)")
    func testLoopbackZeroLengthEOFStream() async throws {
        let mockBackend = MockPrintOutputBackend()
        let collector = LPRJobCollector()
        let outputMode = PrintOutputMode.savePostScript(directory: URL(fileURLWithPath: "/tmp/aftertalk-lpr-stream"))

        let server = LPRServer(
            configuration: LPRServerConfiguration(
                printerName: "StreamWriter",
                bindHost: "127.0.0.1",
                port: 0
            ),
            onJobReceived: { job in
                collector.append(job)
                _ = try? mockBackend.process(
                    data: job.data,
                    title: job.title,
                    receivedAt: job.receivedAt,
                    mode: outputMode
                )
            }
        )
        let port = try await server.start()

        // > 24 KB PostScript payload streamed in chunks with count = 0
        var psString = "%!PS-Adobe-2.0\n%%Title: (Streamed Poster)\n%%Pages: 1\n%%EndComments\n"
        for i in 0..<400 {
            psString += "72 \(700 - (i % 50) * 12) moveto (LPR Zero-Length Stream Line \(i) — 0123456789ABCDEF) show\n"
        }
        psString += "showpage\n%%EOF\n"
        let psData = Data(psString.utf8)
        let cfData = Data("HQuadra800\nPmacuser\nNPoster.ps\nodfA007q800\n".utf8)

        let client = try await LoopbackLPRClient.connect(port: port)
        do {
            try await client.send(Data([0x02] + Array("lp\n".utf8)))
            #expect(try await client.readAck() == 0x00)

            try await client.send(Data([0x02] + Array("\(cfData.count) cfA007q800\n".utf8)))
            #expect(try await client.readAck() == 0x00)
            try await client.send(cfData + Data([0x00]))
            #expect(try await client.readAck() == 0x00)

            // 0-length data file subcommand
            try await client.send(Data([0x03] + Array("0 dfA007q800\n".utf8)))
            #expect(try await client.readAck() == 0x00)

            // Stream in 3 chunks, then half-close write side and await server's final 0x00 ACK
            let chunkSize = 8192
            var offset = 0
            while offset < psData.count {
                let end = min(psData.count, offset + chunkSize)
                try await client.send(Data(psData[offset..<end]))
                offset = end
            }
            try await client.halfCloseWrite()
            #expect(try await client.readAck() == 0x00)
            await client.close()
        } catch {
            await client.close()
            await server.stop()
            throw error
        }

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline && mockBackend.recordedCalls.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }

        let jobs = collector.all
        #expect(jobs.count == 1)
        #expect(jobs[0].data == psData)
        // Control file had no J line, so title falls back to PostScript %%Title:
        #expect(jobs[0].title == "Streamed Poster")
        #expect(jobs[0].userHostDisplay == "macuser@Quadra800")
        #expect(mockBackend.recordedCalls.count == 1)
        #expect(mockBackend.recordedCalls[0].data == psData)

        await server.stop()
    }

    @Test("End-to-end TCP loopback: data file before control file, queue status (0x03/0x04), print waiting (0x01), and abort")
    func testLoopbackStatusWaitAbortAndReverseOrder() async throws {
        let collector = LPRJobCollector()
        let server = LPRServer(
            configuration: LPRServerConfiguration(
                printerName: "AfterTalk Virtual LW",
                bindHost: "127.0.0.1",
                port: 0
            ),
            onJobReceived: { job in
                collector.append(job)
            }
        )
        let port = try await server.start()

        // 1. Short queue status (0x03)
        let cShort = try await LoopbackLPRClient.connect(port: port)
        try await cShort.send(Data([0x03] + Array("lp\n".utf8)))
        let shortReply = String(decoding: try await cShort.readAllUntilEOF(), as: UTF8.self)
        await cShort.close()
        #expect(shortReply.contains("AfterTalk Virtual LW is ready"))
        #expect(shortReply.contains("no entries"))

        // 2. Long queue status (0x04)
        let cLong = try await LoopbackLPRClient.connect(port: port)
        try await cLong.send(Data([0x04] + Array("laserwriter\n".utf8)))
        let longReply = String(decoding: try await cLong.readAllUntilEOF(), as: UTF8.self)
        await cLong.close()
        #expect(longReply.contains("AfterTalk Virtual LW (laserwriter) is ready"))
        #expect(longReply.contains("no entries"))

        // 3. Print waiting jobs (0x01)
        let cWait = try await LoopbackLPRClient.connect(port: port)
        try await cWait.send(Data([0x01] + Array("lp\n".utf8)))
        #expect(try await cWait.readAck() == 0x00)
        await cWait.close()

        // 4. Aborted job must NOT be delivered
        let cAbort = try await LoopbackLPRClient.connect(port: port)
        let dummyPS = Data("%!PS-Adobe-2.0\nshowpage\n".utf8)
        try await cAbort.send(Data([0x02] + Array("lp\n".utf8)))
        #expect(try await cAbort.readAck() == 0x00)
        try await cAbort.send(Data([0x03] + Array("\(dummyPS.count) dfA099mac\n".utf8)))
        #expect(try await cAbort.readAck() == 0x00)
        try await cAbort.send(dummyPS + Data([0x00]))
        #expect(try await cAbort.readAck() == 0x00)
        try await cAbort.send(Data([0x01, 0x0A])) // Abort!
        #expect(try await cAbort.readAck() == 0x00)
        await cAbort.close()

        // 5. Data file FIRST, control file SECOND
        let cRev = try await LoopbackLPRClient.connect(port: port)
        let revPS = Data("%!PS-Adobe-2.0\n%%Title: (Reverse Order)\nshowpage\n%%EOF\n".utf8)
        let revCF = Data("HPowerBookG3\nPclaire\nJReverse Order Job\nldfA002pbg3\n".utf8)
        try await cRev.send(Data([0x02] + Array("raw\n".utf8)))
        #expect(try await cRev.readAck() == 0x00)
        try await cRev.send(Data([0x03] + Array("\(revPS.count) dfA002pbg3\n".utf8)))
        #expect(try await cRev.readAck() == 0x00)
        try await cRev.send(revPS + Data([0x00]))
        #expect(try await cRev.readAck() == 0x00)
        try await cRev.send(Data([0x02] + Array("\(revCF.count) cfA002pbg3\n".utf8)))
        #expect(try await cRev.readAck() == 0x00)
        try await cRev.send(revCF + Data([0x00]))
        #expect(try await cRev.readAck() == 0x00)
        await cRev.close()

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline && collector.all.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }

        // Only the reverse-order job should exist; aborted job must be absent
        let jobs = collector.all
        #expect(jobs.count == 1)
        #expect(jobs[0].queue == "raw")
        #expect(jobs[0].title == "Reverse Order Job")
        #expect(jobs[0].userHostDisplay == "claire@PowerBookG3")
        #expect(jobs[0].data == revPS)

        // Verify real PrintOutputBackend.process(job: LPRReceivedJob, ...) writes exact .ps file
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-lpr-backend-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let out = try PrintOutputBackend.process(job: jobs[0], mode: .savePostScript(directory: tmpDir))
        #expect(out.format == "PostScript")
        #expect(out.outputURL != nil)
        #expect(try Data(contentsOf: out.outputURL!) == revPS)

        await server.stop()
    }

    @Test("LPRServer reports clear addressInUse error on port conflict")
    func testAddressInUseError() async throws {
        let server1 = LPRServer(configuration: LPRServerConfiguration(bindHost: "127.0.0.1", port: 0))
        let port = try await server1.start()

        let server2 = LPRServer(configuration: LPRServerConfiguration(bindHost: "127.0.0.1", port: port))
        do {
            _ = try await server2.start()
            Issue.record("Expected second LPRServer on same port to throw addressInUse")
        } catch let err as LPRServerError {
            #expect(err == .addressInUse(port: port))
            #expect(err.localizedDescription.contains("already in use"))
        }

        // Verify privilegedPortDenied error message is clear and actionable
        let privErr = LPRServerError.privilegedPortDenied(port: 515)
        #expect(privErr.localizedDescription.contains("515"))
        #expect(privErr.localizedDescription.contains("1515"))

        await server1.stop()
    }
    #endif
}
