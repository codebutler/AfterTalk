// ATPClientTests.swift
// Tests
//
// Unit tests for ATP (AppleTalk Transaction Protocol) client

import XCTest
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

final class ATPConstantsTests: XCTestCase {

    func testProtocolType() {
        XCTAssertEqual(ATPConstants.protocolType, 0x03)
    }

    func testHeaderSize() {
        XCTAssertEqual(ATPConstants.headerSize, 8)
    }

    func testControlCodes() {
        XCTAssertEqual(ATPConstants.requestControl, 0x40)
        XCTAssertEqual(ATPConstants.responseControl, 0x80)
        XCTAssertEqual(ATPConstants.releaseControl, 0xC0)
        XCTAssertEqual(ATPConstants.controlMask, 0xC0)
    }

    func testControlBits() {
        XCTAssertEqual(ATPConstants.exactlyOnceBit, 0x20)
        XCTAssertEqual(ATPConstants.endOfMessageBit, 0x10)
        XCTAssertEqual(ATPConstants.bitmapSingle, 0x01)
    }

    func testRequestControlWithExactlyOnce() {
        let ctrl = ATPConstants.requestControl(exactlyOnce: true)
        XCTAssertEqual(ctrl, 0x60)  // 0x40 | 0x20
        XCTAssertTrue((ctrl & ATPConstants.exactlyOnceBit) != 0)
    }

    func testRequestControlWithoutExactlyOnce() {
        let ctrl = ATPConstants.requestControl(exactlyOnce: false)
        XCTAssertEqual(ctrl, 0x40)
        XCTAssertFalse((ctrl & ATPConstants.exactlyOnceBit) != 0)
    }
}

// MARK: - AEP Constants Tests

final class AEPConstantsTests: XCTestCase {

    func testProtocolType() {
        XCTAssertEqual(AEPConstants.protocolType, 0x04)
    }

    func testEchoerSocket() {
        XCTAssertEqual(AEPConstants.echoerSocket, 4)
    }

    func testFunctions() {
        XCTAssertEqual(AEPConstants.echoRequest, 1)
        XCTAssertEqual(AEPConstants.echoReply, 2)
    }
}

// MARK: - ATP Header Tests

final class ATPHeaderTests: XCTestCase {

    func testHeaderInit() {
        let header = ATPHeader(
            control: 0x80,
            bitmapOrSeq: 0x01,
            transactionID: 0x1234,
            userBytes: 0xDEADBEEF,
            payload: Data([0x01, 0x02, 0x03])
        )

        XCTAssertEqual(header.control, 0x80)
        XCTAssertEqual(header.bitmapOrSeq, 0x01)
        XCTAssertEqual(header.transactionID, 0x1234)
        XCTAssertEqual(header.userBytes, 0xDEADBEEF)
        XCTAssertEqual(header.payload, Data([0x01, 0x02, 0x03]))
    }

    func testHeaderIsRequest() {
        let requestHeader = ATPHeader(
            control: ATPConstants.requestControl,
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )
        XCTAssertEqual(requestHeader.control & ATPConstants.controlMask, ATPConstants.requestControl)
    }

    func testHeaderIsResponse() {
        let responseHeader = ATPHeader(
            control: ATPConstants.responseControl | ATPConstants.endOfMessageBit,
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )
        XCTAssertEqual(responseHeader.control & ATPConstants.controlMask, ATPConstants.responseControl)
    }

    func testHeaderIsRelease() {
        let releaseHeader = ATPHeader(
            control: ATPConstants.releaseControl,
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )
        XCTAssertEqual(releaseHeader.control & ATPConstants.controlMask, ATPConstants.releaseControl)
    }
}

// MARK: - ATP Response Tests

final class ATPResponseTests: XCTestCase {

    func testResponseInit() {
        let response = ATPResponse(userBytes: 0x12345678, payload: Data([0xAA, 0xBB]))

        XCTAssertEqual(response.userBytes, 0x12345678)
        XCTAssertEqual(response.payload, Data([0xAA, 0xBB]))
    }

    func testResponseWithEmptyPayload() {
        let response = ATPResponse(userBytes: 0, payload: Data())

        XCTAssertEqual(response.userBytes, 0)
        XCTAssertEqual(response.payload.count, 0)
    }
}

// MARK: - ATP Client Tests

final class ATPClientTests: XCTestCase {

    var mockIO: MockAppleTalkIO!
    var dispatcher: AppleTalkPacketDispatcher!
    var atpClient: ATPClient!

    override func setUp() async throws {
        mockIO = MockAppleTalkIO()
        dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        atpClient = ATPClient(dispatcher: dispatcher, sourceSocket: 250)
    }

    override func tearDown() async throws {
        await dispatcher.stop()
        dispatcher = nil
        atpClient = nil
        mockIO = nil
    }

    // MARK: - Header Parsing Tests

    func testParseHeaderValid() async {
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

        XCTAssertNotNil(header)
        XCTAssertEqual(header?.control, 0x80)
        XCTAssertEqual(header?.transactionID, 0x1234)
        XCTAssertEqual(header?.userBytes, 0xDEADBEEF)
        XCTAssertEqual(header?.payload, Data([0x01, 0x02, 0x03]))
    }

    func testParseHeaderTooShort() async {
        let data = Data([0x80, 0x00, 0x12, 0x34])  // Only 4 bytes, need 8

        let header = atpClient.parseHeader(data)

        XCTAssertNil(header)
    }

    func testParseHeaderEmpty() async {
        let header = atpClient.parseHeader(Data())

        XCTAssertNil(header)
    }

    func testParseHeaderExactlyMinimum() async {
        // Exactly 8 bytes (minimum)
        let data = Data([0x80, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])

        let header = atpClient.parseHeader(data)

        XCTAssertNotNil(header)
        XCTAssertEqual(header?.payload.count, 0)  // No payload
    }

    // MARK: - Packet Building Tests

    func testSendRequestBuildsCorrectPacket() async throws {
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
        XCTAssertGreaterThan(sentCount, 0)

        if let sent = await mockIO.getLastSentPacket() {
            XCTAssertEqual(sent.destination, destination)
            XCTAssertEqual(sent.sourceSocket, 250)
            XCTAssertEqual(sent.protocolType, ATPConstants.protocolType)

            // Verify ATP header in payload
            XCTAssertGreaterThanOrEqual(sent.payload.count, 8)
            let control = sent.payload[0]
            XCTAssertEqual(control & ATPConstants.controlMask, ATPConstants.requestControl)
            XCTAssertTrue((control & ATPConstants.exactlyOnceBit) != 0)  // XO bit set

            // Verify user bytes
            let ub = UInt32(sent.payload[4]) << 24 |
                     UInt32(sent.payload[5]) << 16 |
                     UInt32(sent.payload[6]) << 8 |
                     UInt32(sent.payload[7])
            XCTAssertEqual(ub, userBytes)
        }
    }

    func testSendResponseBuildsCorrectPacket() async throws {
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
        XCTAssertEqual(sentCount, 1)

        if let sent = await mockIO.getLastSentPacket() {
            XCTAssertEqual(sent.destination, destination)
            XCTAssertEqual(sent.protocolType, ATPConstants.protocolType)

            // Verify control byte has response and EOM
            let control = sent.payload[0]
            XCTAssertEqual(control & ATPConstants.controlMask, ATPConstants.responseControl)
            XCTAssertTrue((control & ATPConstants.endOfMessageBit) != 0)

            // Verify TID
            let tid = UInt16(sent.payload[2]) << 8 | UInt16(sent.payload[3])
            XCTAssertEqual(tid, transactionID)

            // Verify user bytes
            let ub = UInt32(sent.payload[4]) << 24 |
                     UInt32(sent.payload[5]) << 16 |
                     UInt32(sent.payload[6]) << 8 |
                     UInt32(sent.payload[7])
            XCTAssertEqual(ub, userBytes)

            // Verify payload
            XCTAssertEqual(sent.payload.suffix(3), payload)
        }
    }

    func testSendResponseWithoutEOM() async throws {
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
            XCTAssertFalse((control & ATPConstants.endOfMessageBit) != 0)
        }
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

final class ATPParsedResponseTests: XCTestCase {

    func testParsedResponseInit() {
        let response = ATPParsedResponse(
            sequence: 5,
            userBytes: 0x12345678,
            payload: Data([0xAA]),
            isEndOfMessage: true
        )

        XCTAssertEqual(response.sequence, 5)
        XCTAssertEqual(response.userBytes, 0x12345678)
        XCTAssertEqual(response.payload, Data([0xAA]))
        XCTAssertTrue(response.isEndOfMessage)
    }
}
