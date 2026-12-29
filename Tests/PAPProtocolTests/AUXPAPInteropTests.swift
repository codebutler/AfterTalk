// AUXPAPInteropTests.swift
// PAPProtocolTests
//
// Spec-verified protocol & wire-loopback interoperability tests for Apple A/UX 3.1.1
// PAP printing (`atprint` / `lpr` -> LaserWriter spooler) over EtherTalk Phase 2.
//
// NOTE: These are deterministic protocol-spec and in-process EtherTalk Phase 2 loopback
// tests. They do NOT represent live hardware or Snow emulator execution.
//
// Authoritative specifications:
// - *Inside AppleTalk, Second Edition* (1990), Ch. 10 (PAP, pp. 10-1–10-21, Figs. 10-1–10-6)
//   and Ch. 14 (PostScript LaserWriter DSC 2.0, pp. 14-5–14-12)
// - `docs/reverse-engineering/05-printers.md`

import Foundation
import Testing
@testable import AppleTalkCore
@testable import PAPProtocol

@Suite("A/UX 3.1.1 PAP Printing Interop Tests", .timeLimit(.minutes(1)))
struct AUXPAPInteropTests {

    private final class VirtualEtherHub: @unchecked Sendable {
        private let lock = NSLock()
        private var nextID = 0
        private var ports: [(id: Int, device: QueuedFrameDevice)] = []

        func attach() -> QueuedFrameDevice {
            let myID = lock.withLock { nextID += 1; return nextID }
            let device = QueuedFrameDevice { [weak self] frame in
                guard let self else { return }
                let targets = self.lock.withLock {
                    self.ports.compactMap { $0.id == myID ? nil : $0.device }
                }
                for target in targets {
                    target.deliver(frame)
                }
            }
            lock.withLock { ports.append((myID, device)) }
            return device
        }
    }

    @Test("PAP SendStatus, OpenConn, PostScript job spooling (atprint/lpr), and unsequenced SeqNo=0 acceptance")
    func auxPAPStatusAndPrintLoopback() async throws {
        // 1. Verify legacy unsequenced SendData (SeqNo == 0, Inside AppleTalk Ch. 10 p. 10-11,
        //    used by older Unix/A/UX atprint & CAP papif spoolers) is accepted alongside 1..65535.
        #expect(PAPSequenceNumber.isAccepted(incoming: 0, expected: 1))
        #expect(PAPSequenceNumber.isAccepted(incoming: 0, expected: 42))
        #expect(PAPSequenceNumber.isAccepted(incoming: 1, expected: 1))
        #expect(!PAPSequenceNumber.isAccepted(incoming: 2, expected: 1))
        #expect(PAPSequenceNumber.next(after: UInt16.max) == 1)

        // 2. Full EtherTalk Phase 2 loopback: PAPServer (LaserWriter) <-> PAPClient (A/UX spooler)
        let hub = VirtualEtherHub()
        var limits = AppleTalkNode.Limits()
        limits.aarpProbeIntervalSeconds = 0.005

        let serverNode = AppleTalkNode(device: hub.attach(), mac: [0x02, 0xAA, 0xBB, 0x00, 0x31, 0x01], limits: limits)
        let clientNode = AppleTalkNode(device: hub.attach(), mac: [0x08, 0x00, 0x07, 0x00, 0x31, 0x02], limits: limits)

        _ = try await serverNode.start()
        _ = try await clientNode.start()
        defer {
            serverNode.close()
            clientNode.close()
        }

        let fastTiming = PAPTiming(
            openConnRetryInterval: .milliseconds(80),
            printerBusyRetryInterval: .milliseconds(80),
            arbitrationDuration: .milliseconds(30),
            sendDataRetryInterval: .milliseconds(150),
            tickleInterval: .seconds(5),
            connectionTimeout: .seconds(15),
            statusTimeout: .seconds(2),
            statusRetryInterval: .milliseconds(100),
            closeTimeout: .milliseconds(300)
        )

        let config = PAPServerConfiguration(
            printerName: "AUX-LaserWriter",
            printerType: .laserWriter,
            zone: "*",
            flowQuantum: 8,
            idleStatus: "status: idle",
            busyStatus: "status: busy; source: AppleTalk",
            timing: fastTiming
        )

        let receivedJob = AsyncStream<PAPReceivedJob>.makeStream()
        let server = PAPServer(node: serverNode, configuration: config) { job in
            receivedJob.continuation.yield(job)
        }
        let slsAddr = try await server.start()
        defer {
            Task { await server.stop() }
        }

        // Discover via NBP ("LaserWriter")
        let tuples = try await clientNode.lookup(object: "AUX-LaserWriter", type: "LaserWriter", zone: "*", timeout: .seconds(2))
        #expect(tuples.count == 1)
        let firstTuple = try #require(tuples.first)
        #expect(firstTuple.socket == slsAddr.socket)

        // Query status via PAP SendStatus -> Status
        let client = PAPClient(node: clientNode, timing: fastTiming)
        let status = try await client.getStatus(at: slsAddr)
        #expect(status == "status: idle")

        // Spool a PostScript job with DSC 2.0 comments (matching A/UX atprint / lpr)
        let postScriptJob = Data("""
            %!PS-Adobe-2.0
            %%Title: /etc/motd (A/UX 3.1.1)
            %%Creator: A/UX atprint
            %%Pages: 1
            %%EndComments
            /Courier findfont 12 scalefont setfont
            72 720 moveto (Apple A/UX 3.1.1 PAP Interop Test) show
            showpage
            %%EOF
            """.utf8)

        _ = try await client.openConnection(to: slsAddr)
        try await client.write(postScriptJob, eof: true)
        await client.close()

        // Verify the virtual LaserWriter received the exact PostScript job and parsed DSC metadata
        var jobIterator = receivedJob.stream.makeAsyncIterator()
        let job = try #require(await jobIterator.next())
        #expect(job.data == postScriptJob)
        #expect(job.metadata.title == "/etc/motd (A/UX 3.1.1)")
        #expect(job.metadata.creator == "A/UX atprint")

        await server.stop()
        clientNode.close()
        serverNode.close()
    }
}
