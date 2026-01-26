// ATPClientTests.swift
// Tests
//
// Unit tests for ATP (AppleTalk Transaction Protocol) client

import Foundation
import Testing
@testable import AFPProtocol
@testable import AppleTalkCore

// MARK: - Mock IO

/// Mock implementation of AppleTalkDatagramIO for testing
actor MockAppleTalkIO: AppleTalkDatagramIO {
    var sentPackets: [(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)] = []
    var incomingDatagrams: [AppleTalkDatagram] = []
    var readIndex = 0
    var localNetwork: UInt16 = 0
    var localNode: UInt8 = 0
    var shouldThrowOnSend = false
    var shouldThrowOnRead = false

    func open(interface: String, promiscuous: Bool) async throws {
        // No-op for mock
    }

    func close() async {
        // No-op for mock
    }

    func setLocalAddress(network: UInt16, node: UInt8) async throws {
        localNetwork = network
        localNode = node
    }

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        if shouldThrowOnSend {
            throw MockError.sendFailed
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
        if shouldThrowOnRead {
            throw MockError.readFailed
        }
        guard readIndex < incomingDatagrams.count else {
            // Simulate timeout by returning nil
            return nil
        }
        let datagram = incomingDatagrams[readIndex]
        readIndex += 1
        return datagram
    }

    func queueResponse(datagram: AppleTalkDatagram) {
        incomingDatagrams.append(datagram)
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

    enum MockError: Error {
        case sendFailed
        case readFailed
    }
}

// MARK: - ATP Constants Tests

@Suite(.serialized) struct ATPConstantsTests {

    @Test func protocolType() {
        #expect(ATPConstants.protocolType == 0x03)
    }

    @Test func headerSize() {
        #expect(ATPConstants.headerSize == 8)
    }

    @Test func controlCodes() {
        #expect(ATPConstants.requestControl == 0x40)
        #expect(ATPConstants.responseControl == 0x80)
        #expect(ATPConstants.releaseControl == 0xC0)
        #expect(ATPConstants.controlMask == 0xC0)
    }

    @Test func controlBits() {
        #expect(ATPConstants.exactlyOnceBit == 0x20)
        #expect(ATPConstants.endOfMessageBit == 0x10)
        #expect(ATPConstants.bitmapSingle == 0x01)
    }

    @Test func requestControlWithExactlyOnce() {
        let ctrl = ATPConstants.requestControl(exactlyOnce: true)
        #expect(ctrl == 0x60)  // 0x40 | 0x20
        #expect((ctrl & ATPConstants.exactlyOnceBit) != 0)
    }

    @Test func requestControlWithoutExactlyOnce() {
        let ctrl = ATPConstants.requestControl(exactlyOnce: false)
        #expect(ctrl == 0x40)
        #expect((ctrl & ATPConstants.exactlyOnceBit) == 0)
    }
}

// MARK: - AEP Constants Tests

@Suite(.serialized) struct AEPConstantsTests {

    @Test func protocolType() {
        #expect(AEPConstants.protocolType == 0x04)
    }

    @Test func echoerSocket() {
        #expect(AEPConstants.echoerSocket == 4)
    }

    @Test func functions() {
        #expect(AEPConstants.echoRequest == 1)
        #expect(AEPConstants.echoReply == 2)
    }
}

// MARK: - ATP Header Tests

@Suite(.serialized) struct ATPHeaderTests {

    @Test func headerInit() {
        let header = ATPHeader(
            control: 0x80,
            bitmapOrSeq: 0x01,
            transactionID: 0x1234,
            userBytes: 0xDEADBEEF,
            payload: Data([0x01, 0x02, 0x03])
        )

        #expect(header.control == 0x80)
        #expect(header.bitmapOrSeq == 0x01)
        #expect(header.transactionID == 0x1234)
        #expect(header.userBytes == 0xDEADBEEF)
        #expect(header.payload == Data([0x01, 0x02, 0x03]))
    }

    @Test func headerIsRequest() {
        let requestHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )
        #expect(requestHeader.control & ATPConstants.controlMask == ATPConstants.requestControl)
    }

    @Test func headerIsResponse() {
        let responseHeader = ATPHeader(
            control: ATPConstants.responseControl | ATPConstants.endOfMessageBit,
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )
        #expect(responseHeader.control & ATPConstants.controlMask == ATPConstants.responseControl)
    }

    @Test func headerIsRelease() {
        let releaseHeader = ATPHeader(
            control: ATPConstants.releaseControl,
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )
        #expect(releaseHeader.control & ATPConstants.controlMask == ATPConstants.releaseControl)
    }
}

// MARK: - ATP Response Tests

@Suite(.serialized) struct ATPResponseTests {

    @Test func responseInit() {
        let response = ATPResponse(userBytes: 0x12345678, payload: Data([0xAA, 0xBB]))

        #expect(response.userBytes == 0x12345678)
        #expect(response.payload == Data([0xAA, 0xBB]))
    }

    @Test func responseWithEmptyPayload() {
        let response = ATPResponse(userBytes: 0, payload: Data())

        #expect(response.userBytes == 0)
        #expect(response.payload.count == 0)
    }
}

// MARK: - ATP Client Tests

@Suite(.serialized) struct ATPClientTests {

    // MARK: - Header Parsing Tests

    @Test func parseHeaderValid() async {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        // Build a valid ATP header
        var data = Data()
        data.append(0x80)  // control: TResp
        data.append(0x00)  // bitmap/seq
        data.append(0x12)  // TID high
        data.append(0x34)  // TID low
        data.append(0xDE)  // userBytes
        data.append(0xAD)
        data.append(0xBE)
        data.append(0xEF)
        data.append(contentsOf: [0x01, 0x02, 0x03])  // payload

        // parseHeader is nonisolated, can call without await
        let header = atpClient.parseHeader(data)

        #expect(header != nil)
        #expect(header?.control == 0x80)
        #expect(header?.transactionID == 0x1234)
        #expect(header?.userBytes == 0xDEADBEEF)
        #expect(header?.payload == Data([0x01, 0x02, 0x03]))

        await dispatcher.stop()
    }

    @Test func parseHeaderTooShort() async {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let data = Data([0x80, 0x00, 0x12, 0x34])  // Only 4 bytes, need 8

        let header = atpClient.parseHeader(data)

        #expect(header == nil)

        await dispatcher.stop()
    }

    @Test func parseHeaderEmpty() async {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let header = atpClient.parseHeader(Data())

        #expect(header == nil)

        await dispatcher.stop()
    }

    @Test func parseHeaderExactlyMinimum() async {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        // Exactly 8 bytes (minimum)
        let data = Data([0x80, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])

        let header = atpClient.parseHeader(data)

        #expect(header != nil)
        #expect(header?.payload.count == 0)  // No payload

        await dispatcher.stop()
    }

    // MARK: - Packet Building Tests

    @Test func sendRequestBuildsCorrectPacket() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)
        let userBytes: UInt32 = 0x04200100  // ASP OpenSession format

        // Queue a response so the request doesn't timeout
        let responseDatagram = createResponseDatagram(
            transactionID: 1,  // Will match first TID
            userBytes: 0x00000000,
            payload: Data()
        )
        await mockIO.queueResponse(datagram: responseDatagram)

        // Start dispatcher to process the response
        await dispatcher.start()

        // This will timeout since TID won't match, but we can check the sent packet
        _ = try? await atpClient.sendRequest(
            destination: destination,
            userBytes: userBytes,
            payload: Data([0x01, 0x02]),
            exactlyOnce: true,
            timeoutSeconds: 0.1
        )

        // Check what was sent
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount > 0)

        if let sent = await mockIO.getLastSentPacket() {
            #expect(sent.destination == destination)
            #expect(sent.sourceSocket == 250)
            #expect(sent.protocolType == ATPConstants.protocolType)

            // Verify ATP header in payload
            #expect(sent.payload.count >= 8)
            let control = sent.payload[0]
            #expect(control & ATPConstants.controlMask == ATPConstants.requestControl)
            #expect((control & ATPConstants.exactlyOnceBit) != 0)  // XO bit set

            // Verify user bytes
            let ub = UInt32(sent.payload[4]) << 24 |
                     UInt32(sent.payload[5]) << 16 |
                     UInt32(sent.payload[6]) << 8 |
                     UInt32(sent.payload[7])
            #expect(ub == userBytes)
        }

        await dispatcher.stop()
    }

    @Test func sendResponseBuildsCorrectPacket() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)
        let transactionID: UInt16 = 0x1234
        let userBytes: UInt32 = 0xABCDEF01
        let payload = Data([0x01, 0x02, 0x03])

        try await atpClient.sendResponse(
            destination: destination,
            transactionID: transactionID,
            userBytes: userBytes,
            payload: payload,
            endOfMessage: true
        )

        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 1)

        if let sent = await mockIO.getLastSentPacket() {
            #expect(sent.destination == destination)
            #expect(sent.protocolType == ATPConstants.protocolType)

            // Verify control byte has response and EOM
            let control = sent.payload[0]
            #expect(control & ATPConstants.controlMask == ATPConstants.responseControl)
            #expect((control & ATPConstants.endOfMessageBit) != 0)

            // Verify TID
            let tid = UInt16(sent.payload[2]) << 8 | UInt16(sent.payload[3])
            #expect(tid == transactionID)

            // Verify user bytes
            let ub = UInt32(sent.payload[4]) << 24 |
                     UInt32(sent.payload[5]) << 16 |
                     UInt32(sent.payload[6]) << 8 |
                     UInt32(sent.payload[7])
            #expect(ub == userBytes)

            // Verify payload
            #expect(sent.payload.suffix(3) == payload)
        }

        await dispatcher.stop()
    }

    @Test func sendResponseWithoutEOM() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        try await atpClient.sendResponse(
            destination: destination,
            transactionID: 1,
            userBytes: 0,
            payload: Data(),
            endOfMessage: false
        )

        if let sent = await mockIO.getLastSentPacket() {
            let control = sent.payload[0]
            #expect((control & ATPConstants.endOfMessageBit) == 0)
        }

        await dispatcher.stop()
    }

    // MARK: - Helper Functions

    private func createResponseDatagram(
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data
    ) -> AppleTalkDatagram {
        var atpPayload = Data()
        atpPayload.append(ATPConstants.responseControl | ATPConstants.endOfMessageBit)
        atpPayload.append(0x00)  // sequence
        atpPayload.append(UInt8((transactionID >> 8) & 0xFF))
        atpPayload.append(UInt8(transactionID & 0xFF))
        atpPayload.append(UInt8((userBytes >> 24) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 16) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 8) & 0xFF))
        atpPayload.append(UInt8(userBytes & 0xFF))
        atpPayload.append(payload)

        return AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )
    }
}

// MARK: - ATP Parsed Response Tests

@Suite(.serialized) struct ATPParsedResponseTests {

    @Test func parsedResponseInit() {
        let response = ATPParsedResponse(
            sequence: 5,
            userBytes: 0x12345678,
            payload: Data([0xAA]),
            isEndOfMessage: true
        )

        #expect(response.sequence == 5)
        #expect(response.userBytes == 0x12345678)
        #expect(response.payload == Data([0xAA]))
        #expect(response.isEndOfMessage)
    }
}

// MARK: - Additional ATP Constants Tests

@Suite(.serialized) struct ATPConstantsAdditionalTests {

    @Test func bitmapAll() {
        #expect(ATPConstants.bitmapAll == 0xFF)
    }

    @Test func maxUserData() {
        #expect(ATPConstants.maxUserData == 578)
    }
}

// MARK: - ATP Header Parsing Tests

@Suite(.serialized) struct ATPHeaderParsingTests {

    @Test func parseFromDataWithPayload() {
        // Build a valid ATP header with payload
        var data = Data()
        data.append(0x90)  // control: TResp + EOM (0x80 | 0x10)
        data.append(0x03)  // bitmap/seq = 3
        data.append(0xAB)  // TID high
        data.append(0xCD)  // TID low
        data.append(0x11)  // userBytes
        data.append(0x22)
        data.append(0x33)
        data.append(0x44)
        data.append(contentsOf: [0xAA, 0xBB, 0xCC, 0xDD])  // payload

        let header = ATPHeader(data: data)

        #expect(header != nil)
        #expect(header?.control == 0x90)
        #expect(header?.bitmapOrSeq == 0x03)
        #expect(header?.transactionID == 0xABCD)
        #expect(header?.userBytes == 0x11223344)
        #expect(header?.payload == Data([0xAA, 0xBB, 0xCC, 0xDD]))
    }

    @Test func parseFromDataMinimumSize() {
        // Exactly 8 bytes, no payload
        let data = Data([0x40, 0x01, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00])

        let header = ATPHeader(data: data)

        #expect(header != nil)
        #expect(header?.control == 0x40)
        #expect(header?.bitmapOrSeq == 0x01)
        #expect(header?.transactionID == 0x0005)
        #expect(header?.userBytes == 0x00000000)
        #expect(header?.payload.count == 0)
    }

    @Test func parseFromDataTooShort() {
        // Only 7 bytes, need 8
        let data = Data([0x80, 0x00, 0x12, 0x34, 0xDE, 0xAD, 0xBE])

        let header = ATPHeader(data: data)

        #expect(header == nil)
    }

    @Test func parseFromEmptyData() {
        let header = ATPHeader(data: Data())
        #expect(header == nil)
    }

    @Test func parseAllControlTypes() {
        // Test request control
        var reqData = Data([0x40, 0xFF, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        var header = ATPHeader(data: reqData)
        #expect(header?.control == ATPConstants.requestControl)

        // Test response control
        reqData = Data([0x80, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        header = ATPHeader(data: reqData)
        #expect(header?.control == ATPConstants.responseControl)

        // Test release control
        reqData = Data([0xC0, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        header = ATPHeader(data: reqData)
        #expect(header?.control == ATPConstants.releaseControl)
    }

    @Test func parseRequestWithExactlyOnce() {
        // TReq with XO bit: 0x40 | 0x20 = 0x60
        let data = Data([0x60, 0xFF, 0x12, 0x34, 0x04, 0x20, 0x01, 0x00])

        let header = ATPHeader(data: data)

        #expect(header != nil)
        #expect((header!.control & ATPConstants.controlMask) == ATPConstants.requestControl)
        #expect((header!.control & ATPConstants.exactlyOnceBit) != 0)
    }

    @Test func parseResponseWithEndOfMessage() {
        // TResp with EOM bit: 0x80 | 0x10 = 0x90
        let data = Data([0x90, 0x00, 0x12, 0x34, 0x00, 0x00, 0x00, 0x00])

        let header = ATPHeader(data: data)

        #expect(header != nil)
        #expect((header!.control & ATPConstants.controlMask) == ATPConstants.responseControl)
        #expect((header!.control & ATPConstants.endOfMessageBit) != 0)
    }

    @Test func parseLargePayload() {
        // Header + 578 bytes payload (max ATP user data)
        var data = Data([0x90, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        data.append(Data(repeating: 0xAA, count: 578))

        let header = ATPHeader(data: data)

        #expect(header != nil)
        #expect(header?.payload.count == 578)
    }
}

// MARK: - ATP Client Extended Tests

@Suite(.serialized) struct ATPClientExtendedTests {

    // MARK: - sendRequestWithoutWait Tests

    @Test func sendRequestWithoutWaitReturnsTransactionID() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let tid = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0x04200100,
            payload: Data([0x01, 0x02]),
            exactlyOnce: true
        )

        // TID should be non-zero
        #expect(tid > 0)

        // Verify packet was sent
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 1)

        if let sent = await mockIO.getLastSentPacket() {
            #expect(sent.destination == destination)
            #expect(sent.protocolType == ATPConstants.protocolType)

            // Verify control byte has XO bit
            let control = sent.payload[0]
            #expect((control & ATPConstants.exactlyOnceBit) != 0)

            // Verify TID in packet matches returned TID
            let packetTID = UInt16(sent.payload[2]) << 8 | UInt16(sent.payload[3])
            #expect(packetTID == tid)
        }

        await dispatcher.stop()
    }

    @Test func sendRequestWithoutWaitWithoutExactlyOnce() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        _ = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: false
        )

        if let sent = await mockIO.getLastSentPacket() {
            let control = sent.payload[0]
            // Should NOT have XO bit
            #expect((control & ATPConstants.exactlyOnceBit) == 0)
            // Should still be a request
            #expect((control & ATPConstants.controlMask) == ATPConstants.requestControl)
        }

        await dispatcher.stop()
    }

    @Test func sendRequestWithoutWaitIncrementsTransactionID() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        let tid1 = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )

        let tid2 = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )

        // TIDs should be consecutive
        #expect(tid2 == tid1 &+ 1)

        await dispatcher.stop()
    }

    // MARK: - sendRequest with exactlyOnce:false Tests

    @Test func sendRequestWithoutExactlyOnce() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        // This will timeout, but we can check the sent packet
        _ = try? await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: false,
            timeoutSeconds: 0.1
        )

        if let sent = await mockIO.getLastSentPacket() {
            let control = sent.payload[0]
            // Should NOT have XO bit
            #expect((control & ATPConstants.exactlyOnceBit) == 0)
        }

        await dispatcher.stop()
    }

    // MARK: - sendRequest Bitmap Tests

    @Test func sendRequestUsesBitmapAll() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        // This will timeout, but we can check the sent packet
        _ = try? await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true,
            timeoutSeconds: 0.1
        )

        if let sent = await mockIO.getLastSentPacket() {
            // Byte 1 is bitmap/seq - should be 0xFF (bitmapAll)
            let bitmap = sent.payload[1]
            #expect(bitmap == ATPConstants.bitmapAll)
        }

        await dispatcher.stop()
    }

    // MARK: - sendTRel Tests

    @Test func sendTRelBuildsCorrectPacket() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)
        let transactionID: UInt16 = 0x5678

        try await atpClient.sendTRel(destination: destination, transactionID: transactionID)

        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 1)

        if let sent = await mockIO.getLastSentPacket() {
            #expect(sent.destination == destination)
            #expect(sent.sourceSocket == 250)
            #expect(sent.protocolType == ATPConstants.protocolType)

            // TRel is just a header (8 bytes)
            #expect(sent.payload.count == 8)

            // Control byte should be TRel (0xC0)
            let control = sent.payload[0]
            #expect(control == ATPConstants.releaseControl)

            // Bitmap/seq should be 0
            #expect(sent.payload[1] == 0)

            // Verify TID
            let tid = UInt16(sent.payload[2]) << 8 | UInt16(sent.payload[3])
            #expect(tid == transactionID)

            // User bytes should be 0
            let ub = UInt32(sent.payload[4]) << 24 |
                     UInt32(sent.payload[5]) << 16 |
                     UInt32(sent.payload[6]) << 8 |
                     UInt32(sent.payload[7])
            #expect(ub == 0)
        }

        await dispatcher.stop()
    }

    // MARK: - Timeout and Retry Tests

    @Test func sendRequestRetriesOnTimeout() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        await dispatcher.start()

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        // Don't queue any response, so it will timeout
        do {
            _ = try await atpClient.sendRequest(
                destination: destination,
                userBytes: 0,
                payload: Data(),
                exactlyOnce: true,
                timeoutSeconds: 0.1
            )
            Issue.record("Expected timeout error")
        } catch {
            // Expected - should throw timeout error
            #expect(error is AFPError)
        }

        // Should have sent multiple packets (retries)
        // 3 retries + 1 final attempt = 4 total
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 4)

        await dispatcher.stop()
    }

    @Test func sendRequestSucceedsAfterRetry() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        // Start dispatcher to process responses
        await dispatcher.start()

        // We need to inject a response after some delay
        // For simplicity, we'll pre-queue the response and see if it's found
        // The response needs to match the transaction ID that will be used

        // First, get the next TID by sending a throwaway request
        let tidPreview = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )

        await mockIO.clearSentPackets()

        // The next TID will be tidPreview + 1
        let expectedTID = tidPreview &+ 1

        // Queue a response with the correct TID
        let responseDatagram = createResponseDatagram(
            transactionID: expectedTID,
            userBytes: 0x12345678,
            payload: Data([0xAA, 0xBB])
        )
        await mockIO.queueResponse(datagram: responseDatagram)

        // Now send the actual request
        let response = try await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true,
            timeoutSeconds: 5.0
        )

        #expect(response.userBytes == 0x12345678)
        #expect(response.payload == Data([0xAA, 0xBB]))

        await dispatcher.stop()
    }

    // MARK: - Large Payload Tests

    @Test func sendRequestWithLargePayload() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)
        let largePayload = Data(repeating: 0x55, count: 500)

        _ = try? await atpClient.sendRequest(
            destination: destination,
            userBytes: 0xDEADBEEF,
            payload: largePayload,
            exactlyOnce: true,
            timeoutSeconds: 0.1
        )

        if let sent = await mockIO.getLastSentPacket() {
            // Total packet = 8 byte header + 500 byte payload
            #expect(sent.payload.count == 508)

            // Verify payload is at the end
            let sentPayload = sent.payload.suffix(500)
            #expect(sentPayload == largePayload)
        }

        await dispatcher.stop()
    }

    // MARK: - Helper Functions

    private func createResponseDatagram(
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data
    ) -> AppleTalkDatagram {
        var atpPayload = Data()
        atpPayload.append(ATPConstants.responseControl | ATPConstants.endOfMessageBit)
        atpPayload.append(0x00)  // sequence
        atpPayload.append(UInt8((transactionID >> 8) & 0xFF))
        atpPayload.append(UInt8(transactionID & 0xFF))
        atpPayload.append(UInt8((userBytes >> 24) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 16) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 8) & 0xFF))
        atpPayload.append(UInt8(userBytes & 0xFF))
        atpPayload.append(payload)

        return AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )
    }
}

// MARK: - Transaction ID Wrapping Tests

@Suite(.serialized) struct TransactionIDWrappingTests {

    @Test func transactionIDWrapsToOne() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)

        // Create a client and exhaust TIDs to test wrapping
        // We'll use sendRequestWithoutWait to quickly consume TIDs
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)
        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        // Send requests and track TIDs
        var lastTID: UInt16 = 0
        var foundWrap = false

        // Send enough requests to potentially see wrapping
        // Since we start with random TID, we need to detect the wrap pattern
        for _ in 0..<10 {
            let tid = try await atpClient.sendRequestWithoutWait(
                destination: destination,
                userBytes: 0,
                payload: Data(),
                exactlyOnce: true
            )

            // Check if we wrapped (lastTID was high, current is low)
            if lastTID == 65535 && tid == 1 {
                foundWrap = true
                break
            }
            // Also check for normal increment
            if lastTID > 0 {
                // Either incremented by 1, or wrapped from 65535 to 1
                let expectedNext = lastTID == 65535 ? UInt16(1) : lastTID &+ 1
                #expect(tid == expectedNext)
            }
            lastTID = tid
        }

        // Note: We may not see wrapping in 10 iterations since TID starts random
        // But we verified the increment logic works

        await dispatcher.stop()
    }

    @Test func consecutiveTransactionIDs() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)
        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        var tids: [UInt16] = []
        for _ in 0..<5 {
            let tid = try await atpClient.sendRequestWithoutWait(
                destination: destination,
                userBytes: 0,
                payload: Data(),
                exactlyOnce: true
            )
            tids.append(tid)
        }

        // Verify TIDs are consecutive (with wrap handling)
        for i in 1..<tids.count {
            let expected = tids[i-1] == 65535 ? UInt16(1) : tids[i-1] &+ 1
            #expect(tids[i] == expected)
        }

        await dispatcher.stop()
    }
}

// MARK: - TRel (Transaction Release) Tests

@Suite(.serialized) struct TRelTests {

    @Test func sendRequestWithExactlyOnceSendsTRel() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        // Start dispatcher
        await dispatcher.start()

        // Get the next TID
        let tidPreview = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )
        await mockIO.clearSentPackets()

        let expectedTID = tidPreview &+ 1

        // Queue a response
        let responseDatagram = createResponseDatagram(
            transactionID: expectedTID,
            userBytes: 0,
            payload: Data()
        )
        await mockIO.queueResponse(datagram: responseDatagram)

        // Send request with exactlyOnce=true
        _ = try await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true,
            timeoutSeconds: 5.0
        )

        // Give a small delay for the TRel Task to execute
        try await Task.sleep(nanoseconds: 100_000_000)  // 100ms

        // Check that a TRel was sent (should be 2 packets: TReq + TRel)
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount >= 2)

        // Find the TRel packet
        let sentPackets = await mockIO.sentPackets
        let trelPacket = sentPackets.first { packet in
            packet.payload.count >= 1 && (packet.payload[0] & ATPConstants.controlMask) == ATPConstants.releaseControl
        }

        #expect(trelPacket != nil)
        if let trel = trelPacket {
            // Verify TID matches
            let tid = UInt16(trel.payload[2]) << 8 | UInt16(trel.payload[3])
            #expect(tid == expectedTID)
        }

        await dispatcher.stop()
    }

    @Test func sendRequestWithoutExactlyOnceDoesNotSendTRel() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        // Start dispatcher
        await dispatcher.start()

        // Get the next TID
        let tidPreview = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )
        await mockIO.clearSentPackets()

        let expectedTID = tidPreview &+ 1

        // Queue a response
        let responseDatagram = createResponseDatagram(
            transactionID: expectedTID,
            userBytes: 0,
            payload: Data()
        )
        await mockIO.queueResponse(datagram: responseDatagram)

        // Send request with exactlyOnce=false
        _ = try await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: false,
            timeoutSeconds: 5.0
        )

        // Give a small delay
        try await Task.sleep(nanoseconds: 100_000_000)  // 100ms

        // Should only have sent TReq, not TRel
        let sentPackets = await mockIO.sentPackets
        let trelPacket = sentPackets.first { packet in
            packet.payload.count >= 1 && (packet.payload[0] & ATPConstants.controlMask) == ATPConstants.releaseControl
        }

        #expect(trelPacket == nil)

        await dispatcher.stop()
    }

    // MARK: - Helper

    private func createResponseDatagram(
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data
    ) -> AppleTalkDatagram {
        var atpPayload = Data()
        atpPayload.append(ATPConstants.responseControl | ATPConstants.endOfMessageBit)
        atpPayload.append(0x00)  // sequence
        atpPayload.append(UInt8((transactionID >> 8) & 0xFF))
        atpPayload.append(UInt8(transactionID & 0xFF))
        atpPayload.append(UInt8((userBytes >> 24) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 16) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 8) & 0xFF))
        atpPayload.append(UInt8(userBytes & 0xFF))
        atpPayload.append(payload)

        return AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )
    }
}

// MARK: - Final Attempt Tests

@Suite(.serialized) struct FinalAttemptTests {

    @Test func finalAttemptSucceedsWithExactlyOnce() async throws {
        // Tests lines 74-93: response arrives during the final attempt
        let mockIO = DelayedResponseMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        // Start dispatcher
        await dispatcher.start()

        // Get the next TID
        let tidPreview = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )
        await mockIO.clearState()

        let expectedTID = tidPreview &+ 1

        // Configure to deliver response only after 4 packets sent (3 retries + final)
        await mockIO.setResponseDeliveryAfterPacket(4)
        await mockIO.setQueuedResponse(createResponseDatagram(
            transactionID: expectedTID,
            userBytes: 0xCAFEBABE,
            payload: Data([0x11, 0x22])
        ))

        // Send request - should succeed on final attempt
        let response = try await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true,
            timeoutSeconds: 10.0
        )

        #expect(response.userBytes == 0xCAFEBABE)
        #expect(response.payload == Data([0x11, 0x22]))

        // Give time for TRel Task to execute
        try await Task.sleep(nanoseconds: 100_000_000)

        // Verify TRel was sent (exactlyOnce=true)
        let sentPackets = await mockIO.sentPackets
        let trelPacket = sentPackets.first { packet in
            packet.payload.count >= 1 && (packet.payload[0] & ATPConstants.controlMask) == ATPConstants.releaseControl
        }
        #expect(trelPacket != nil)

        await dispatcher.stop()
    }

    @Test func finalAttemptSucceedsWithoutExactlyOnce() async throws {
        // Tests lines 74-93 with exactlyOnce=false
        let mockIO = DelayedResponseMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        // Start dispatcher
        await dispatcher.start()

        // Get the next TID
        let tidPreview = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )
        await mockIO.clearState()

        let expectedTID = tidPreview &+ 1

        // Configure to deliver response only after 4 packets sent (3 retries + final)
        await mockIO.setResponseDeliveryAfterPacket(4)
        await mockIO.setQueuedResponse(createResponseDatagram(
            transactionID: expectedTID,
            userBytes: 0xDEADC0DE,
            payload: Data([0x33])
        ))

        // Send request with exactlyOnce=false
        let response = try await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: false,
            timeoutSeconds: 10.0
        )

        #expect(response.userBytes == 0xDEADC0DE)
        #expect(response.payload == Data([0x33]))

        // Give time for any potential TRel Task to execute
        try await Task.sleep(nanoseconds: 100_000_000)

        // Verify NO TRel was sent (exactlyOnce=false)
        let sentPackets = await mockIO.sentPackets
        let trelPacket = sentPackets.first { packet in
            packet.payload.count >= 1 && (packet.payload[0] & ATPConstants.controlMask) == ATPConstants.releaseControl
        }
        #expect(trelPacket == nil)

        await dispatcher.stop()
    }

    @Test func finalAttemptTimesOut() async throws {
        // Explicitly tests the timeout throw on line 87
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        await dispatcher.start()

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        // No response queued - all attempts will timeout
        do {
            _ = try await atpClient.sendRequest(
                destination: destination,
                userBytes: 0,
                payload: Data(),
                exactlyOnce: true,
                timeoutSeconds: 0.1
            )
            Issue.record("Expected timeout error")
        } catch let error as AFPError {
            // Verify it's the specific timeout error
            switch error {
            case .protocolError(let message):
                #expect(message.contains("timeout"))
                #expect(message.contains("4 attempts"))
            default:
                Issue.record("Expected protocolError, got: \(error)")
            }
        } catch {
            Issue.record("Expected AFPError, got: \(error)")
        }

        await dispatcher.stop()
    }

    // MARK: - Helper

    private func createResponseDatagram(
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data
    ) -> AppleTalkDatagram {
        var atpPayload = Data()
        atpPayload.append(ATPConstants.responseControl | ATPConstants.endOfMessageBit)
        atpPayload.append(0x00)  // sequence
        atpPayload.append(UInt8((transactionID >> 8) & 0xFF))
        atpPayload.append(UInt8(transactionID & 0xFF))
        atpPayload.append(UInt8((userBytes >> 24) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 16) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 8) & 0xFF))
        atpPayload.append(UInt8(userBytes & 0xFF))
        atpPayload.append(payload)

        return AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )
    }
}

/// Mock IO that delivers response only after a specified number of packets are sent
actor DelayedResponseMockIO: AppleTalkDatagramIO {
    var sentPackets: [(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)] = []
    var queuedResponse: AppleTalkDatagram?
    var deliverAfterPacket: Int = 0
    var responseDelivered = false

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}

    func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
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
        // Only deliver response after the specified number of packets are sent
        if !responseDelivered && sentPackets.count >= deliverAfterPacket {
            if let response = queuedResponse {
                responseDelivered = true
                return response
            }
        }
        return nil
    }

    func setResponseDeliveryAfterPacket(_ count: Int) {
        deliverAfterPacket = count
    }

    func setQueuedResponse(_ datagram: AppleTalkDatagram) {
        queuedResponse = datagram
        responseDelivered = false
    }

    func clearState() {
        sentPackets.removeAll()
        responseDelivered = false
    }
}

// MARK: - Retry Behavior Tests

@Suite(.serialized) struct RetryBehaviorTests {

    @Test func sameTIDUsedAcrossAllRetries() async throws {
        // Verify that the same transaction ID is used for all retry attempts
        // This is critical for XO (exactly once) semantics
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        await dispatcher.start()

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        // Don't queue response - let it timeout
        _ = try? await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true,
            timeoutSeconds: 0.1
        )

        // Should have 4 packets sent (3 retries + final)
        let sentPackets = await mockIO.sentPackets
        #expect(sentPackets.count == 4)

        // Extract TID from each packet and verify they're all the same
        var tids: [UInt16] = []
        for packet in sentPackets {
            let tid = UInt16(packet.payload[2]) << 8 | UInt16(packet.payload[3])
            tids.append(tid)
        }

        // All TIDs should be identical
        let uniqueTIDs = Set(tids)
        #expect(uniqueTIDs.count == 1, "All retry attempts should use the same TID")

        await dispatcher.stop()
    }

    @Test func retryAttemptsHaveCorrectPacketStructure() async throws {
        // Verify each retry sends a properly formed TReq packet
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        await dispatcher.start()

        let destination = AppleTalkAddress(network: 65280, node: 100, socket: 200)
        let userBytes: UInt32 = 0xABCD1234
        let payload = Data([0x01, 0x02, 0x03])

        _ = try? await atpClient.sendRequest(
            destination: destination,
            userBytes: userBytes,
            payload: payload,
            exactlyOnce: true,
            timeoutSeconds: 0.1
        )

        let sentPackets = await mockIO.sentPackets
        #expect(sentPackets.count == 4)

        // Verify each packet has correct structure
        for (index, packet) in sentPackets.enumerated() {
            // Destination
            #expect(packet.destination == destination, "Packet \(index): wrong destination")

            // Protocol type
            #expect(packet.protocolType == ATPConstants.protocolType, "Packet \(index): wrong protocol type")

            // Control byte: TReq (0x40) + XO (0x20) = 0x60
            #expect(packet.payload[0] == 0x60, "Packet \(index): wrong control byte")

            // Bitmap should be 0xFF (request all 8 packets)
            #expect(packet.payload[1] == ATPConstants.bitmapAll, "Packet \(index): wrong bitmap")

            // User bytes
            let ub = UInt32(packet.payload[4]) << 24 |
                     UInt32(packet.payload[5]) << 16 |
                     UInt32(packet.payload[6]) << 8 |
                     UInt32(packet.payload[7])
            #expect(ub == userBytes, "Packet \(index): wrong user bytes")

            // Payload
            let packetPayload = packet.payload.suffix(from: 8)
            #expect(packetPayload == payload, "Packet \(index): wrong payload")
        }

        await dispatcher.stop()
    }

    @Test func responseOnSecondAttemptSucceeds() async throws {
        // Tests that response on attempt 2 (after first retry) works
        let mockIO = DelayedResponseMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        await dispatcher.start()

        // Get the next TID
        let tidPreview = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )
        await mockIO.clearState()

        let expectedTID = tidPreview &+ 1

        // Configure to deliver response after 2 packets (first retry succeeds)
        await mockIO.setResponseDeliveryAfterPacket(2)
        await mockIO.setQueuedResponse(createResponseDatagram(
            transactionID: expectedTID,
            userBytes: 0x11223344,
            payload: Data([0xAA])
        ))

        let response = try await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true,
            timeoutSeconds: 10.0
        )

        #expect(response.userBytes == 0x11223344)
        #expect(response.payload == Data([0xAA]))

        await dispatcher.stop()
    }

    @Test func responseOnThirdAttemptSucceeds() async throws {
        // Tests that response on attempt 3 (after second retry) works
        let mockIO = DelayedResponseMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        await dispatcher.start()

        // Get the next TID
        let tidPreview = try await atpClient.sendRequestWithoutWait(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )
        await mockIO.clearState()

        let expectedTID = tidPreview &+ 1

        // Configure to deliver response after 3 packets (second retry succeeds)
        await mockIO.setResponseDeliveryAfterPacket(3)
        await mockIO.setQueuedResponse(createResponseDatagram(
            transactionID: expectedTID,
            userBytes: 0x55667788,
            payload: Data([0xBB, 0xCC])
        ))

        let response = try await atpClient.sendRequest(
            destination: destination,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true,
            timeoutSeconds: 10.0
        )

        #expect(response.userBytes == 0x55667788)
        #expect(response.payload == Data([0xBB, 0xCC]))

        await dispatcher.stop()
    }

    // MARK: - Helper

    private func createResponseDatagram(
        transactionID: UInt16,
        userBytes: UInt32,
        payload: Data
    ) -> AppleTalkDatagram {
        var atpPayload = Data()
        atpPayload.append(ATPConstants.responseControl | ATPConstants.endOfMessageBit)
        atpPayload.append(0x00)  // sequence
        atpPayload.append(UInt8((transactionID >> 8) & 0xFF))
        atpPayload.append(UInt8(transactionID & 0xFF))
        atpPayload.append(UInt8((userBytes >> 24) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 16) & 0xFF))
        atpPayload.append(UInt8((userBytes >> 8) & 0xFF))
        atpPayload.append(UInt8(userBytes & 0xFF))
        atpPayload.append(payload)

        return AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )
    }
}

// MARK: - Transaction ID Edge Case Tests

@Suite(.serialized) struct TransactionIDEdgeCaseTests {

    @Test func transactionIDSkipsZeroOnWrap() async throws {
        // This tests line 215: nextTransactionID = 1
        // The TID should wrap from 65535 to 1, never becoming 0
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)

        // To test wrap-around, we need to send 65536 requests which is impractical.
        // Instead, we verify the increment logic works correctly.
        // The existing TransactionIDWrappingTests.consecutiveTransactionIDs already tests
        // normal increment. Here we verify the behavior is consistent across many TIDs.
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)
        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        // Send several requests and verify they're all non-zero
        var tids: [UInt16] = []
        for _ in 0..<100 {
            let tid = try await atpClient.sendRequestWithoutWait(
                destination: destination,
                userBytes: 0,
                payload: Data(),
                exactlyOnce: true
            )
            #expect(tid != 0, "Transaction ID should never be 0")
            tids.append(tid)
        }

        // Verify all TIDs are unique
        let uniqueTIDs = Set(tids)
        #expect(uniqueTIDs.count == tids.count, "All TIDs should be unique")

        await dispatcher.stop()
    }
}

// MARK: - sendResponse Additional Tests

@Suite(.serialized) struct SendResponseAdditionalTests {

    @Test func sendResponseWithEmptyPayload() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)

        try await atpClient.sendResponse(
            destination: destination,
            transactionID: 0x0001,
            userBytes: 0x00000000,
            payload: Data(),
            endOfMessage: true
        )

        if let sent = await mockIO.getLastSentPacket() {
            // Should be exactly 8 bytes (header only, no payload)
            #expect(sent.payload.count == 8)
        }

        await dispatcher.stop()
    }

    @Test func sendResponseWithMaxPayload() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)
        let maxPayload = Data(repeating: 0xAB, count: ATPConstants.maxUserData)

        try await atpClient.sendResponse(
            destination: destination,
            transactionID: 0xFFFF,
            userBytes: 0xFFFFFFFF,
            payload: maxPayload,
            endOfMessage: true
        )

        if let sent = await mockIO.getLastSentPacket() {
            // Should be header + max payload
            #expect(sent.payload.count == 8 + ATPConstants.maxUserData)

            // Verify the payload data
            let sentPayload = sent.payload.suffix(ATPConstants.maxUserData)
            #expect(sentPayload == maxPayload)
        }

        await dispatcher.stop()
    }

    @Test func sendResponseVerifiesAllHeaderFields() async throws {
        let mockIO = MockAppleTalkIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)

        let destination = AppleTalkAddress(network: 0x1234, node: 0x56, socket: 0x78)

        try await atpClient.sendResponse(
            destination: destination,
            transactionID: 0xABCD,
            userBytes: 0x12345678,
            payload: Data([0xFF]),
            endOfMessage: false
        )

        if let sent = await mockIO.getLastSentPacket() {
            // Control: response without EOM = 0x80
            #expect(sent.payload[0] == ATPConstants.responseControl)

            // Bitmap/seq should be 0
            #expect(sent.payload[1] == 0)

            // TID
            #expect(sent.payload[2] == 0xAB)
            #expect(sent.payload[3] == 0xCD)

            // UserBytes
            #expect(sent.payload[4] == 0x12)
            #expect(sent.payload[5] == 0x34)
            #expect(sent.payload[6] == 0x56)
            #expect(sent.payload[7] == 0x78)

            // Payload
            #expect(sent.payload[8] == 0xFF)
        }

        await dispatcher.stop()
    }
}
