// PAPWireAuditTests.swift
// Targeted regression tests for PAP, GrayShare, PCL3, and PostScriptFontConverter audit fixes.

import Testing
import Foundation
import AppleTalkCore
@testable import PAPProtocol

/// Single-socket-bound in-memory `AppleTalkDatagramIO` simulating `XPCDDPDatagramIO`.
private actor SingleSocketPAPIO: AppleTalkDatagramIO {
    nonisolated let isSingleSocketBound: Bool = true
    private let boundSocket: UInt8
    private var incoming: [AppleTalkDatagram] = []
    private var waiters: [CheckedContinuation<AppleTalkDatagram?, Never>] = []
    private(set) var sent: [(destination: AppleTalkAddress, sourceSocket: UInt8, payload: Data)] = []
    private var nextSentWaiterID: UInt64 = 0
    private var sentWaiters: [(id: UInt64, minCount: Int, cont: CheckedContinuation<Bool, Never>)] = []
    private var closed = false

    init(boundSocket: UInt8) {
        self.boundSocket = boundSocket
    }

    func open(interface: String, promiscuous: Bool) async throws {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func close() async {
        closed = true
        for w in waiters { w.resume(returning: nil) }
        waiters.removeAll()
        for w in sentWaiters { w.cont.resume(returning: sent.count >= w.minCount) }
        sentWaiters.removeAll()
    }

    func inject(_ datagram: AppleTalkDatagram) {
        // Simulates AfterTalkHelper's DDPHandler: only packets to `boundSocket` arrive.
        guard datagram.destinationSocket == boundSocket else { return }
        if !waiters.isEmpty {
            waiters.removeFirst().resume(returning: datagram)
        } else {
            incoming.append(datagram)
        }
    }

    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        _ = protocolType
        // Simulates XPCDDPDatagramIO: transmits strictly from `boundSocket`.
        sent.append((destination, boundSocket, payload))
        notifySentWaiters()
    }

    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        for p in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: p)
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        if !incoming.isEmpty { return incoming.removeFirst() }
        if closed { return nil }
        return await withCheckedContinuation { cont in
            if !incoming.isEmpty {
                cont.resume(returning: incoming.removeFirst())
            } else if closed {
                cont.resume(returning: nil)
            } else {
                waiters.append(cont)
            }
        }
    }

    private func notifySentWaiters() {
        var remaining: [(id: UInt64, minCount: Int, cont: CheckedContinuation<Bool, Never>)] = []
        for w in sentWaiters {
            if sent.count >= w.minCount {
                w.cont.resume(returning: true)
            } else {
                remaining.append(w)
            }
        }
        sentWaiters = remaining
    }

    private func timeoutSentWaiter(id: UInt64) {
        if let idx = sentWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = sentWaiters.remove(at: idx)
            waiter.cont.resume(returning: sent.count >= waiter.minCount)
        }
    }

    /// Event-driven wait for `sent.count >= count` (zero polling; woken immediately from `sendDDP`).
    func waitForSent(count: Int, timeout: Duration = .seconds(15)) async -> Bool {
        if sent.count >= count { return true }
        if closed { return false }
        nextSentWaiterID &+= 1
        let waiterID = nextSentWaiterID
        let timerTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.timeoutSentWaiter(id: waiterID)
        }
        let result = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            if sent.count >= count {
                cont.resume(returning: true)
            } else if closed {
                cont.resume(returning: false)
            } else {
                sentWaiters.append((waiterID, count, cont))
            }
        }
        timerTask.cancel()
        return result
    }
}

/// Event-driven single-value latch for `onJobReceived` callbacks without polling.
private actor JobPayloadLatch {
    private var payload: Data?
    private var waiters: [CheckedContinuation<Data?, Never>] = []

    func fulfill(_ data: Data) {
        payload = data
        for w in waiters { w.resume(returning: data) }
        waiters.removeAll()
    }

    private func timeout() {
        let current = payload
        for w in waiters { w.resume(returning: current) }
        waiters.removeAll()
    }

    func wait(timeout duration: Duration = .seconds(15)) async -> Data? {
        if let payload { return payload }
        let timerTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            await self?.timeout()
        }
        let result = await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            if let payload {
                cont.resume(returning: payload)
            } else {
                waiters.append(cont)
            }
        }
        timerTask.cancel()
        return result
    }
}

@Suite("PAP / GrayShare / PCL3 Protocol Audit Regression Tests")
struct PAPWireAuditTests {

    @Test("PAPServer over single-socket-bound IO advertises Rs == SLS and receives session traffic")
    func singleSocketBoundPAPServerSharesSLS() async throws {
        let io = SingleSocketPAPIO(boundSocket: 240)
        let cfg = PAPServerConfiguration(
            printerName: "SingleSockLW",
            slsSocket: 240,
            timing: PAPTiming(
                arbitrationDuration: .milliseconds(20),
                sendDataRetryInterval: .milliseconds(100),
                tickleInterval: .seconds(30),
                connectionTimeout: .seconds(20)
            )
        )
        let receivedLatch = JobPayloadLatch()
        let server = PAPServer(
            io: io,
            interface: "xpc-test",
            localAddress: AppleTalkAddress(network: 100, node: 5, socket: 240),
            ownsIO: false,
            configuration: cfg,
            onJobReceived: { job in
                Task { await receivedLatch.fulfill(job.data) }
            }
        )
        _ = try await server.start()
        defer { Task { await server.stop() } }

        // Client sends OpenConn(connID=7, rw=130, flowQuantum=1) to SLS 240
        let openConn = PAPWire.buildOpenConn(transactionID: 0x0100, connID: 7, workstationSocket: 130, flowQuantum: 1, waitTime: 0)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 9, sourceSocket: 130,
            destinationNet: 100, destinationNode: 5, destinationSocket: 240,
            protocolType: PAPConstants.ddpProtocolType, payload: openConn
        ))

        // Wait for OpenConnReply + initial SendData (require bounds before indexing!)
        try #require(await io.waitForSent(count: 2))
        let sent = await io.sent
        try #require(sent.count >= 2)
        let openReplyHdr = try #require(PAPATPHeader.parse(sent[0].payload))
        let openReply = try #require(PAPWire.parseOpenConnReply(openReplyHdr))
        #expect(openReply.result == .noError)
        #expect(openReply.serverSocket == 240, "Single-socket-bound PAPServer MUST advertise Rs == SLS (240)")

        let sendDataHdr = try #require(PAPATPHeader.parse(sent[1].payload))
        #expect(sendDataHdr.papFunction == .sendData)

        // Client replies with Data(EOF=true) addressed to Rs == 240, then waits event-driven
        // for the server's ATP TRel before sending CloseConn to Rs == 240.
        let dataPkts = PAPWire.buildDataPackets(
            transactionID: sendDataHdr.transactionID,
            connID: 7,
            payload: Data("%!PS\nshowpage\n".utf8),
            eof: true,
            maxPackets: 1
        )
        for dataPkt in dataPkts {
            await io.inject(AppleTalkDatagram(
                sourceNet: 100, sourceNode: 9, sourceSocket: 130,
                destinationNet: 100, destinationNode: 5, destinationSocket: 240,
                protocolType: PAPConstants.ddpProtocolType, payload: dataPkt
            ))
        }
        // Wait event-driven for the server to transmit ATP TRel acknowledging the XO SendData.
        try #require(await io.waitForSent(count: 3))
        let closeConn = PAPWire.buildCloseConn(transactionID: 0x0101, connID: 7)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 9, sourceSocket: 130,
            destinationNet: 100, destinationNode: 5, destinationSocket: 240,
            protocolType: PAPConstants.ddpProtocolType, payload: closeConn
        ))

        let receivedPayload = await receivedLatch.wait()
        #expect(receivedPayload == Data("%!PS\nshowpage\n".utf8))
        await server.stop()
    }

    @Test("PCL3Decoder handles extreme numeric params, huge rasterWidthPixels, and 0xFF delta-row chains without trapping")
    func pcl3MalformedWireInputsDoNotTrapOrHang() {
        let decoder = PCL3Decoder()
        // 1. 400-digit numeric parameter (Double.infinity) + huge relative moves + huge *r S in RGB/CMY/KCMY
        let hugeDigits = String(repeating: "9", count: 400)
        var malicious = Data()
        malicious.append(contentsOf: "\u{1B}E".utf8)
        malicious.append(contentsOf: "\u{1B}*p\(hugeDigits)X".utf8)
        malicious.append(contentsOf: "\u{1B}*p+\(hugeDigits)X".utf8)
        malicious.append(contentsOf: "\u{1B}*p\(hugeDigits)Y".utf8)
        malicious.append(contentsOf: "\u{1B}&a\(hugeDigits)H".utf8)
        malicious.append(contentsOf: "\u{1B}&a\(hugeDigits)V".utf8)
        malicious.append(contentsOf: "\u{1B}*r-4U".utf8) // KCMY 4-plane mode
        malicious.append(contentsOf: "\u{1B}*r999999999S".utf8) // Huge rasterWidthPixels
        malicious.append(contentsOf: "\u{1B}*r1A".utf8)
        malicious.append(contentsOf: "\u{1B}*b1W".utf8) // 1-byte plane
        malicious.append(0xFF)
        malicious.append(contentsOf: "\u{1B}*rB".utf8)
        malicious.append(0x09) // HT tab after huge cursorX

        let doc = decoder.decode(malicious)
        #expect(doc.pages.count >= 1)

        // 2. Pathological Method 3 & Method 9 0xFF continuation offset chains must cap cleanly
        var delta3: [UInt8] = [0x1F] // replaceCount=1, offset=31 (extended)
        delta3.append(contentsOf: repeatElement(0xFF, count: 1000))
        delta3.append(0x00)
        delta3.append(0xAA)
        let row3 = PCL3Decoder.decompressDeltaRow(delta3, seedRow: [])
        #expect(row3.count <= 65_536)

        var delta9: [UInt8] = [0xFF] // repeat, offset=3 (ext), count=31 (ext)
        delta9.append(contentsOf: repeatElement(0xFF, count: 1000))
        delta9.append(0x00)
        delta9.append(contentsOf: repeatElement(0xFF, count: 1000))
        delta9.append(0x00)
        delta9.append(0xBB)
        let row9 = PCL3Decoder.decompressCompressedDeltaRow(delta9, seedRow: [])
        #expect(row9.count <= 65_536)
    }

    @Test("PostScriptFontConverter rejects PFB segment lengths >= 0x8000_0000 cleanly")
    func pfbHighBitSegmentLengthDoesNotTrap() {
        let badPFB = Data([0x80, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0x41, 0x42])
        #expect(throws: PostScriptFontError.self) {
            _ = try PostScriptFontConverter.convertPFB(badPFB)
        }
    }

    @Test("GrayShare commitJob(cancel: true) sets cancelFlag byte at offset +4 (FUN_00001508)")
    func grayShareCancelFlagOffset() throws {
        func be32(_ v: UInt32) -> [UInt8] {
            [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        func readU32(_ d: Data, at off: Int) -> UInt32 {
            let b = d.startIndex + off
            return (UInt32(d[b]) << 24) | (UInt32(d[b + 1]) << 16) | (UInt32(d[b + 2]) << 8) | UInt32(d[b + 3])
        }
        func makeReq(_ op: GrayShareOpcode, txID: UInt32, payload: Data) -> Data {
            var msg = GrayShareRequestHeader(opcode: op.rawValue, txID: txID, payloadLength: UInt32(payload.count)).encode()
            msg.append(payload)
            return msg
        }

        var handler = GrayShareSessionHandler(
            configuration: GrayShareServerConfiguration(printerName: "StyleWriter"),
            sourceAddress: AppleTalkAddress(network: 100, node: 10, socket: 130)
        )
        let openRaw = handler.handleMessage(makeReq(.openRequest, txID: 1, payload: Data()))
        let openRes = try #require(openRaw)
        // openReply layout: 12B header + [version:u16][jobToken:u32][passwordRequired:u8][pad:u8]
        let jobToken = readU32(openRes.replyFrame, at: 14)

        let authPayload = Data(be32(jobToken) + [0, 0, 0, 0])
        let authRaw = handler.handleMessage(makeReq(.authenticateRequest, txID: 2, payload: authPayload))
        _ = try #require(authRaw)

        let startRaw = handler.handleMessage(makeReq(.getStatusRequest, txID: 3, payload: Data(be32(jobToken))))
        let startRes = try #require(startRaw)
        let spoolToken = readU32(startRes.replyFrame, at: 12)

        // Authentic cancel layout: [spoolToken: u32][cancelFlag=1: u8][pad=0: u8]
        let cancelPayload = Data(be32(spoolToken) + [1, 0])
        let cancelRaw = handler.handleMessage(makeReq(.commitJobRequest, txID: 4, payload: cancelPayload))
        let cancelRes = try #require(cancelRaw)
        #expect(cancelRes.committedJob == nil, "cancelFlag=1 at offset +4 must cancel the spool job")
    }
}
