// ASPProtocolAuditTests.swift
// Targeted regression tests for ASP/ATP/AFP wire-edge and reply-socket audit fixes.

import Testing
import Foundation
import AppleTalkCore
import AFPProtocol
import Utilities
@testable import AFPServer

/// Minimal in-memory `AppleTalkDatagramIO` recording every transmitted DDP datagram.
private actor AuditASPIO: AppleTalkDatagramIO {
    private var incoming: [AppleTalkDatagram] = []
    private var waiters: [CheckedContinuation<AppleTalkDatagram?, Never>] = []
    private(set) var sent: [(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)] = []
    private var nextSentWaiterID: UInt64 = 0
    private var sentWaiters: [(id: UInt64, minCount: Int, cont: CheckedContinuation<Bool, Never>)] = []
    private var closed = false

    func open(interface: String, promiscuous: Bool) async throws { _ = (interface, promiscuous) }
    func setLocalAddress(network: UInt16, node: UInt8) async throws { _ = (network, node) }
    func close() async {
        closed = true
        for w in waiters { w.resume(returning: nil) }
        waiters.removeAll()
        for w in sentWaiters { w.cont.resume(returning: sent.count >= w.minCount) }
        sentWaiters.removeAll()
    }

    func inject(_ datagram: AppleTalkDatagram) {
        if !waiters.isEmpty {
            waiters.removeFirst().resume(returning: datagram)
        } else {
            incoming.append(datagram)
        }
    }

    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {
        sent.append((destination, sourceSocket, protocolType, payload))
        notifySentWaiters()
    }

    func sendDDPBatch(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payloads: [Data]) async throws {
        for payload in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload)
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

    func clearSent() {
        sent.removeAll()
    }
}

/// Minimal in-memory `AFPServerSession` for direct `AFPSessionHandler` wire tests.
private actor AuditAFPSession: AFPServerSession {
    nonisolated let sessionID: UInt8 = 1
    nonisolated let clientDescription: String = "audit-test"
    nonisolated let sessionOrigin: AFPSessionOrigin = .localLAN
    nonisolated let supportsAFP3: Bool
    nonisolated let maxReplyQuantum: Int = 65_536
    nonisolated let transportKind: AFPTransportKind = .tcp
    private var queue: [AFPIncomingCommand] = []
    private(set) var responses: [AFPServerResponse] = []

    init(supportsAFP3: Bool = true) {
        self.supportsAFP3 = supportsAFP3
    }

    func enqueue(_ payload: Data, writeData: Data? = nil) {
        let code = payload.first ?? 0
        queue.append(AFPIncomingCommand(commandCode: code, payload: payload, writeData: writeData))
    }

    func receiveCommand() async throws -> AFPIncomingCommand {
        guard !queue.isEmpty else { throw CancellationError() }
        return queue.removeFirst()
    }

    func sendResponse(_ response: AFPServerResponse) async throws {
        responses.append(response)
    }

    func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
    func sendAttention(_ flags: UInt16) async throws {}
    func close() async {}
}

@Suite("ASP/ATP/AFP Protocol Wire Audit Regression Tests")
struct ASPProtocolAuditTests {

    @Test("ASPServer.responsePackets stamps CmdResult in packet 0 userBytes only (Ch. 11 Figs. 11-12/11-13)")
    func responsePacketsUserBytesOnlyOnPacketZero() {
        let payload = Data(repeating: 0xAB, count: kATPMaxPayloadSize * 3 + 10)
        let packets = ASPServer.responsePackets(transactionID: 0x1234, errorCode: -5019, payload: payload)
        #expect(packets.count == 4)

        let expectedUB0 = UInt32(bitPattern: Int32(-5019))
        for (seq, pkt) in packets.enumerated() {
            #expect(pkt.count >= 8)
            let ub = UInt32(pkt[4]) << 24 | UInt32(pkt[5]) << 16 | UInt32(pkt[6]) << 8 | UInt32(pkt[7])
            if seq == 0 {
                #expect(ub == expectedUB0)
            } else {
                #expect(ub == 0, "Packet \(seq) userBytes must be 0 per Inside AppleTalk Ch. 11 Figs. 11-12/11-13")
            }
        }
    }

    @Test("ASPServer.handleTickle refreshes session without emitting ATP TResp (Ch. 11 p. 11-35, .XPP 0xaa0)")
    func inboundTickleDoesNotEmitTResp() async throws {
        let io = AuditASPIO()
        let timing = ASPServerTiming(tickleInterval: .seconds(30), maintenanceTimeout: .seconds(120))
        let server = try await ASPServer(
            name: "AuditASP",
            interface: "ltoudp",
            localNode: 1,
            network: 100,
            timing: timing,
            ioFactory: { io }
        )
        let sessionTask = Task<(any AFPServerSession)?, Never> {
            for await s in server.incomingSessions { return s }
            return nil
        }
        try await server.startListening()
        defer { Task { await server.stopListening() } }

        // Open session from workstation 100.42:130 with WSS = 130
        let openUB: UInt32 = (UInt32(ASPConstants.functionOpen) << 24) | (UInt32(130) << 16) | UInt32(ASPConstants.version)
        let openReq = ATPPacketBuilder.requestPacket(transactionID: 0x0010, userBytes: openUB, payload: Data(), exactlyOnce: true, bitmap: 0x01)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 130,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: openReq
        ))

        let opened = await io.waitForSent(count: 1)
        try #require(opened)
        let openReply = try #require(await io.sent.first)
        try #require(openReply.payload.count >= 8)
        let sessionID = openReply.payload[5]
        _ = await sessionTask.value
        await io.clearSent()

        // Inject workstation SPTickle (func 5, ALO 0x40, bitmap 0x00)
        let tickleUB: UInt32 = (UInt32(ASPConstants.functionTickle) << 24) | (UInt32(sessionID) << 16)
        let tickleReq = ATPPacketBuilder.requestPacket(transactionID: 0x0011, userBytes: tickleUB, payload: Data(), exactlyOnce: false, bitmap: 0x00)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 131,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: tickleReq
        ))

        try await Task.sleep(for: .milliseconds(100))
        let sentAfterTickle = await io.sent
        #expect(sentAfterTickle.isEmpty, "ASPServer MUST NOT emit an ATP TResp to inbound SPTickle")

        await server.stopListening()
    }

    @Test("The end of one session leaves the unanswered commands of the workstation's other session alone")
    func closeForgetsOnlyOneSession() async throws {
        let io = AuditASPIO()
        let server = try await ASPServer(
            name: "TwoSessions", interface: "ltoudp", localNode: 1, network: 100,
            timing: ASPServerTiming(tickleInterval: .seconds(30), maintenanceTimeout: .seconds(120)), ioFactory: { io }
        )
        var sessions = server.incomingSessions.makeAsyncIterator()
        try await server.startListening()
        func request(_ function: UInt8, _ second: UInt8, _ low: UInt16, tid: UInt16, socket: UInt8, _ payload: Data = Data()) async {
            await io.inject(AppleTalkDatagram(
                sourceNet: 100, sourceNode: 42, sourceSocket: socket,
                destinationNet: 100, destinationNode: 1, destinationSocket: 250, protocolType: DDPConstants.protocolATP,
                payload: ATPPacketBuilder.requestPacket(
                    transactionID: tid, userBytes: UInt32(function) << 24 | UInt32(second) << 16 | UInt32(low),
                    payload: payload, exactlyOnce: true, bitmap: 1
                )
            ))
        }
        var opened: [any AFPServerSession] = []
        for socket in [UInt8(130), 131] {
            await request(ASPConstants.functionOpen, socket, UInt16(ASPConstants.version), tid: 1, socket: socket)
            opened.append(try #require(await sessions.next()))
        }
        // A command of the second session is being carried out when the first session closes.
        await request(ASPConstants.functionCommand, opened[1].sessionID, 0, tid: 7, socket: 131, Data([0x10, 0]))
        _ = try await opened[1].receiveCommand()
        await request(ASPConstants.functionClose, opened[0].sessionID, 0, tid: 8, socket: 130)
        #expect(await io.waitForSent(count: 3))
        // Its repeat must not be carried out again.
        await request(ASPConstants.functionCommand, opened[1].sessionID, 0, tid: 7, socket: 131, Data([0x10, 0]))
        await request(ASPConstants.functionCommand, opened[1].sessionID, 1, tid: 9, socket: 131, Data([0x11, 0]))
        #expect(try await opened[1].receiveCommand().commandCode == 0x11)
        await server.stopListening()
    }

    @Test("The nodes of one peer share a limit for open sessions, and a session without a login ends")
    func sessionLimits() async throws {
        let io = AuditASPIO()
        let server = try await ASPServer(
            name: "Limits", interface: "ltoudp", localNode: 1, network: 100,
            timing: ASPServerTiming(tickleInterval: .seconds(3600), maintenanceTimeout: .seconds(3600)), ioFactory: { io }
        )
        await server.setPeerChecks(
            origin: { $0?.network == 100 ? .localLAN : .p2pTrusted(peerID: "peer", displayName: "Peer") },
            // Only what this node sends came over the peer's link.
            arrivedOverLink: { $0.source.node != 99 }
        )
        var sessions = server.incomingSessions.makeAsyncIterator()
        try await server.startListening()
        /// The session ID in the reply, or zero if there is none left.
        func open(network: UInt16, node: UInt8, tid: UInt16, sentBefore: Int) async -> UInt8 {
            await io.inject(AppleTalkDatagram(
                sourceNet: network, sourceNode: node, sourceSocket: 130,
                destinationNet: 100, destinationNode: 1, destinationSocket: 250, protocolType: DDPConstants.protocolATP,
                payload: ATPPacketBuilder.requestPacket(
                    transactionID: tid,
                    userBytes: UInt32(ASPConstants.functionOpen) << 24 | 130 << 16 | UInt32(ASPConstants.version),
                    payload: Data(), exactlyOnce: true, bitmap: 1
                )
            ))
            #expect(await io.waitForSent(count: sentBefore + 1))
            // ATP header (8 bytes): the second user byte is the session ID, the last two are the error.
            let reply = await io.sent[sentBefore].payload
            return reply[reply.startIndex + 6] == 0 ? reply[reply.startIndex + 5] : 0
        }
        var count = 0
        func open(_ network: UInt16, _ node: UInt8) async -> Bool {
            count += 1
            return await open(network: network, node: node, tid: UInt16(count), sentBefore: count - 1) != 0
        }
        for index in 0..<32 { #expect(await open(5000, UInt8(1 + index / 4))) }
        #expect(await !open(5000, 50))
        #expect(await open(100, 42), "another computer still gets a session")
        #expect(await open(5000, 99), "a stranger with the peer's number does not use up the peer's sessions")

        var opened: [any AFPServerSession] = []
        for _ in 0..<34 { opened.append(try #require(await sessions.next())) }
        #expect(opened[0].isOriginVerified && !opened[33].isOriginVerified)
        await opened[0].noteLogin(true)
        await server.maintainSessions(now: .now + .seconds(601))
        for session in opened.dropFirst() {
            await #expect(throws: (any Error).self) { try await session.receiveCommand() }
        }
        #expect(await open(5000, 50), "their places are free again")
        let waiting = Task { try await opened[0].receiveCommand() }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await server.stopListening()
    }

    @Test("ASPServer.sendTickle emits bitmap 0x00 (Ch. 11 p. 11-35, .XPP 0x488)")
    func serverTickleUsesZeroBitmap() async throws {
        let io = AuditASPIO()
        let timing = ASPServerTiming(tickleInterval: .milliseconds(50), maintenanceTimeout: .seconds(15))
        let server = try await ASPServer(
            name: "AuditASP",
            interface: "ltoudp",
            localNode: 1,
            network: 100,
            timing: timing,
            ioFactory: { io }
        )
        let sessionTask = Task<(any AFPServerSession)?, Never> {
            for await s in server.incomingSessions { return s }
            return nil
        }
        try await server.startListening()
        defer { Task { await server.stopListening() } }

        let openUB: UInt32 = (UInt32(ASPConstants.functionOpen) << 24) | (UInt32(130) << 16) | UInt32(ASPConstants.version)
        let openReq = ATPPacketBuilder.requestPacket(transactionID: 0x0020, userBytes: openUB, payload: Data(), exactlyOnce: true, bitmap: 0x01)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 130,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: openReq
        ))
        try #require(await io.waitForSent(count: 1))
        _ = await sessionTask.value

        // Wait for server's periodic Tickle
        let gotTickle = await io.waitForSent(count: 2)
        try #require(gotTickle)
        let sent = await io.sent
        let tickle = try #require(sent.first { $0.payload.count >= 8 && ($0.payload[0] & 0xC0) == 0x40 && $0.payload[4] == ASPConstants.functionTickle })
        #expect(tickle.payload[0] == 0x40, "Server Tickle must be ATP ALO (0x40)")
        #expect(tickle.payload[1] == 0x00, "Server Tickle must carry bitmap 0x00 (numOfBuffs = 0)")
        #expect(tickle.destination == AppleTalkAddress(network: 100, node: 42, socket: 130))

        await server.stopListening()
    }

    @Test("ASPServer ALO request (XO=0) with colliding TID is not served stale XO cached reply (Ch. 9 p. 9-25)")
    func aloRequestDoesNotHitXOCache() async throws {
        let io = AuditASPIO()
        let server = try await ASPServer(
            name: "AuditASP",
            interface: "ltoudp",
            localNode: 1,
            network: 100,
            ioFactory: { io }
        )
        let sessionTask = Task<(any AFPServerSession)?, Never> {
            for await s in server.incomingSessions { return s }
            return nil
        }
        try await server.startListening()
        defer { Task { await server.stopListening() } }

        let openUB: UInt32 = (UInt32(ASPConstants.functionOpen) << 24) | (UInt32(130) << 16) | UInt32(ASPConstants.version)
        let openReq = ATPPacketBuilder.requestPacket(transactionID: 0x0030, userBytes: openUB, payload: Data(), exactlyOnce: true, bitmap: 0x01)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 130,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: openReq
        ))
        let session = try #require(await sessionTask.value)
        let sessionID = session.sessionID

        // 1. Send XO command with TID 0x5555 and reply with "FIRST"
        let cmdUB1: UInt32 = (UInt32(ASPConstants.functionCommand) << 24) | (UInt32(sessionID) << 16) | 1
        let xoReq = ATPPacketBuilder.requestPacket(transactionID: 0x5555, userBytes: cmdUB1, payload: Data([0x10]), exactlyOnce: true, bitmap: 0x01)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 130,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: xoReq
        ))
        let cmd1 = try await session.receiveCommand()
        #expect(cmd1.commandCode == 0x10)
        try await session.sendResponse(.success(Data("FIRST".utf8)))
        await io.clearSent()

        // 2. Send ALO (XO=0) command with the SAME TID 0x5555 -> MUST NOT return cached "FIRST"
        let cmdUB2: UInt32 = (UInt32(ASPConstants.functionCommand) << 24) | (UInt32(sessionID) << 16) | 2
        let aloReq = ATPPacketBuilder.requestPacket(transactionID: 0x5555, userBytes: cmdUB2, payload: Data([0x11]), exactlyOnce: false, bitmap: 0x01)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 130,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: aloReq
        ))
        let cmd2 = try await session.receiveCommand()
        #expect(cmd2.commandCode == 0x11)
        try await session.sendResponse(.success(Data("SECOND".utf8)))

        let sent = await io.sent
        #expect(sent.count == 1)
        #expect(sent.first?.payload.dropFirst(8) == Data("SECOND".utf8))

        await server.stopListening()
    }

    @Test("A command dropped because too many wait is taken when the Mac repeats it, and a repeated OpenSess gets the same session")
    func droppedCommandIsTakenLater() async throws {
        let io = AuditASPIO()
        let server = try await ASPServer(name: "AuditASP", interface: "ltoudp", localNode: 1, network: 100, ioFactory: { io })
        let sessionTask = Task<(any AFPServerSession)?, Never> {
            for await s in server.incomingSessions { return s }
            return nil
        }
        try await server.startListening()
        defer { Task { await server.stopListening() } }
        func inject(_ payload: Data) async {
            await io.inject(AppleTalkDatagram(
                sourceNet: 100, sourceNode: 42, sourceSocket: 130,
                destinationNet: 100, destinationNode: 1, destinationSocket: 250,
                protocolType: DDPConstants.protocolATP, payload: payload
            ))
        }
        let open = ATPPacketBuilder.requestPacket(
            transactionID: 0x0040, userBytes: ATPHeader.userBytes(ASPConstants.functionOpen, 130, 1, 0),
            payload: Data(), exactlyOnce: true, bitmap: 1
        )
        await inject(open)
        let session = try #require(await sessionTask.value)
        try #require(await io.waitForSent(count: 1))

        func command(_ number: UInt8) -> Data {
            ATPPacketBuilder.requestPacket(
                transactionID: 0x5000 + UInt16(number),
                userBytes: ATPHeader.userBytes(ASPConstants.functionCommand, session.sessionID, 0, number),
                payload: Data([number]), exactlyOnce: true, bitmap: 1
            )
        }
        // 64 commands may wait; the 65th is dropped.
        for number in 1...65 as ClosedRange<UInt8> { await inject(command(number)) }
        // The repeated OpenSess is answered after all of them were taken.
        await inject(open)
        try #require(await io.waitForSent(count: 2))
        let sent = await io.sent
        #expect(sent[1].payload == sent[0].payload)

        for number in 1...64 as ClosedRange<UInt8> {
            #expect(try await session.receiveCommand().commandCode == number)
            try await session.sendResponse(.success(Data()))
        }
        await inject(command(65))
        #expect(try await session.receiveCommand().commandCode == 65)
        await server.stopListening()
    }

    @Test("An OpenSess naming an ASP version other than 0x0100 gets aspBadVersNum and no session (Ch. 11 p. 11-27)")
    func openSessionWithWrongVersionIsRefused() async throws {
        let io = AuditASPIO()
        let server = try await ASPServer(name: "AuditASP", interface: "ltoudp", localNode: 1, network: 100, ioFactory: { io })
        try await server.startListening()
        defer { Task { await server.stopListening() } }
        // `04 01 00 00` also reads as a PAP OpenConn; `04 82 02 00` names version 0x0200.
        let refused = [ATPHeader.userBytes(ASPConstants.functionOpen, 1, 0, 0), ATPHeader.userBytes(ASPConstants.functionOpen, 130, 2, 0)]
        for (index, userBytes) in refused.enumerated() {
            await io.inject(AppleTalkDatagram(
                sourceNet: 100, sourceNode: 42, sourceSocket: 130,
                destinationNet: 100, destinationNode: 1, destinationSocket: 250,
                protocolType: DDPConstants.protocolATP,
                payload: ATPPacketBuilder.requestPacket(
                    transactionID: UInt16(index + 1), userBytes: userBytes, payload: Data(), exactlyOnce: true, bitmap: 1
                )
            ))
            try #require(await io.waitForSent(count: index + 1))
            let reply = try #require(ATPHeader(data: await io.sent[index].payload))
            #expect(Int16(bitPattern: UInt16(reply.userBytes & 0xFFFF)) == ASPConstants.errorBadVersNum)
            #expect(reply.userBytes >> 16 == 0)
        }
        #expect(await server.sessionIDs.isEmpty)
        await server.stopListening()
    }

    @Test("An OpenSess never gets the kept reply of a command with the same transaction ID")
    func openSessionDoesNotGetCommandReply() async throws {
        let io = AuditASPIO()
        let server = try await ASPServer(name: "AuditASP", interface: "ltoudp", localNode: 1, network: 100, ioFactory: { io })
        let sessionTask = Task<(any AFPServerSession)?, Never> {
            for await s in server.incomingSessions { return s }
            return nil
        }
        try await server.startListening()
        defer { Task { await server.stopListening() } }
        func inject(id: UInt16, userBytes: UInt32) async {
            await io.inject(AppleTalkDatagram(
                sourceNet: 100, sourceNode: 42, sourceSocket: 130,
                destinationNet: 100, destinationNode: 1, destinationSocket: 250,
                protocolType: DDPConstants.protocolATP,
                payload: ATPPacketBuilder.requestPacket(
                    transactionID: id, userBytes: userBytes, payload: Data([1]), exactlyOnce: true, bitmap: 1
                )
            ))
        }
        let open = ATPHeader.userBytes(ASPConstants.functionOpen, 130, 1, 0)
        await inject(id: 1, userBytes: open)
        let session = try #require(await sessionTask.value)
        await inject(id: 2, userBytes: ATPHeader.userBytes(ASPConstants.functionCommand, session.sessionID, 0, 1))
        _ = try await session.receiveCommand()
        try await session.sendResponse(.success(Data("SECRET".utf8)))
        try #require(await io.waitForSent(count: 2))

        await inject(id: 2, userBytes: open)
        try #require(await io.waitForSent(count: 3))
        let reply = try #require(ATPHeader(data: await io.sent[2].payload))
        #expect(reply.payload.isEmpty)
        await server.stopListening()
    }

    @Test("ASPServer WriteContinue honors STS immediate retransmit and sends TRel to TResp.source (Ch. 9 p. 9-23)")
    func writeContinueSTSandTRelSourceRouting() async throws {
        let io = AuditASPIO()
        let server = try await ASPServer(
            name: "AuditASP",
            interface: "ltoudp",
            localNode: 1,
            network: 100,
            ioFactory: { io }
        )
        let sessionTask = Task<(any AFPServerSession)?, Never> {
            for await s in server.incomingSessions { return s }
            return nil
        }
        try await server.startListening()
        defer { Task { await server.stopListening() } }

        let openUB: UInt32 = (UInt32(ASPConstants.functionOpen) << 24) | (UInt32(130) << 16) | UInt32(ASPConstants.version)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 130,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP,
            payload: ATPPacketBuilder.requestPacket(transactionID: 0x0040, userBytes: openUB, payload: Data(), exactlyOnce: true, bitmap: 0x01)
        ))
        let session = try #require(await sessionTask.value)
        let sessionID = session.sessionID
        // Wait for OpenSessReply to be transmitted before clearing recorded sent frames.
        try #require(await io.waitForSent(count: 1))
        await io.clearSent()

        // Inject FPWrite (reqCount = 600 bytes -> 2 ATP packets, bitmap = 0x03)
        let fpWrite = Data([0x21, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x58])
        var writePayload = Data([0x00, UInt8(fpWrite.count)])
        writePayload.append(fpWrite)
        let writeUB: UInt32 = (UInt32(ASPConstants.functionWrite) << 24) | (UInt32(sessionID) << 16) | 1
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 140,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP,
            payload: ATPPacketBuilder.requestPacket(transactionID: 0x0041, userBytes: writeUB, payload: writePayload, exactlyOnce: true, bitmap: 0x01)
        ))

        let receiveTask = Task { try await session.receiveCommand() }
        // Wait for first WriteContinue (bitmap = 0x03) sent to WSS (socket 130)
        try #require(await io.waitForSent(count: 1))
        let wc1 = try #require(await io.sent.first)
        try #require(wc1.payload.count >= 8)
        #expect(wc1.destination == AppleTalkAddress(network: 100, node: 42, socket: 130))
        #expect(wc1.payload[1] == 0x03)
        let wcTID = (UInt16(wc1.payload[2]) << 8) | UInt16(wc1.payload[3])

        // Responder replies from a distinct ATP responding socket (155) with packet 0 + STS bit (0x88)!
        let part0 = Data(repeating: 0x41, count: kATPMaxPayloadSize)
        var resp0 = Data([0x80 | ATPPacketBuilder.sendTransmissionStatusBit, 0, UInt8(wcTID >> 8), UInt8(wcTID & 0xFF), 0, 0, 0, 0])
        resp0.append(part0)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 155,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: resp0
        ))

        // STS triggers an immediate second WriteContinue with bitmap 0x02 (use generous event-driven
        // deadline so loaded 3-core CI runners never flake, and require bounds before indexing).
        try #require(await io.waitForSent(count: 2), "STS bit must trigger WriteContinue resend")
        let sentAfterSTS = await io.sent
        try #require(sentAfterSTS.count >= 2)
        let wc2 = sentAfterSTS[1]
        try #require(wc2.payload.count >= 8)
        #expect(wc2.payload[1] == 0x02, "Resent WriteContinue must ask only for missing packet 1 (bitmap 0x02)")

        // Send final packet 1 with EOM from responder socket 155
        let part1 = Data(repeating: 0x42, count: 600 - kATPMaxPayloadSize)
        var resp1 = Data([0x80 | ATPPacketBuilder.endOfMessageBit, 1, UInt8(wcTID >> 8), UInt8(wcTID & 0xFF), 0, 0, 0, 0])
        resp1.append(part1)
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 42, sourceSocket: 155,
            destinationNet: 100, destinationNode: 1, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP, payload: resp1
        ))

        let cmd = try await receiveTask.value
        #expect(cmd.writeData == part0 + part1)

        // After the reply, TRel goes to TResp.source (socket 155), not to the WSS (socket 130)
        try await session.sendResponse(AFPServerResponse(errorCode: 0, payload: Data()))
        try #require(await io.waitForSent(count: 4))
        let trel = await io.sent[3]
        try #require(trel.payload.count >= 1)
        #expect(trel.payload[0] == ATPPacketBuilder.releaseControl)
        #expect(trel.destination == AppleTalkAddress(network: 100, node: 42, socket: 155))

        await server.stopListening()
    }

    @Test("AFPServer rejects negative FPRead offset/reqCount and overflowing FPWriteExt without crashing")
    func afpReadWriteBoundsAndOverflowSafety() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("proto-audit-afp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fileURL = tmpDir.appendingPathComponent("test.bin")
        try Data("hello world".utf8).write(to: fileURL)

        let vol = LocalFilesystemVolume(name: "AuditVol", volumeID: 1, rootPath: tmpDir)
        let config = AFPServerConfig(serverName: "AuditServer", allowGuest: true, volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)])
        let shared = AFPServerSharedState(users: config.users, volumes: [vol], volumeAccess: config.volumeAccess)
        let session = AuditAFPSession(supportsAFP3: true)
        let handler = AFPSessionHandler(session: session, id: 1, config: config, volumes: [vol], shared: shared)

        func sendCmd(_ payload: Data, writeData: Data? = nil) async throws -> AFPServerResponse {
            await session.enqueue(payload, writeData: writeData)
            await handler.runPending()
            return try #require(await session.responses.last)
        }

        // Login as guest (AFP 3.2)
        var loginPayload = Data([0x12]) // FPLogin
        for s in ["AFP3.2", "No User Authent"] {
            loginPayload.append(UInt8(s.utf8.count))
            loginPayload.append(contentsOf: s.utf8)
        }
        let loginResp = try await sendCmd(loginPayload)
        #expect(loginResp.errorCode == 0)

        // OpenVol (bitmap 0x0021 includes kFPVolIDBit 0x0020 + kFPVolAttributeBit 0x0001)
        var openVol = Data([0x18, 0x00, 0x00, 0x21])
        openVol.append(UInt8("AuditVol".utf8.count))
        openVol.append(contentsOf: "AuditVol".utf8)
        let openVolResp = try await sendCmd(openVol)
        #expect(openVolResp.errorCode == 0)

        // OpenFork read/write on test.bin (dirID=2)
        var openFork = Data([0x1A, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x03, 0x02])
        openFork.append(UInt8("test.bin".utf8.count))
        openFork.append(contentsOf: "test.bin".utf8)
        let forkResp = try await sendCmd(openFork)
        #expect(forkResp.errorCode == 0)
        try #require(forkResp.payload.count >= 4)
        let forkRef = forkResp.payload.readUInt16(at: 2)

        func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
        func be64(_ v: UInt64) -> [UInt8] { (0..<8).reversed().map { UInt8((v >> ($0 * 8)) & 0xFF) } }

        // 1. FPRead with negative offset (-1) -> must return kFPParamErr (-5019), NOT trap in UInt64(offset)
        var negOffsetRead = Data([0x1B, 0x00])
        negOffsetRead.append(contentsOf: be16(forkRef))
        negOffsetRead.append(contentsOf: be32(UInt32(bitPattern: Int32(-1))))
        negOffsetRead.append(contentsOf: be32(10))
        let r1 = try await sendCmd(negOffsetRead)
        #expect(r1.errorCode == AFPResultCode.paramErr.rawValue)

        // 2. FPRead with negative reqCount (-1) -> must return kFPParamErr (-5019), NOT allocate NSUIntegerMax
        var negCountRead = Data([0x1B, 0x00])
        negCountRead.append(contentsOf: be16(forkRef))
        negCountRead.append(contentsOf: be32(0))
        negCountRead.append(contentsOf: be32(UInt32(bitPattern: Int32(-1))))
        let r2 = try await sendCmd(negCountRead)
        #expect(r2.errorCode == AFPResultCode.paramErr.rawValue)

        // 3. FPWriteExt with offset = Int64.max - 5 and 6 bytes -> must return kFPParamErr (-5019), NOT overflow trap
        var overflowWrite = Data([0x3D, 0x00])
        overflowWrite.append(contentsOf: be16(forkRef))
        overflowWrite.append(contentsOf: be64(UInt64(bitPattern: Int64.max - 5)))
        overflowWrite.append(contentsOf: be64(6))
        let r3 = try await sendCmd(overflowWrite, writeData: Data(repeating: 0x55, count: 6))
        #expect(r3.errorCode == AFPResultCode.paramErr.rawValue)

        // 4. FPMapID with UID 0xFFFF_FFFE (-2 nobody) -> must return kFPItemNotFound, NOT WASI trap
        var mapID = Data([0x15, 0x01])
        mapID.append(contentsOf: be32(0xFFFF_FFFE))
        let r4 = try await sendCmd(mapID)
        #expect(r4.errorCode == AFPResultCode.itemNotFound.rawValue)

        // 5. FPGetSessionToken with idLen = 0xFFFF_FFFF -> must return kFPParamErr
        var badToken = Data([0x40, 0x00, 0x00, 0x01])
        badToken.append(contentsOf: be32(0xFFFF_FFFF))
        let r5 = try await sendCmd(badToken)
        #expect(r5.errorCode == AFPResultCode.paramErr.rawValue)

        // 6. Sliced Data (startIndex != 0) on handleFlushFork / handleCloseFork must not trap
        let paddedFlushFork = Data([0xFF, 0xFF, 0x0B, 0x00] + be16(forkRef))
        let slicedFlushFork = paddedFlushFork.dropFirst(2)
        #expect(slicedFlushFork.startIndex == 2)
        let r6 = try await sendCmd(slicedFlushFork)
        #expect(r6.errorCode == 0)

        let paddedCloseFork = Data([0xFF, 0x04, 0x00] + be16(forkRef))
        let r7 = try await sendCmd(paddedCloseFork.dropFirst(1))
        #expect(r7.errorCode == 0)
    }
}

@Suite("AppleShare server name lookups")
struct ASPNameLookupTests {
    @Test("A lookup that a router passed on is answered")
    func forwardedLookup() async throws {
        let io = AuditASPIO()
        let server = try await ASPServer(name: "Files", interface: "en0", localNode: 1, network: 100, ioFactory: { io })
        await server.registerNBP(object: "Files")
        try await server.startListening()
        defer { Task { await server.stopListening() } }
        var lookup = NBPBuilder.lookupPacket(
            object: "Files", type: "AFPServer", zone: "Lab", id: 7, address: .init(network: 300, node: 42, socket: 130)
        )
        lookup[0] = NBPConstants.fwdReq << 4 | 1
        await io.inject(AppleTalkDatagram(
            sourceNet: 100, sourceNode: 254, sourceSocket: 2, destinationNet: 100, destinationNode: 1, destinationSocket: 2,
            protocolType: DDPConstants.protocolNBP, payload: lookup
        ))
        try #require(await io.waitForSent(count: 1))
        let reply = try #require(await io.sent.first)
        #expect(reply.destination == AppleTalkAddress(network: 300, node: 42, socket: 130))
        #expect(NBPParser.parseLookupReply(reply.payload).first?.object == "Files")
    }
}
