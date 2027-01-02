// ASPWriteContinueTests.swift
// The server side of an FPWrite's WriteContinue: one request for as many
// response packets as the buffer needs, gathered by ATP sequence number,
// and always addressed to the session's WSS (Inside AppleTalk Ch. 11 p. 11-33).

import Testing
import Foundation
import AppleTalkCore
import AFPProtocol
@testable import AFPServer

/// In-memory `AppleTalkDatagramIO` capturing transmitted DDP frames for ASP wire assertions.
private actor RecordingASPIO: AppleTalkDatagramIO {
    private var incoming: [AppleTalkDatagram] = []
    private var waiters: [CheckedContinuation<AppleTalkDatagram?, Never>] = []
    private(set) var sent: [(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)] = []
    private var sentWaiters: [CheckedContinuation<Void, Never>] = []
    private var closed = false

    func open(interface: String, promiscuous: Bool) async throws { _ = (interface, promiscuous) }
    func setLocalAddress(network: UInt16, node: UInt8) async throws { _ = (network, node) }
    func close() async {
        closed = true
        for w in waiters { w.resume(returning: nil) }
        waiters.removeAll()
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
        let w = sentWaiters
        sentWaiters.removeAll()
        for cont in w { cont.resume() }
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

    func waitForSentCount(_ count: Int, timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while sent.count < count {
            if ContinuousClock.now >= deadline { return false }
            await withCheckedContinuation { cont in
                if sent.count >= count {
                    cont.resume()
                } else {
                    sentWaiters.append(cont)
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(50))
                        await self?.wakeSentWaiters()
                    }
                }
            }
        }
        return true
    }

    private func wakeSentWaiters() {
        let w = sentWaiters
        sentWaiters.removeAll()
        for cont in w { cont.resume() }
    }
}

@Suite("ASP WriteContinue Tests")
struct ASPWriteContinueTests {
    typealias Response = ASPServerSessionImpl.WriteContinueResponse

    @Test("The request asks for enough packets for its buffer, at most eight")
    func testPacketBitmap() {
        #expect(ASPServer.packetBitmap(forBytes: 1) == 0x01)
        #expect(ASPServer.packetBitmap(forBytes: kATPMaxPayloadSize) == 0x01)
        #expect(ASPServer.packetBitmap(forBytes: kATPMaxPayloadSize + 1) == 0x03)
        #expect(ASPServer.packetBitmap(forBytes: 4608) == 0xFF)
        #expect(ASPServer.packetBitmap(forBytes: kATPMaxTransactionPayload) == 0xFF)
        #expect(ASPServer.packetBitmap(forBytes: 1 << 20) == 0xFF)
    }

    @Test("Packets arriving out of order are assembled by sequence number")
    func testAssemblesInOrder() {
        var response = Response(wanted: 0x07)
        _ = response.receive(sequence: 2, data: Data([5, 6]), isEOM: false)
        _ = response.receive(sequence: 0, data: Data([1, 2]), isEOM: false)
        #expect(!response.isComplete)
        #expect(response.missing == 0x02)
        // Every packet asked for: complete without EOM.
        #expect(response.receive(sequence: 1, data: Data([3, 4]), isEOM: false) == .complete)
        #expect(response.isComplete)
        #expect(response.data == Data([1, 2, 3, 4, 5, 6]))
    }

    @Test("End-of-message ends the response before the last packet asked for")
    func testEndOfMessage() {
        var response = Response(wanted: 0xFF)
        _ = response.receive(sequence: 0, data: Data([1]), isEOM: false)
        _ = response.receive(sequence: 1, data: Data([2]), isEOM: true)
        #expect(response.isComplete)
        #expect(response.missing == 0)
        #expect(response.data == Data([1, 2]))
    }

    @Test("A lost packet is the only one asked for again")
    func testMissing() {
        var response = Response(wanted: 0xFF)
        for seq in UInt8(0)..<8 where seq != 5 { _ = response.receive(sequence: seq, data: Data([seq]), isEOM: false) }
        #expect(!response.isComplete)
        #expect(response.missing == 0x20)
        // A duplicate, or a packet not asked for, changes nothing.
        #expect(response.receive(sequence: 3, data: Data([0xEE]), isEOM: false) == .ignored)
        #expect(response.receive(sequence: 5, data: Data([5]), isEOM: false) == .complete)
        #expect(response.data == Data(0..<8))
    }

    @Test("WriteContinue and TRel target WSS even when ASPWrite arrives from an ephemeral socket (Apple IIgs ProDOS16)")
    func testWriteContinueTargetsWSSNotEphemeralRequestSocket() async throws {
        // Inside AppleTalk, 2nd Ed., Ch. 11 p. 11-33:
        // SPWrtContinue sends an ATP-XO TReq to the WSS named in OpenSess (e.g. 0.127:131),
        // even when the workstation sends ASPWrite from a fresh per-request ephemeral socket
        // (e.g. 0.127:139 on Apple IIgs ProDOS16 / AppleShare Workstation), while the final
        // ASPWrite TResp must still reply to the ephemeral request socket (0.127:139).
        let io = RecordingASPIO()
        let aspServer = try await ASPServer(
            name: "AfterTalk IIgs",
            interface: "ltoudp",
            localNode: 44,
            network: 0,
            ioFactory: { io }
        )

        let sessionTask = Task<(any AFPServerSession)?, Never> {
            for await s in aspServer.incomingSessions {
                return s
            }
            return nil
        }
        try await aspServer.startListening()
        defer { Task { await aspServer.stopListening() } }

        let wssSocket: UInt8 = 131
        let openSessSourceSocket: UInt8 = 132
        let writeSourceSocket: UInt8 = 139

        // 1. Client sends ASPOpenSession from ephemeral socket 132 registering WSS = 131.
        let openATP = ATPPacketBuilder.requestPacket(
            transactionID: 3,
            userBytes: ASPPacketBuilder.openSessionUserBytes(wssSocket: wssSocket),
            payload: Data(),
            exactlyOnce: false,
            bitmap: 0x01
        )
        await io.inject(AppleTalkDatagram(
            sourceNet: 0, sourceNode: 127, sourceSocket: openSessSourceSocket,
            destinationNet: 0, destinationNode: 44, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP,
            payload: openATP
        ))

        let gotOpenReply = await io.waitForSentCount(1)
        #expect(gotOpenReply)
        let openReply = await io.sent[0]
        #expect(openReply.destination.socket == openSessSourceSocket)
        // OpenSess reply ATP user bytes: [SSS][sessionID][errHi][errLo]
        let sessionID = openReply.payload[5]
        #expect(sessionID != 0)

        let session = try #require(await sessionTask.value)

        // Start session.receiveCommand() so ASPServerSessionImpl initiates WriteContinue.
        let recvTask = Task<AFPIncomingCommand, any Error> {
            try await session.receiveCommand()
        }

        // 2. Client sends ASPWrite (func=6) carrying a 20-byte FPAddIcon (0xC0) command
        //    with BitmapSize = 128 bytes from ephemeral socket 139 (distinct from WSS 131).
        var fpAddIcon = Data(repeating: 0, count: 20)
        fpAddIcon[0] = 0xC0
        fpAddIcon[18] = 0x00
        fpAddIcon[19] = 0x80 // 128 bytes
        let writeATP = ATPPacketBuilder.requestPacket(
            transactionID: 10,
            userBytes: ASPPacketBuilder.commandUserBytes(function: .write, sessionID: sessionID, sequence: 0),
            payload: fpAddIcon,
            exactlyOnce: true,
            bitmap: 0x01
        )
        await io.inject(AppleTalkDatagram(
            sourceNet: 0, sourceNode: 127, sourceSocket: writeSourceSocket,
            destinationNet: 0, destinationNode: 44, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP,
            payload: writeATP
        ))

        // 3. Server MUST send WriteContinue (func=7) to WSS (131), NOT ephemeral socket 139!
        let gotWrtCont = await io.waitForSentCount(2)
        #expect(gotWrtCont)
        let wrtContFrame = await io.sent[1]
        #expect(wrtContFrame.destination.node == 127)
        #expect(wrtContFrame.destination.socket == wssSocket)
        #expect(wrtContFrame.payload.count >= 10)
        #expect(wrtContFrame.payload[4] == ASPPacketBuilder.FunctionCode.writeContinue.rawValue)
        let wrtContTID = UInt16(wrtContFrame.payload[2]) << 8 | UInt16(wrtContFrame.payload[3])

        // 4. Client replies to WriteContinue from WSS (131) with the 128-byte icon bitmap.
        let iconPayload = Data((0..<128).map { UInt8($0) })
        let wrtContResp = ATPPacketBuilder.responsePacket(
            transactionID: wrtContTID,
            sequenceNumber: 0,
            userBytes: 0,
            payload: iconPayload,
            endOfMessage: true
        )
        await io.inject(AppleTalkDatagram(
            sourceNet: 0, sourceNode: 127, sourceSocket: wssSocket,
            destinationNet: 0, destinationNode: 44, destinationSocket: 250,
            protocolType: DDPConstants.protocolATP,
            payload: wrtContResp
        ))

        // 5. The complete write data goes to AFP.
        let receivedCmd = try await recvTask.value
        #expect(receivedCmd.commandCode == 0xC0)
        #expect(receivedCmd.writeData == iconPayload)

        // 6. The ASPWrite response goes back to the ephemeral request socket (139). It must come before the
        //    TRel, or System 7.5.5 can freeze (docs/reverse-engineering/09-appletalk-core-aurp.md, section 5.3).
        try await session.sendResponse(AFPServerResponse(errorCode: 0, payload: Data()))
        #expect(await io.waitForSentCount(4))
        let finalResp = await io.sent[2]
        #expect(finalResp.destination.socket == writeSourceSocket)
        #expect((finalResp.payload[0] & ATPPacketBuilder.controlMask) == ATPPacketBuilder.responseControl)

        // 7. The TRel of the write data goes to the WSS (131).
        let trelFrame = await io.sent[3]
        #expect(trelFrame.destination.socket == wssSocket)
        #expect((trelFrame.payload[0] & ATPPacketBuilder.controlMask) == ATPPacketBuilder.releaseControl)
    }
}
