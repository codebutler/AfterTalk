// BackgroundPacketHandlersTests.swift
// Tests
//
// Unit tests for Background Packet Handlers (AEP, Tickle, CloseSession)

import Foundation
import Testing
@testable import AFPProtocol
@testable import AppleTalkCore

// MARK: - Mock Dispatcher

/// Mock implementation of AppleTalkDatagramIO for testing handlers
actor MockPacketDispatcher: AppleTalkDatagramIO {
    var sentPackets: [(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)] = []
    var serverNodeValue: UInt8 = 10
    var sessionIDValue: UInt8 = 5
    let sourceSocketValue: UInt8 = 250
    var shouldThrowOnSend = false

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        if shouldThrowOnSend {
            throw MockDispatcherError.sendFailed
        }
        sentPackets.append((destination, sourceSocket, protocolType, payload))
    }

    func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        for payload in payloads {
            try await sendDDP(destination: destination, sourceSocket: sourceSocket, protocolType: protocolType, payload: payload)
        }
    }

    func readDDP() async throws -> AppleTalkDatagram? {
        return nil
    }

    func getLastSentPacket() -> (destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)? {
        return sentPackets.last
    }

    func getSentPacketCount() -> Int {
        return sentPackets.count
    }

    func clearSentPackets() {
        sentPackets.removeAll()
    }

    func setShouldThrowOnSend(_ value: Bool) {
        shouldThrowOnSend = value
    }

    enum MockDispatcherError: Error {
        case sendFailed
    }
}

// MARK: - AEP Handler Tests

@Suite(.serialized) struct AEPHandlerTests {

    @Test func ignoresNonAEPProtocol() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let handler = AEPHandler()

        // Create a datagram with non-AEP protocol type
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 4,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 4,
            protocolType: ATPConstants.protocolType,  // ATP, not AEP
            payload: Data([AEPConstants.echoRequest, 0x01, 0x02])
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func ignoresEmptyPayload() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let handler = AEPHandler()

        // Create a datagram with empty payload
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 4,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data()
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func ignoresNonEchoRequest() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let handler = AEPHandler()

        // Create a datagram with echo reply instead of request
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 4,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoReply, 0x01, 0x02])  // Reply, not request
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func respondsToEchoRequest() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setServerNode(10)
        let handler = AEPHandler()

        // Create a valid echo request
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 4,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest, 0xAA, 0xBB, 0xCC])
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .consumed)

        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 1)

        if let sent = await mockIO.getLastSentPacket() {
            // Check destination
            #expect(sent.destination.network == 65280)
            #expect(sent.destination.node == 226)  // sourceNode is not 0
            #expect(sent.destination.socket == 4)

            // Check source socket is echoer socket
            #expect(sent.sourceSocket == AEPConstants.echoerSocket)

            // Check protocol type
            #expect(sent.protocolType == AEPConstants.protocolType)

            // Check payload: echo reply + original data
            #expect(sent.payload == Data([AEPConstants.echoReply, 0xAA, 0xBB, 0xCC]))
        }

        await dispatcher.stop()
    }

    @Test func respondsToEchoRequestWithOnlyFunction() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setServerNode(10)
        let handler = AEPHandler()

        // Create an echo request with only the function byte
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 4,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest])  // Only function byte, no data
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .consumed)

        if let sent = await mockIO.getLastSentPacket() {
            // Check payload: just echo reply
            #expect(sent.payload == Data([AEPConstants.echoReply]))
        }

        await dispatcher.stop()
    }

    @Test func usesServerNodeWhenSourceNodeIsZero() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setServerNode(42)
        let handler = AEPHandler()

        // Create echo request with sourceNode = 0
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 0,  // Zero - should use serverNode
            sourceSocket: 4,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest, 0x01])
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .consumed)

        if let sent = await mockIO.getLastSentPacket() {
            // Should use serverNode (42) instead of sourceNode (0)
            #expect(sent.destination.node == 42)
        }

        await dispatcher.stop()
    }

    @Test func handlesErrorOnSend() async {
        let mockIO = MockPacketDispatcher()
        await mockIO.setShouldThrowOnSend(true)
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setServerNode(10)
        let handler = AEPHandler()

        // Create a valid echo request
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 4,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest, 0x01])
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)
        // Should still return consumed even if send fails (error is logged)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .consumed)

        await dispatcher.stop()
    }
}

// MARK: - Tickle Handler Tests

@Suite(.serialized) struct TickleHandlerTests {

    @Test func ignoresPacketWithoutATPHeader() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let handler = TickleHandler()

        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: Data([0x01, 0x02, 0x03])  // Not a valid ATP header
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func ignoresNonRequestPacket() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let handler = TickleHandler()

        // Create an ATP response, not request
        let atpHeader = ATPHeader(
            control: ATPConstants.responseControl,  // Response, not request
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.tickleUserBytes(sessionID: 5),
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func ignoresNonTickleFunction() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let handler = TickleHandler()

        // Create an ATP request with Command function, not Tickle
        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.commandUserBytes(function: ASPConstants.functionCommand, sessionID: 5, sequence: 0),
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func ignoresTickleForWrongSession() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setSessionID(5)  // Our session is 5
        let handler = TickleHandler()

        // Create tickle for session 10, not our session 5
        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.tickleUserBytes(sessionID: 10),  // Wrong session
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func respondsToTickleForOurSession() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setSessionID(5)
        await dispatcher.setServerNode(10)
        let handler = TickleHandler()

        // Create tickle for our session
        let tickleUserBytes = ASPConstants.tickleUserBytes(sessionID: 5)
        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: tickleUserBytes,
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .consumed)

        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 1)

        if let sent = await mockIO.getLastSentPacket() {
            // Check destination
            #expect(sent.destination.network == 65280)
            #expect(sent.destination.node == 226)
            #expect(sent.destination.socket == 250)

            // Check source socket
            #expect(sent.sourceSocket == 250)

            // Check protocol type
            #expect(sent.protocolType == ATPConstants.protocolType)

            // Check ATP response
            #expect(sent.payload.count >= 8)
            let control = sent.payload[0]
            #expect(control & ATPConstants.controlMask == ATPConstants.responseControl)
            #expect((control & ATPConstants.endOfMessageBit) != 0)

            // Check transaction ID
            let tid = UInt16(sent.payload[2]) << 8 | UInt16(sent.payload[3])
            #expect(tid == 0x1234)

            // Check userBytes echoed back
            let ub = UInt32(sent.payload[4]) << 24 |
                     UInt32(sent.payload[5]) << 16 |
                     UInt32(sent.payload[6]) << 8 |
                     UInt32(sent.payload[7])
            #expect(ub == tickleUserBytes)
        }

        await dispatcher.stop()
    }

    @Test func respondsToTickleWhenSessionIsZero() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setSessionID(0)  // Session not yet established
        await dispatcher.setServerNode(10)
        let handler = TickleHandler()

        // Tickle for session 5 should be accepted when our session is 0
        let tickleUserBytes = ASPConstants.tickleUserBytes(sessionID: 5)
        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: tickleUserBytes,
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .consumed)

        await dispatcher.stop()
    }

    @Test func usesServerNodeWhenSourceNodeIsZero() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setSessionID(5)
        await dispatcher.setServerNode(42)
        let handler = TickleHandler()

        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.tickleUserBytes(sessionID: 5),
            payload: Data()
        )

        // Create datagram with sourceNode = 0
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 0,  // Zero - should use serverNode
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: buildATPPayload(atpHeader: atpHeader)
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .consumed)

        if let sent = await mockIO.getLastSentPacket() {
            #expect(sent.destination.node == 42)  // serverNode
        }

        await dispatcher.stop()
    }

    @Test func handlesErrorOnSend() async {
        let mockIO = MockPacketDispatcher()
        await mockIO.setShouldThrowOnSend(true)
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setSessionID(5)
        await dispatcher.setServerNode(10)
        let handler = TickleHandler()

        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.tickleUserBytes(sessionID: 5),
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)

        // Should still return consumed even if send fails
        let result = await handler.handle(packet, using: dispatcher)
        #expect(result == .consumed)

        await dispatcher.stop()
    }
}

// MARK: - CloseSession Handler Tests

@Suite(.serialized) struct CloseSessionHandlerTests {

    @Test func ignoresPacketWithoutATPHeader() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let handler = CloseSessionHandler()

        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: Data([0x01, 0x02, 0x03])
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func ignoresNonRequestPacket() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let handler = CloseSessionHandler()

        let atpHeader = ATPHeader(
            control: ATPConstants.responseControl,  // Response, not request
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.commandUserBytes(function: ASPConstants.functionClose, sessionID: 5, sequence: 0),
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func ignoresNonCloseFunction() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let handler = CloseSessionHandler()

        // Create an ATP request with Tickle function, not Close
        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.tickleUserBytes(sessionID: 5),  // Tickle, not Close
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .ignored)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    @Test func respondsToCloseSession() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setServerNode(10)
        let handler = CloseSessionHandler()

        // Create close session request
        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.commandUserBytes(function: ASPConstants.functionClose, sessionID: 5, sequence: 0),
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .consumed)

        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 1)

        if let sent = await mockIO.getLastSentPacket() {
            // Check destination
            #expect(sent.destination.network == 65280)
            #expect(sent.destination.node == 226)
            #expect(sent.destination.socket == 250)

            // Check source socket
            #expect(sent.sourceSocket == 250)

            // Check protocol type
            #expect(sent.protocolType == ATPConstants.protocolType)

            // Check ATP response
            #expect(sent.payload.count >= 8)
            let control = sent.payload[0]
            #expect(control & ATPConstants.controlMask == ATPConstants.responseControl)
            #expect((control & ATPConstants.endOfMessageBit) != 0)

            // Check transaction ID
            let tid = UInt16(sent.payload[2]) << 8 | UInt16(sent.payload[3])
            #expect(tid == 0x1234)

            // Check userBytes is 0 for close response
            let ub = UInt32(sent.payload[4]) << 24 |
                     UInt32(sent.payload[5]) << 16 |
                     UInt32(sent.payload[6]) << 8 |
                     UInt32(sent.payload[7])
            #expect(ub == 0)
        }

        await dispatcher.stop()
    }

    @Test func usesServerNodeWhenSourceNodeIsZero() async {
        let mockIO = MockPacketDispatcher()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setServerNode(42)
        let handler = CloseSessionHandler()

        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.commandUserBytes(function: ASPConstants.functionClose, sessionID: 5, sequence: 0),
            payload: Data()
        )

        // Create datagram with sourceNode = 0
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 0,  // Zero - should use serverNode
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: buildATPPayload(atpHeader: atpHeader)
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)
        let result = await handler.handle(packet, using: dispatcher)

        #expect(result == .consumed)

        if let sent = await mockIO.getLastSentPacket() {
            #expect(sent.destination.node == 42)  // serverNode
        }

        await dispatcher.stop()
    }

    @Test func handlesErrorOnSend() async {
        let mockIO = MockPacketDispatcher()
        await mockIO.setShouldThrowOnSend(true)
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        await dispatcher.setServerNode(10)
        let handler = CloseSessionHandler()

        let atpHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 0x1234,
            userBytes: ASPConstants.commandUserBytes(function: ASPConstants.functionClose, sessionID: 5, sequence: 0),
            payload: Data()
        )

        let datagram = createATPDatagram(atpHeader: atpHeader)
        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)

        // Should still return consumed even if send fails
        let result = await handler.handle(packet, using: dispatcher)
        #expect(result == .consumed)

        await dispatcher.stop()
    }
}

// MARK: - buildATPResponse Tests

@Suite(.serialized) struct BuildATPResponseTests {

    @Test func buildResponseWithEOM() {
        let response = buildATPResponse(
            transactionID: 0x1234,
            userBytes: 0xDEADBEEF,
            payload: Data([0x01, 0x02, 0x03]),
            endOfMessage: true
        )

        #expect(response.count == 11)  // 8-byte header + 3-byte payload

        // Check control byte
        let control = response[0]
        #expect(control & ATPConstants.controlMask == ATPConstants.responseControl)
        #expect((control & ATPConstants.endOfMessageBit) != 0)

        // Check sequence (should be 0)
        #expect(response[1] == 0)

        // Check transaction ID
        let tid = UInt16(response[2]) << 8 | UInt16(response[3])
        #expect(tid == 0x1234)

        // Check user bytes
        let ub = UInt32(response[4]) << 24 |
                 UInt32(response[5]) << 16 |
                 UInt32(response[6]) << 8 |
                 UInt32(response[7])
        #expect(ub == 0xDEADBEEF)

        // Check payload
        #expect(response.suffix(3) == Data([0x01, 0x02, 0x03]))
    }

    @Test func buildResponseWithoutEOM() {
        let response = buildATPResponse(
            transactionID: 0x5678,
            userBytes: 0x12345678,
            payload: Data(),
            endOfMessage: false
        )

        #expect(response.count == 8)  // 8-byte header, no payload

        // Check control byte - no EOM bit
        let control = response[0]
        #expect(control & ATPConstants.controlMask == ATPConstants.responseControl)
        #expect((control & ATPConstants.endOfMessageBit) == 0)
    }

    @Test func buildResponseWithEmptyPayload() {
        let response = buildATPResponse(
            transactionID: 0x0001,
            userBytes: 0,
            payload: Data(),
            endOfMessage: true
        )

        #expect(response.count == 8)  // Just header
    }

    @Test func buildResponseWithLargePayload() {
        let largePayload = Data(repeating: 0xAA, count: 578)  // Max ATP data
        let response = buildATPResponse(
            transactionID: 0xFFFF,
            userBytes: 0xFFFFFFFF,
            payload: largePayload,
            endOfMessage: true
        )

        #expect(response.count == 586)  // 8-byte header + 578-byte payload

        // Verify transaction ID (max value)
        let tid = UInt16(response[2]) << 8 | UInt16(response[3])
        #expect(tid == 0xFFFF)

        // Verify user bytes (max value)
        let ub = UInt32(response[4]) << 24 |
                 UInt32(response[5]) << 16 |
                 UInt32(response[6]) << 8 |
                 UInt32(response[7])
        #expect(ub == 0xFFFFFFFF)
    }

    @Test func buildResponseTransactionIDByteOrder() {
        let response = buildATPResponse(
            transactionID: 0xABCD,
            userBytes: 0,
            payload: Data(),
            endOfMessage: true
        )

        // Transaction ID should be big-endian
        #expect(response[2] == 0xAB)  // High byte
        #expect(response[3] == 0xCD)  // Low byte
    }

    @Test func buildResponseUserBytesByteOrder() {
        let response = buildATPResponse(
            transactionID: 0,
            userBytes: 0x12345678,
            payload: Data(),
            endOfMessage: true
        )

        // User bytes should be big-endian
        #expect(response[4] == 0x12)
        #expect(response[5] == 0x34)
        #expect(response[6] == 0x56)
        #expect(response[7] == 0x78)
    }
}

// MARK: - Helper Functions

private func createATPDatagram(atpHeader: ATPHeader) -> AppleTalkDatagram {
    return AppleTalkDatagram(
        sourceNet: 65280,
        sourceNode: 226,
        sourceSocket: 250,
        destinationNet: 0,
        destinationNode: 1,
        destinationSocket: 250,
        protocolType: ATPConstants.protocolType,
        payload: buildATPPayload(atpHeader: atpHeader)
    )
}

private func buildATPPayload(atpHeader: ATPHeader) -> Data {
    var data = Data()
    data.append(atpHeader.control)
    data.append(atpHeader.bitmapOrSeq)
    data.append(UInt8((atpHeader.transactionID >> 8) & 0xFF))
    data.append(UInt8(atpHeader.transactionID & 0xFF))
    data.append(UInt8((atpHeader.userBytes >> 24) & 0xFF))
    data.append(UInt8((atpHeader.userBytes >> 16) & 0xFF))
    data.append(UInt8((atpHeader.userBytes >> 8) & 0xFF))
    data.append(UInt8(atpHeader.userBytes & 0xFF))
    data.append(atpHeader.payload)
    return data
}
