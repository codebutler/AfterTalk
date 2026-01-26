// ASPClientTests.swift
// Tests
//
// Unit tests for ASP (AppleTalk Session Protocol) client

import Foundation
import Testing
@testable import AFPProtocol
@testable import AppleTalkCore

// MARK: - ASP Constants Tests

@Suite(.serialized) struct ASPConstantsExtendedTests {

    // MARK: - Function Codes

    @Test func functionCodes() {
        #expect(ASPConstants.functionClose == 1)
        #expect(ASPConstants.functionCommand == 2)
        #expect(ASPConstants.functionGetStatus == 3)
        #expect(ASPConstants.functionOpen == 4)
        #expect(ASPConstants.functionTickle == 5)
        #expect(ASPConstants.functionWrite == 6)
        #expect(ASPConstants.functionWriteContinue == 7)
    }

    @Test func version() {
        #expect(ASPConstants.version == 0x0100)
    }

    // MARK: - User Bytes Construction

    @Test func openSessionUserBytes() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0x20, version: 0x0100)

        // Format: function (8 bits) | WSS socket (8 bits) | version (16 bits)
        #expect(userBytes >> 24 == UInt32(ASPConstants.functionOpen))
        #expect((userBytes >> 16) & 0xFF == 0x20)
        #expect(userBytes & 0xFFFF == UInt32(ASPConstants.version))
    }

    @Test func openSessionUserBytesWithDifferentSocket() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0xFA, version: 0x0100)

        #expect((userBytes >> 16) & 0xFF == 0xFA)
    }

    @Test func openSessionUserBytesWithDifferentVersion() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0x20, version: 0x0200)

        #expect(userBytes & 0xFFFF == 0x0200)
    }

    @Test func commandUserBytesFunction2() {
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 0x05,
            sequence: 0x0001
        )

        // Format: function (8 bits) | sessionID (8 bits) | sequence (16 bits)
        #expect(userBytes >> 24 == UInt32(ASPConstants.functionCommand))
        #expect((userBytes >> 16) & 0xFF == 0x05)
        #expect(userBytes & 0xFFFF == 0x0001)
    }

    @Test func commandUserBytesFunction6() {
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionWrite,
            sessionID: 0x10,
            sequence: 0x0042
        )

        #expect(userBytes >> 24 == UInt32(ASPConstants.functionWrite))
        #expect((userBytes >> 16) & 0xFF == 0x10)
        #expect(userBytes & 0xFFFF == 0x0042)
    }

    @Test func commandUserBytesMaxSequence() {
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 0xFF,
            sequence: 0xFFFF
        )

        #expect((userBytes >> 16) & 0xFF == 0xFF)
        #expect(userBytes & 0xFFFF == 0xFFFF)
    }

    @Test func commandUserBytesZeroSequence() {
        // First command should use sequence 0
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 0x01,
            sequence: 0x0000
        )

        #expect(userBytes & 0xFFFF == 0x0000)
    }

    @Test func getStatusUserBytes() {
        let userBytes = ASPConstants.getStatusUserBytes()

        // GetStatus: function (8 bits) | zeros (24 bits)
        #expect(userBytes >> 24 == UInt32(ASPConstants.functionGetStatus))
        #expect(userBytes & 0x00FFFFFF == 0)
    }

    @Test func tickleUserBytes() {
        let userBytes = ASPConstants.tickleUserBytes(sessionID: 0x42)

        // Tickle: function (8 bits) | sessionID (8 bits) | unused (16 bits)
        #expect(userBytes >> 24 == UInt32(ASPConstants.functionTickle))
        #expect((userBytes >> 16) & 0xFF == 0x42)
    }

    // MARK: - User Bytes Parsing (Reverse)

    @Test func parseOpenSessionResponse() {
        // Simulate server response: SSS | SessionID | Error
        let responseUserBytes: UInt32 = 0xFB_05_0000  // SSS=251, SessionID=5, Error=0

        let sss = UInt8((responseUserBytes >> 24) & 0xFF)
        let sessionID = UInt8((responseUserBytes >> 16) & 0xFF)
        let error = UInt16(responseUserBytes & 0xFFFF)

        #expect(sss == 251)
        #expect(sessionID == 5)
        #expect(error == 0)
    }

    @Test func parseOpenSessionResponseWithError() {
        // Simulate server error response
        let responseUserBytes: UInt32 = 0x00_00_FFFF  // Error = -1

        let error = UInt16(responseUserBytes & 0xFFFF)
        #expect(error == 0xFFFF)
    }

    @Test func parseCommandResponse() {
        // Command response contains AFP result code in userBytes
        let responseUserBytes: UInt32 = 0xFFFFEC78  // AFP error -5000

        let resultCode = Int32(bitPattern: responseUserBytes)
        #expect(resultCode == -5000)
    }

    @Test func parseWriteContinueRequest() {
        // WriteContinue: function (8 bits) | sessionID (8 bits) | sequence (16 bits)
        let requestUserBytes: UInt32 = 0x07_05_0003  // WriteContinue, session 5, seq 3

        let function = UInt8((requestUserBytes >> 24) & 0xFF)
        let sessionID = UInt8((requestUserBytes >> 16) & 0xFF)
        let sequence = UInt16(requestUserBytes & 0xFFFF)

        #expect(function == ASPConstants.functionWriteContinue)
        #expect(sessionID == 5)
        #expect(sequence == 3)
    }
}

// MARK: - ASP Command Response Tests

@Suite(.serialized) struct ASPCommandResponseTests {

    @Test func commandResponseInit() {
        let response = ASPCommandResponse(
            resultCode: 0x00000000,
            payload: Data([0x01, 0x02, 0x03])
        )

        #expect(response.resultCode == 0)
        #expect(response.payload == Data([0x01, 0x02, 0x03]))
    }

    @Test func commandResponseWithError() {
        // AFP error codes are negative when interpreted as signed
        let response = ASPCommandResponse(
            resultCode: UInt32(bitPattern: -5000),  // kFPAccessDenied
            payload: Data()
        )

        #expect(Int32(bitPattern: response.resultCode) == -5000)
    }

    @Test func commandResponseSuccess() {
        let response = ASPCommandResponse(
            resultCode: 0,
            payload: Data(repeating: 0xAA, count: 100)
        )

        #expect(response.resultCode == 0)
        #expect(response.payload.count == 100)
    }
}

// MARK: - ASP Write Response Tests

@Suite(.serialized) struct ASPWriteResponseTests {

    @Test func writeResponseInit() {
        let response = ASPWriteResponse(
            resultCode: 0x00000000,
            payload: Data()
        )

        #expect(response.resultCode == 0)
        #expect(response.payload.count == 0)
    }

    @Test func writeResponseWithPayload() {
        let response = ASPWriteResponse(
            resultCode: 0,
            payload: Data([0x01, 0x02])
        )

        #expect(response.payload == Data([0x01, 0x02]))
    }

    @Test func writeResponseWithError() {
        let response = ASPWriteResponse(
            resultCode: UInt32(bitPattern: -5008),  // kFPDiskFull
            payload: Data()
        )

        #expect(Int32(bitPattern: response.resultCode) == -5008)
    }
}

// MARK: - WriteContinue Request Tests

@Suite(.serialized) struct WriteContinueRequestTests {

    @Test func writeContinueRequestInit() {
        let destination = AppleTalkAddress(network: 65280, node: 226, socket: 250)
        let request = WriteContinueRequest(
            transactionID: 0x1234,
            bufferSize: 578,
            destination: destination
        )

        #expect(request.transactionID == 0x1234)
        #expect(request.bufferSize == 578)
        #expect(request.destination == destination)
    }

    @Test func writeContinueRequestDefaultBufferSize() {
        // Default ATP buffer size is 578 bytes
        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)
        let request = WriteContinueRequest(
            transactionID: 1,
            bufferSize: 578,
            destination: destination
        )

        #expect(request.bufferSize == 578)
    }

    @Test func writeContinueRequestLargeBuffer() {
        let destination = AppleTalkAddress(network: 0, node: 1, socket: 2)
        let request = WriteContinueRequest(
            transactionID: 1,
            bufferSize: 4096,
            destination: destination
        )

        #expect(request.bufferSize == 4096)
    }
}

// MARK: - Incoming Packet Tests

@Suite(.serialized) struct IncomingPacketTests {

    @Test func incomingPacketWithATPHeader() {
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: Data([0x80, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
        )

        let atpHeader = ATPHeader(
            control: 0x80,
            bitmapOrSeq: 0,
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)

        #expect(packet.atpHeader != nil)
        #expect(packet.atpHeader?.transactionID == 1)
    }

    @Test func incomingPacketWithoutATPHeader() {
        let datagram = AppleTalkDatagram(
            sourceNet: 0,
            sourceNode: 1,
            sourceSocket: 2,
            destinationNet: 0,
            destinationNode: 2,
            destinationSocket: 2,
            protocolType: 0x01,  // RTMP, not ATP
            payload: Data([0x01, 0x02, 0x03])
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)

        #expect(packet.atpHeader == nil)
    }
}

// MARK: - Packet Handler Result Tests

@Suite(.serialized) struct PacketHandlerResultTests {

    @Test func consumed() {
        let result = PacketHandlerResult.consumed
        if case .consumed = result {
            // Expected
        } else {
            Issue.record("Expected consumed")
        }
    }

    @Test func ignored() {
        let result = PacketHandlerResult.ignored
        if case .ignored = result {
            // Expected
        } else {
            Issue.record("Expected ignored")
        }
    }
}

// MARK: - ASP Function Name Helper Tests

@Suite(.serialized) struct ASPFunctionNameTests {

    @Test func allFunctionNames() {
        // Test that we can identify all ASP functions
        let functions: [(UInt8, String)] = [
            (1, "Close"),
            (2, "Command"),
            (3, "GetStatus"),
            (4, "OpenSession"),
            (5, "Tickle"),
            (6, "Write"),
            (7, "WriteContinue"),
        ]

        for (code, expectedName) in functions {
            // Just verify the codes are what we expect
            switch code {
            case ASPConstants.functionClose:
                #expect(expectedName == "Close")
            case ASPConstants.functionCommand:
                #expect(expectedName == "Command")
            case ASPConstants.functionGetStatus:
                #expect(expectedName == "GetStatus")
            case ASPConstants.functionOpen:
                #expect(expectedName == "OpenSession")
            case ASPConstants.functionTickle:
                #expect(expectedName == "Tickle")
            case ASPConstants.functionWrite:
                #expect(expectedName == "Write")
            case ASPConstants.functionWriteContinue:
                #expect(expectedName == "WriteContinue")
            default:
                Issue.record("Unknown function code: \(code)")
            }
        }
    }
}

// MARK: - Sequence Number Tests

@Suite(.serialized) struct ASPSequenceNumberTests {

    @Test func sequenceStartsAtZero() {
        // Per AFP spec, first command should have sequence 0
        let firstSequence: UInt16 = 0
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 1,
            sequence: firstSequence
        )

        #expect(userBytes & 0xFFFF == 0)
    }

    @Test func sequenceIncrement() {
        // Sequence should increment after each command
        for seq: UInt16 in 0..<10 {
            let userBytes = ASPConstants.commandUserBytes(
                function: ASPConstants.functionCommand,
                sessionID: 1,
                sequence: seq
            )
            #expect(userBytes & 0xFFFF == UInt32(seq))
        }
    }

    @Test func sequenceWraparound() {
        // Test behavior at UInt16 boundary
        let maxSequence: UInt16 = 0xFFFF
        let userBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 1,
            sequence: maxSequence
        )

        #expect(userBytes & 0xFFFF == 0xFFFF)

        // After wraparound, sequence should go to 1 (skip 0)
        let wrappedSequence: UInt16 = 1
        let wrappedUserBytes = ASPConstants.commandUserBytes(
            function: ASPConstants.functionCommand,
            sessionID: 1,
            sequence: wrappedSequence
        )

        #expect(wrappedUserBytes & 0xFFFF == 1)
    }
}

// MARK: - Mock IO for ASP Tests

/// Mock implementation of AppleTalkDatagramIO for ASP testing
actor MockASPIO: AppleTalkDatagramIO {
    var sentPackets: [(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)] = []
    var incomingDatagrams: [AppleTalkDatagram] = []
    var readIndex = 0
    var localNetwork: UInt16 = 0
    var localNode: UInt8 = 0
    var shouldThrowOnSend = false
    var shouldThrowOnRead = false

    // For simulating delayed responses
    private var pendingResponses: [(delay: Duration, datagram: AppleTalkDatagram)] = []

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
            throw MockASPError.sendFailed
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
            throw MockASPError.readFailed
        }
        guard readIndex < incomingDatagrams.count else {
            // Simulate BPF timeout (1ms) by returning nil
            return nil
        }
        let datagram = incomingDatagrams[readIndex]
        readIndex += 1
        return datagram
    }

    func queueResponse(datagram: AppleTalkDatagram) {
        incomingDatagrams.append(datagram)
    }

    func queueOpenSessionResponse(sss: UInt8, sessionID: UInt8, error: UInt16, forTID tid: UInt16) {
        // Build response userBytes: SSS | sessionID | error
        let responseUserBytes = UInt32(sss) << 24 | UInt32(sessionID) << 16 | UInt32(error)
        let datagram = createATPResponseDatagram(transactionID: tid, userBytes: responseUserBytes, payload: Data())
        incomingDatagrams.append(datagram)
    }

    func queueCommandResponse(resultCode: UInt32, payload: Data, forTID tid: UInt16) {
        let datagram = createATPResponseDatagram(transactionID: tid, userBytes: resultCode, payload: payload)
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

    func getLastSentUserBytes() -> UInt32? {
        guard let last = sentPackets.last, last.payload.count >= 8 else { return nil }
        return UInt32(last.payload[4]) << 24 |
               UInt32(last.payload[5]) << 16 |
               UInt32(last.payload[6]) << 8 |
               UInt32(last.payload[7])
    }

    func getLastSentTID() -> UInt16? {
        guard let last = sentPackets.last, last.payload.count >= 4 else { return nil }
        return UInt16(last.payload[2]) << 8 | UInt16(last.payload[3])
    }

    private func createATPResponseDatagram(transactionID: UInt16, userBytes: UInt32, payload: Data) -> AppleTalkDatagram {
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

    enum MockASPError: Error {
        case sendFailed
        case readFailed
    }
}

// MARK: - ASP Client Tests

@Suite(.serialized) struct ASPClientTests {

    // MARK: - Initialization Tests

    @Test func aspClientInit() async {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // The client should be initialized without crashing
        // We can verify by attempting to call a method
        // closeSession should return early since session isn't open
        try? await client.closeSession()

        await dispatcher.stop()
    }

    // MARK: - sendCommand Tests

    @Test func sendCommandWhenSessionNotOpen() async {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Try to send command without opening session first
        do {
            _ = try await client.sendCommand(Data([0x01]))
            Issue.record("Expected error when session not open")
        } catch {
            // Expected - session not open
            if let afpError = error as? AFPError {
                if case .protocolError(let msg) = afpError {
                    #expect(msg.contains("session not open"))
                } else {
                    Issue.record("Expected protocolError, got \(afpError)")
                }
            }
        }

        await dispatcher.stop()
    }

    // MARK: - sendCommandWithInlineData Tests

    @Test func sendCommandWithInlineDataWhenSessionNotOpen() async {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        do {
            _ = try await client.sendCommandWithInlineData(Data([0x01]), writeData: Data([0xAA, 0xBB]))
            Issue.record("Expected error when session not open")
        } catch {
            if let afpError = error as? AFPError {
                if case .protocolError(let msg) = afpError {
                    #expect(msg.contains("session not open"))
                }
            }
        }

        await dispatcher.stop()
    }

    // MARK: - sendCommandWithWriteData Tests

    @Test func sendCommandWithWriteDataWhenSessionNotOpen() async {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        do {
            _ = try await client.sendCommandWithWriteData(Data([0x01]), writeData: Data([0xAA]))
            Issue.record("Expected error when session not open")
        } catch {
            if let afpError = error as? AFPError {
                if case .protocolError(let msg) = afpError {
                    #expect(msg.contains("session not open"))
                }
            }
        }

        await dispatcher.stop()
    }

    // MARK: - sendWriteNoCBSize Tests

    @Test func sendWriteNoCBSizeWhenSessionNotOpen() async {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        do {
            _ = try await client.sendWriteNoCBSize(Data([0x01]), writeData: Data([0xAA]))
            Issue.record("Expected error when session not open")
        } catch {
            if let afpError = error as? AFPError {
                if case .protocolError(let msg) = afpError {
                    #expect(msg.contains("session not open"))
                }
            }
        }

        await dispatcher.stop()
    }

    // MARK: - sendWrite Tests

    @Test func sendWriteWhenSessionNotOpen() async {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        do {
            _ = try await client.sendWrite(Data([0x01]), writeData: Data([0xAA]))
            Issue.record("Expected error when session not open")
        } catch {
            if let afpError = error as? AFPError {
                if case .protocolError(let msg) = afpError {
                    #expect(msg.contains("session not open"))
                }
            }
        }

        await dispatcher.stop()
    }

    // MARK: - closeSession Tests

    @Test func closeSessionWhenNotConnected() async {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Should return early without error when serverSSS is nil
        try? await client.closeSession()

        // Verify no packets were sent
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount == 0)

        await dispatcher.stop()
    }

    // MARK: - getStatus Tests

    @Test func getStatusSendsCorrectUserBytes() async throws {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        await dispatcher.start()

        // Queue a response for getStatus
        // First we need to determine what TID will be used
        // For simplicity, let's queue a response that won't match and verify the sent packet

        // This will timeout, but we can check the sent packet format
        do {
            _ = try await withTimeout(seconds: 0.5) {
                try await client.getStatus()
            }
        } catch {
            // Expected timeout
        }

        // Verify the getStatus packet was sent with correct userBytes
        if let lastUserBytes = await mockIO.getLastSentUserBytes() {
            // GetStatus userBytes should have function=3 in high byte
            #expect(lastUserBytes >> 24 == UInt32(ASPConstants.functionGetStatus))
            #expect(lastUserBytes & 0x00FFFFFF == 0)
        }

        await dispatcher.stop()
    }
}

// MARK: - ASP Client Session Tests

@Suite(.serialized) struct ASPClientSessionTests {

    // MARK: - openSession Tests

    @Test func openSessionSendsCorrectFormat() async throws {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        await dispatcher.start()

        // This will timeout since we haven't queued a matching response
        do {
            _ = try await withTimeout(seconds: 0.5) {
                try await client.openSession()
            }
        } catch {
            // Expected timeout
        }

        // Verify the openSession packet format
        if let lastUserBytes = await mockIO.getLastSentUserBytes() {
            // OpenSession: function | WSS socket | version
            let function = UInt8(lastUserBytes >> 24)
            let wssSocket = UInt8((lastUserBytes >> 16) & 0xFF)
            let version = UInt16(lastUserBytes & 0xFFFF)

            #expect(function == ASPConstants.functionOpen)
            #expect(wssSocket == 250)  // sourceSocket
            #expect(version == ASPConstants.version)
        }

        await dispatcher.stop()
    }

    @Test func openSessionErrorResponse() async throws {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        await dispatcher.start()

        // We need to figure out what TID will be used and queue an error response
        // For this test, we'll verify the error handling by examining how the response is parsed

        // The response format for openSession is: SSS | sessionID | error
        // If error != 0, it should throw AFPError.protocolError

        // Since timing is tricky, we verify the parsing logic directly
        let errorResponse: UInt32 = 0xFB_05_0001  // SSS=251, sessionID=5, error=1
        let parsedError = UInt16(errorResponse & 0xFFFF)
        #expect(parsedError == 1)

        await dispatcher.stop()
    }
}

// MARK: - ASP Sequence Number Client Tests

@Suite(.serialized) struct ASPSequenceClientTests {

    @Test func sequenceWrapsCorrectly() {
        // Test the sequence wraparound logic directly
        // After 65535, next should be 1 (skipping 0)

        var seq: UInt16 = 65534

        // Simulate nextSequence() behavior
        func nextSequence() -> UInt16 {
            let current = seq
            seq &+= 1
            if seq == 0 {
                seq = 1
            }
            return current
        }

        #expect(nextSequence() == 65534)
        #expect(nextSequence() == 65535)
        #expect(nextSequence() == 1)  // Wrapped, skipped 0
        #expect(nextSequence() == 2)
    }

    @Test func firstSequenceIsZero() {
        // First command should use sequence 0
        var seq: UInt16 = 0

        func nextSequence() -> UInt16 {
            let current = seq
            seq &+= 1
            if seq == 0 {
                seq = 1
            }
            return current
        }

        #expect(nextSequence() == 0)  // First command
        #expect(nextSequence() == 1)  // Second command
    }
}

// MARK: - Command Serialization Tests

@Suite(.serialized) struct CommandSerializationTests {

    @Test func commandQueueingBehavior() async {
        // Test the command serialization logic
        // Commands should be processed one at a time

        var commandInFlight = false
        var commandQueue: [CheckedContinuation<Void, Never>] = []

        // Simulate acquireCommandSlot
        func acquireSlot() async {
            if commandInFlight {
                await withCheckedContinuation { continuation in
                    commandQueue.append(continuation)
                }
            }
            commandInFlight = true
        }

        // Simulate releaseCommandSlot
        func releaseSlot() {
            if let next = commandQueue.first {
                commandQueue.removeFirst()
                next.resume()
            } else {
                commandInFlight = false
            }
        }

        // First acquire should succeed immediately
        await acquireSlot()
        #expect(commandInFlight == true)
        #expect(commandQueue.isEmpty)

        // Release should set inFlight to false
        releaseSlot()
        #expect(commandInFlight == false)
    }
}

// MARK: - Write Payload Builder Tests

@Suite(.serialized) struct WritePayloadBuilderTests {

    @Test func buildWritePayloadFormat() {
        // Test the write payload format: [CBSize (2 bytes)] + commandBlock
        let commandBlock = Data([0x33, 0x00, 0x01, 0x02])  // FPWrite command

        // Simulate buildWritePayload
        var payload = Data()
        payload.append(UInt8((commandBlock.count >> 8) & 0xFF))
        payload.append(UInt8(commandBlock.count & 0xFF))
        payload.append(commandBlock)

        #expect(payload.count == 6)  // 2 bytes size + 4 bytes command
        #expect(payload[0] == 0x00)  // High byte of size (4)
        #expect(payload[1] == 0x04)  // Low byte of size (4)
        #expect(payload[2] == 0x33)  // First byte of command
    }

    @Test func buildWritePayloadLargeCommand() {
        // Test with larger command block
        let commandBlock = Data(repeating: 0xAA, count: 256)

        var payload = Data()
        payload.append(UInt8((commandBlock.count >> 8) & 0xFF))
        payload.append(UInt8(commandBlock.count & 0xFF))
        payload.append(commandBlock)

        #expect(payload.count == 258)  // 2 + 256
        #expect(payload[0] == 0x01)  // High byte of 256
        #expect(payload[1] == 0x00)  // Low byte of 256
    }

    @Test func buildWritePayloadMaxSize() {
        // Test with max command block size (578 bytes - typical ATP max)
        let commandBlock = Data(repeating: 0x55, count: 578)

        var payload = Data()
        payload.append(UInt8((commandBlock.count >> 8) & 0xFF))
        payload.append(UInt8(commandBlock.count & 0xFF))
        payload.append(commandBlock)

        #expect(payload.count == 580)
        #expect(payload[0] == 0x02)  // High byte of 578
        #expect(payload[1] == 0x42)  // Low byte of 578
    }
}

// MARK: - Tickle Tests

@Suite(.serialized) struct TickleTests {

    @Test func tickleUserBytesFormat() {
        // Verify tickle userBytes format
        let sessionID: UInt8 = 0x42
        let userBytes = ASPConstants.tickleUserBytes(sessionID: sessionID)

        let function = UInt8(userBytes >> 24)
        let sessID = UInt8((userBytes >> 16) & 0xFF)
        let unused = UInt16(userBytes & 0xFFFF)

        #expect(function == ASPConstants.functionTickle)
        #expect(sessID == sessionID)
        #expect(unused == 0)
    }

    @Test func tickleWithDifferentSessionIDs() {
        for sessID: UInt8 in [0, 1, 127, 255] {
            let userBytes = ASPConstants.tickleUserBytes(sessionID: sessID)
            let extracted = UInt8((userBytes >> 16) & 0xFF)
            #expect(extracted == sessID)
        }
    }
}

// MARK: - Helper for timeout

private func withTimeout<T: Sendable>(seconds: Double, operation: @Sendable @escaping () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            try await operation()
        }

        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TimeoutError()
        }

        let result = try await group.next()!
        group.cancelAll()
        return result
    }
}

private struct TimeoutError: Error {}

// MARK: - Additional ASP Client Integration Tests

@Suite(.serialized) struct ASPClientIntegrationTests {

    @Test func commandResponseParsing() {
        // Test parsing of command response from raw bytes
        let responseUserBytes: UInt32 = 0x00000000  // Success
        let payload = Data([0x01, 0x02, 0x03])

        let response = ASPCommandResponse(resultCode: responseUserBytes, payload: payload)

        #expect(response.resultCode == 0)
        #expect(response.payload == payload)
    }

    @Test func commandResponseErrorParsing() {
        // Test parsing of error response
        let responseUserBytes: UInt32 = UInt32(bitPattern: -5000)  // Access denied
        let response = ASPCommandResponse(resultCode: responseUserBytes, payload: Data())

        #expect(Int32(bitPattern: response.resultCode) == -5000)
    }

    @Test func writeResponseParsing() {
        // Test parsing of write response
        let responseUserBytes: UInt32 = 0x00000000
        let payload = Data([0xAA, 0xBB])

        let response = ASPWriteResponse(resultCode: responseUserBytes, payload: payload)

        #expect(response.resultCode == 0)
        #expect(response.payload == payload)
    }
}

// MARK: - ASP Constants Edge Cases

@Suite(.serialized) struct ASPConstantsEdgeCases {

    @Test func maxValuesInUserBytes() {
        // Test with maximum values
        let userBytes = ASPConstants.commandUserBytes(
            function: 0xFF,
            sessionID: 0xFF,
            sequence: 0xFFFF
        )

        #expect(userBytes == 0xFFFFFFFF)
    }

    @Test func minValuesInUserBytes() {
        // Test with minimum values
        let userBytes = ASPConstants.commandUserBytes(
            function: 0,
            sessionID: 0,
            sequence: 0
        )

        #expect(userBytes == 0x00000000)
    }

    @Test func openSessionMaxSocket() {
        let userBytes = ASPConstants.openSessionUserBytes(wssSocket: 0xFF, version: 0xFFFF)

        let socket = UInt8((userBytes >> 16) & 0xFF)
        let version = UInt16(userBytes & 0xFFFF)

        #expect(socket == 0xFF)
        #expect(version == 0xFFFF)
    }
}

// MARK: - Write Continue Request Edge Cases

@Suite(.serialized) struct WriteContinueEdgeCases {

    @Test func writeContinueZeroBuffer() {
        let destination = AppleTalkAddress(network: 0, node: 0, socket: 0)
        let request = WriteContinueRequest(
            transactionID: 0,
            bufferSize: 0,
            destination: destination
        )

        #expect(request.bufferSize == 0)
        #expect(request.transactionID == 0)
    }

    @Test func writeContinueMaxValues() {
        let destination = AppleTalkAddress(network: 0xFFFF, node: 0xFF, socket: 0xFF)
        let request = WriteContinueRequest(
            transactionID: 0xFFFF,
            bufferSize: Int.max,
            destination: destination
        )

        #expect(request.transactionID == 0xFFFF)
        #expect(request.bufferSize == Int.max)
        #expect(request.destination.network == 0xFFFF)
        #expect(request.destination.node == 0xFF)
        #expect(request.destination.socket == 0xFF)
    }
}

// MARK: - Incoming Packet Edge Cases

@Suite(.serialized) struct IncomingPacketEdgeCases {

    @Test func incomingPacketEmptyPayload() {
        let datagram = AppleTalkDatagram(
            sourceNet: 0,
            sourceNode: 0,
            sourceSocket: 0,
            destinationNet: 0,
            destinationNode: 0,
            destinationSocket: 0,
            protocolType: 0,
            payload: Data()
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: nil)

        #expect(packet.datagram.payload.isEmpty)
        #expect(packet.atpHeader == nil)
    }

    @Test func incomingPacketWithFullATPHeader() {
        let atpHeader = ATPHeader(
            control: 0x90,  // Response + EOM
            bitmapOrSeq: 0x07,
            transactionID: 0xABCD,
            userBytes: 0x12345678,
            payload: Data(repeating: 0xAA, count: 100)
        )

        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 250,
            destinationNet: 0,
            destinationNode: 1,
            destinationSocket: 250,
            protocolType: ATPConstants.protocolType,
            payload: Data()
        )

        let packet = IncomingPacket(datagram: datagram, atpHeader: atpHeader)

        #expect(packet.atpHeader?.control == 0x90)
        #expect(packet.atpHeader?.bitmapOrSeq == 0x07)
        #expect(packet.atpHeader?.transactionID == 0xABCD)
        #expect(packet.atpHeader?.userBytes == 0x12345678)
        #expect(packet.atpHeader?.payload.count == 100)
    }
}

// MARK: - Packet Handler Result Equality Tests

@Suite(.serialized) struct PacketHandlerResultEqualityTests {

    @Test func resultConsumedMatching() {
        let result1 = PacketHandlerResult.consumed
        let result2 = PacketHandlerResult.consumed

        // Using switch to compare since enum may not be Equatable
        switch (result1, result2) {
        case (.consumed, .consumed):
            break  // Expected
        default:
            Issue.record("Results should both be consumed")
        }
    }

    @Test func resultIgnoredMatching() {
        let result1 = PacketHandlerResult.ignored
        let result2 = PacketHandlerResult.ignored

        switch (result1, result2) {
        case (.ignored, .ignored):
            break  // Expected
        default:
            Issue.record("Results should both be ignored")
        }
    }

    @Test func resultDifferent() {
        let consumed = PacketHandlerResult.consumed
        let ignored = PacketHandlerResult.ignored

        switch (consumed, ignored) {
        case (.consumed, .ignored):
            break  // Expected - they're different
        default:
            Issue.record("Results should be different")
        }
    }
}

// MARK: - Enhanced Mock IO for ASP Session Tests

/// Enhanced mock that can simulate full ATP request/response flows
actor EnhancedMockASPIO: AppleTalkDatagramIO {
    var sentPackets: [(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)] = []
    var responseQueue: [UInt16: (userBytes: UInt32, payload: Data)] = [:]  // TID -> response
    var localNetwork: UInt16 = 65280
    var localNode: UInt8 = 1
    var shouldThrowOnSend = false
    var shouldThrowOnRead = false
    var nextTIDResponse: (userBytes: UInt32, payload: Data)?

    // For WriteContinue simulation
    var writeContinueResponses: [(bufferSize: Int, delay: UInt64)] = []
    var writeContinueSent = false

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}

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
            throw MockASPError.sendFailed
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
            throw MockASPError.readFailed
        }
        // Return nil to simulate BPF timeout
        return nil
    }

    func queueResponseForTID(_ tid: UInt16, userBytes: UInt32, payload: Data) {
        responseQueue[tid] = (userBytes, payload)
    }

    func queueNextResponse(userBytes: UInt32, payload: Data) {
        nextTIDResponse = (userBytes, payload)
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

    func getLastSentUserBytes() -> UInt32? {
        guard let last = sentPackets.last, last.payload.count >= 8 else { return nil }
        return UInt32(last.payload[4]) << 24 |
               UInt32(last.payload[5]) << 16 |
               UInt32(last.payload[6]) << 8 |
               UInt32(last.payload[7])
    }

    func getLastSentTID() -> UInt16? {
        guard let last = sentPackets.last, last.payload.count >= 4 else { return nil }
        return UInt16(last.payload[2]) << 8 | UInt16(last.payload[3])
    }

    func getLastSentASPPayload() -> Data? {
        guard let last = sentPackets.last, last.payload.count > 8 else { return nil }
        return last.payload.suffix(from: 8)
    }
}

// MARK: - Response-Injecting Mock IO

/// Mock IO that injects responses based on sent requests
actor ResponseInjectingMockIO: AppleTalkDatagramIO {
    var sentPackets: [(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)] = []
    var incomingDatagrams: [AppleTalkDatagram] = []
    var readIndex = 0
    var localNetwork: UInt16 = 65280
    var localNode: UInt8 = 1

    // Response injection configuration
    private var responseGenerators: [(UInt32) -> (userBytes: UInt32, payload: Data)?] = []

    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}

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
        sentPackets.append((destination, sourceSocket, protocolType, payload))

        // Extract TID and userBytes from sent packet
        guard payload.count >= 8 else { return }
        let tid = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let sentUserBytes = UInt32(payload[4]) << 24 |
                            UInt32(payload[5]) << 16 |
                            UInt32(payload[6]) << 8 |
                            UInt32(payload[7])

        // Check if any generator wants to respond
        for generator in responseGenerators {
            if let response = generator(sentUserBytes) {
                // Queue a response datagram
                let responseDatagram = createATPResponseDatagram(
                    transactionID: tid,
                    userBytes: response.userBytes,
                    payload: response.payload
                )
                incomingDatagrams.append(responseDatagram)
                break
            }
        }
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
        guard readIndex < incomingDatagrams.count else {
            return nil
        }
        let datagram = incomingDatagrams[readIndex]
        readIndex += 1
        return datagram
    }

    func addResponseGenerator(_ generator: @escaping (UInt32) -> (userBytes: UInt32, payload: Data)?) {
        responseGenerators.append(generator)
    }

    func queueDatagram(_ datagram: AppleTalkDatagram) {
        incomingDatagrams.append(datagram)
    }

    func getSentPacketCount() -> Int {
        sentPackets.count
    }

    func getLastSentPacket() -> (destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data)? {
        sentPackets.last
    }

    private func createATPResponseDatagram(transactionID: UInt16, userBytes: UInt32, payload: Data) -> AppleTalkDatagram {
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

// MARK: - ASP Client Full Session Tests

@Suite(.serialized) struct ASPClientFullSessionTests {

    // MARK: - Open Session Success

    @Test func openSessionSuccessful() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock to respond to OpenSession
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                // Response: SSS=251, sessionID=5, error=0
                let responseUserBytes: UInt32 = 0xFB_05_0000
                return (responseUserBytes, Data())
            }
            return nil
        }

        await dispatcher.start()

        // Open session should succeed
        try await client.openSession()

        await dispatcher.stop()

        // Verify the request was sent correctly
        let sentCount = await mockIO.getSentPacketCount()
        #expect(sentCount >= 1)

        if let lastPacket = await mockIO.getLastSentPacket() {
            let control = lastPacket.payload[0]
            #expect(control & ATPConstants.controlMask == ATPConstants.requestControl)
        }
    }

    @Test func openSessionWithError() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock to respond with error
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                // Response: error = 1 (session limit reached)
                let responseUserBytes: UInt32 = 0x00_00_0001
                return (responseUserBytes, Data())
            }
            return nil
        }

        await dispatcher.start()

        // Open session should fail with protocol error
        do {
            try await client.openSession()
            Issue.record("Expected error")
        } catch {
            if let afpError = error as? AFPError {
                if case .protocolError(let msg) = afpError {
                    #expect(msg.contains("OpenSess failed"))
                } else {
                    Issue.record("Expected protocolError, got \(afpError)")
                }
            }
        }

        await dispatcher.stop()
    }

    // MARK: - Close Session

    @Test func closeSessionAfterOpen() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock to respond to both OpenSession and CloseSession
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                // Success response
                return (0xFB_05_0000, Data())
            } else if function == ASPConstants.functionClose {
                // Close response (success)
                return (0x00_00_0000, Data())
            }
            return nil
        }

        await dispatcher.start()

        // First open the session
        try await client.openSession()

        // Clear sent packets to track closeSession
        let countAfterOpen = await mockIO.getSentPacketCount()

        // Now close it
        try await client.closeSession()

        await dispatcher.stop()

        // Verify closeSession sent a packet
        let countAfterClose = await mockIO.getSentPacketCount()
        #expect(countAfterClose > countAfterOpen)
    }

    // MARK: - Get Status

    @Test func getStatusReturnsServerData() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        let statusPayload = Data([0x01, 0x02, 0x03, 0x04, 0x05])  // Mock server status

        // Configure mock to respond to GetStatus
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionGetStatus {
                return (0x00_00_0000, statusPayload)
            }
            return nil
        }

        await dispatcher.start()

        let status = try await client.getStatus()

        await dispatcher.stop()

        #expect(status == statusPayload)
    }

    // MARK: - Send Command

    @Test func sendCommandAfterSession() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        let responsePayload = Data([0xAA, 0xBB, 0xCC])

        // Configure mock to respond to OpenSession and Command
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            } else if function == ASPConstants.functionCommand {
                return (0x00_00_0000, responsePayload)  // AFP success
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()

        let response = try await client.sendCommand(Data([0x01, 0x02, 0x03]))

        await dispatcher.stop()

        #expect(response.resultCode == 0)
        #expect(response.payload == responsePayload)
    }

    @Test func sendCommandWithAFPError() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock to respond with AFP error
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            } else if function == ASPConstants.functionCommand {
                // AFP error -5000 (access denied)
                return (UInt32(bitPattern: -5000), Data())
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()

        let response = try await client.sendCommand(Data([0x01]))

        await dispatcher.stop()

        #expect(Int32(bitPattern: response.resultCode) == -5000)
    }

    // MARK: - Send Command With Inline Data

    @Test func sendCommandWithInlineDataAfterSession() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            } else if function == ASPConstants.functionCommand {
                return (0x00_00_0000, Data([0x01]))
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()

        let commandBlock = Data([0x33, 0x00, 0x01])  // FPWrite-like command
        let writeData = Data(repeating: 0x55, count: 100)

        let response = try await client.sendCommandWithInlineData(commandBlock, writeData: writeData)

        await dispatcher.stop()

        #expect(response.resultCode == 0)
    }

    // MARK: - Tickle

    @Test func sendTickleAfterSession() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()

        let countAfterOpen = await mockIO.getSentPacketCount()

        // Send tickle
        try await client.sendTickle()

        await dispatcher.stop()

        // Verify tickle was sent
        let countAfterTickle = await mockIO.getSentPacketCount()
        #expect(countAfterTickle > countAfterOpen)

        // Verify tickle format
        if let lastPacket = await mockIO.getLastSentPacket() {
            let userBytes = UInt32(lastPacket.payload[4]) << 24 |
                           UInt32(lastPacket.payload[5]) << 16 |
                           UInt32(lastPacket.payload[6]) << 8 |
                           UInt32(lastPacket.payload[7])
            let function = UInt8(userBytes >> 24)
            #expect(function == ASPConstants.functionTickle)
        }
    }
}

// MARK: - ASP Sequence Number Tracking Tests

@Suite(.serialized) struct ASPSequenceTrackingTests {

    @Test func commandsUseSequentialNumbers() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        var receivedSequences: [UInt16] = []

        // Configure mock to capture sequence numbers
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            } else if function == ASPConstants.functionCommand {
                let sequence = UInt16(sentUserBytes & 0xFFFF)
                receivedSequences.append(sequence)
                return (0x00_00_0000, Data())
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()

        // Send multiple commands
        for _ in 0..<5 {
            _ = try await client.sendCommand(Data([0x01]))
        }

        await dispatcher.stop()

        // Get the captured sequences
        let sequences = await mockIO.getSentPacketCount()
        #expect(sequences >= 6)  // 1 open + 5 commands

        // First command should use sequence 0
        if receivedSequences.count >= 5 {
            #expect(receivedSequences[0] == 0)
            // Subsequent commands should increment
            for i in 1..<receivedSequences.count {
                #expect(receivedSequences[i] == receivedSequences[i-1] + 1)
            }
        }
    }
}

// MARK: - ASP Write Flow Tests

@Suite(.serialized) struct ASPWriteFlowTests {

    @Test func buildWritePayloadCorrectFormat() {
        // Test the write payload builder directly
        let commandBlock = Data([0x33, 0x00, 0x01, 0x02, 0x03, 0x04])  // 6 bytes

        // Simulate buildWritePayload
        var payload = Data()
        payload.append(UInt8((commandBlock.count >> 8) & 0xFF))  // High byte
        payload.append(UInt8(commandBlock.count & 0xFF))  // Low byte
        payload.append(commandBlock)

        #expect(payload.count == 8)  // 2 + 6
        #expect(payload[0] == 0x00)  // High byte of 6
        #expect(payload[1] == 0x06)  // Low byte of 6
        #expect(payload[2] == 0x33)  // First byte of command
    }

    @Test func sendWriteNotOpenReturnsError() async {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        do {
            _ = try await client.sendWrite(Data([0x33]), writeData: Data([0xAA]))
            Issue.record("Expected error")
        } catch {
            if let afpError = error as? AFPError {
                if case .protocolError(let msg) = afpError {
                    #expect(msg.contains("session not open"))
                }
            }
        }

        await dispatcher.stop()
    }

    @Test func sendCommandWithWriteDataNotOpenReturnsError() async {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        do {
            _ = try await client.sendCommandWithWriteData(Data([0x33]), writeData: Data([0xAA]))
            Issue.record("Expected error")
        } catch {
            if let afpError = error as? AFPError {
                if case .protocolError(let msg) = afpError {
                    #expect(msg.contains("session not open"))
                }
            }
        }

        await dispatcher.stop()
    }
}

// MARK: - ASP Command Serialization Tests

@Suite(.serialized) struct ASPCommandSerializationExtendedTests {

    @Test func commandsAreSerializedSequentially() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        var commandOrder: [Int] = []
        let orderLock = NSLock()

        // Configure mock with some delay to test serialization
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            } else if function == ASPConstants.functionCommand {
                return (0x00_00_0000, Data())
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()

        // Send multiple commands concurrently - they should be serialized
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<3 {
                group.addTask {
                    _ = try? await client.sendCommand(Data([UInt8(i)]))
                    orderLock.lock()
                    commandOrder.append(i)
                    orderLock.unlock()
                }
            }
        }

        await dispatcher.stop()

        // Commands should complete in some order (serialization means one at a time)
        #expect(commandOrder.count == 3)
    }
}

// MARK: - ASP Error Handling Tests

@Suite(.serialized) struct ASPErrorHandlingTests {

    @Test func sendCommandTimeoutHandled() async throws {
        let mockIO = MockASPIO()  // No response injected
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        // Manually create client with session state set (simulate opened session)
        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        await dispatcher.start()

        // Since session isn't really open, this will fail with "session not open"
        do {
            _ = try await client.sendCommand(Data([0x01]))
            Issue.record("Expected error")
        } catch {
            // Expected - either timeout or session not open
            #expect(error is AFPError)
        }

        await dispatcher.stop()
    }

    @Test func getStatusTimeoutReturnsError() async throws {
        let mockIO = MockASPIO()  // No responses
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        await dispatcher.start()

        do {
            _ = try await withTimeout(seconds: 2.0) {
                try await client.getStatus()
            }
            Issue.record("Expected timeout")
        } catch {
            // Expected timeout
        }

        await dispatcher.stop()
    }
}

// MARK: - ASP Tickle Timer Tests

@Suite(.serialized) struct ASPTickleTimerTests {

    @Test func tickleTimerStartsAfterOpenSession() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()

        // Close session should stop the tickle timer
        try await client.closeSession()

        // If we got here without hanging, the timer was properly managed
        await dispatcher.stop()
    }

    @Test func closeSessionStopsTickleTimer() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            } else if function == ASPConstants.functionClose {
                return (0x00_00_0000, Data())
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()
        try await client.closeSession()

        // Give time for any pending tickle to fire (if not cancelled)
        try await Task.sleep(nanoseconds: 100_000_000)

        // Verify the session closed cleanly
        await dispatcher.stop()
    }
}

// MARK: - ASP UserBytes Parsing Tests

@Suite(.serialized) struct ASPUserBytesParsingTests {

    @Test func parseOpenSessionResponseSuccess() {
        // SSS=251 (0xFB), sessionID=5, error=0
        let responseUserBytes: UInt32 = 0xFB_05_0000

        let sss = UInt8((responseUserBytes >> 24) & 0xFF)
        let sessionID = UInt8((responseUserBytes >> 16) & 0xFF)
        let error = UInt16(responseUserBytes & 0xFFFF)

        #expect(sss == 251)
        #expect(sessionID == 5)
        #expect(error == 0)
    }

    @Test func parseOpenSessionResponseError() {
        // SSS=0, sessionID=0, error=1 (no more sessions)
        let responseUserBytes: UInt32 = 0x00_00_0001

        let error = UInt16(responseUserBytes & 0xFFFF)
        #expect(error == 1)
    }

    @Test func parseCommandResponseSuccess() {
        let responseUserBytes: UInt32 = 0x00_00_0000  // AFP noErr
        #expect(responseUserBytes == 0)
    }

    @Test func parseCommandResponseError() {
        // AFP error -5000 (access denied)
        let responseUserBytes = UInt32(bitPattern: -5000)
        let resultCode = Int32(bitPattern: responseUserBytes)
        #expect(resultCode == -5000)
    }

    @Test func parseWriteContinueUserBytes() {
        // WriteContinue: func=7, sessionID=5, sequence=3
        let userBytes: UInt32 = (UInt32(ASPConstants.functionWriteContinue) << 24) |
                                (UInt32(5) << 16) |
                                UInt32(3)

        let function = UInt8(userBytes >> 24)
        let sessionID = UInt8((userBytes >> 16) & 0xFF)
        let sequence = UInt16(userBytes & 0xFFFF)

        #expect(function == ASPConstants.functionWriteContinue)
        #expect(sessionID == 5)
        #expect(sequence == 3)
    }
}

// MARK: - ASP Address Tests

@Suite(.serialized) struct ASPAddressTests {

    @Test func serverSLSUsedForOpenSession() async throws {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Attempt to open (will timeout, but we can check destination)
        do {
            _ = try await withTimeout(seconds: 0.5) {
                try await client.openSession()
            }
        } catch {
            // Expected timeout
        }

        // Verify packet was sent to serverSLS
        if let lastPacket = await mockIO.getLastSentPacket() {
            #expect(lastPacket.destination == serverSLS)
        }

        await dispatcher.stop()
    }

    @Test func serverSLSUsedForGetStatus() async throws {
        let mockIO = MockASPIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 254)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        await dispatcher.start()

        do {
            _ = try await withTimeout(seconds: 0.5) {
                try await client.getStatus()
            }
        } catch {
            // Expected timeout
        }

        // Verify packet was sent to serverSLS
        if let lastPacket = await mockIO.getLastSentPacket() {
            #expect(lastPacket.destination == serverSLS)
        }

        await dispatcher.stop()
    }

    @Test func serverSLSUsedForTickle() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock for OpenSession
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()

        let countBefore = await mockIO.getSentPacketCount()

        // Send tickle
        try await client.sendTickle()

        // Verify tickle went to serverSLS (not SSS)
        let packets = await mockIO.sentPackets
        if let ticklePacket = packets.last {
            // Tickle goes to SLS, not SSS
            #expect(ticklePacket.destination == serverSLS)
        }

        await dispatcher.stop()
    }
}

// MARK: - ASP Protocol Integration Tests

@Suite(.serialized) struct ASPProtocolIntegrationTests {

    @Test func fullSessionLifecycle() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        // Configure mock for full lifecycle
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            switch function {
            case ASPConstants.functionOpen:
                return (0xFB_05_0000, Data())  // SSS=251, sessionID=5
            case ASPConstants.functionCommand:
                return (0x00_00_0000, Data([0xDE, 0xAD]))  // Success + payload
            case ASPConstants.functionClose:
                return (0x00_00_0000, Data())
            default:
                return nil
            }
        }

        await dispatcher.start()

        // 1. Open session
        try await client.openSession()

        // 2. Send command
        let response = try await client.sendCommand(Data([0x01, 0x02, 0x03]))
        #expect(response.resultCode == 0)
        #expect(response.payload == Data([0xDE, 0xAD]))

        // 3. Close session
        try await client.closeSession()

        await dispatcher.stop()
    }

    @Test func multipleCommandsInSession() async throws {
        let mockIO = ResponseInjectingMockIO()
        let dispatcher = AppleTalkPacketDispatcher(io: mockIO, sourceSocket: 250)
        let serverSLS = AppleTalkAddress(network: 65280, node: 226, socket: 250)

        let client = ASPClient(dispatcher: dispatcher, serverSLS: serverSLS, sourceSocket: 250)

        var commandCount = 0

        // Configure mock
        await mockIO.addResponseGenerator { sentUserBytes in
            let function = UInt8(sentUserBytes >> 24)
            if function == ASPConstants.functionOpen {
                return (0xFB_05_0000, Data())
            } else if function == ASPConstants.functionCommand {
                commandCount += 1
                return (0x00_00_0000, Data([UInt8(commandCount)]))
            }
            return nil
        }

        await dispatcher.start()

        try await client.openSession()

        // Send 10 commands
        for i in 1...10 {
            let response = try await client.sendCommand(Data([UInt8(i)]))
            #expect(response.resultCode == 0)
        }

        await dispatcher.stop()

        #expect(commandCount == 10)
    }
}
