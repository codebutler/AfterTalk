// AEPPacketBuilderTests.swift
// AfterTalk Tests
//
// Tests for AEP (AppleTalk Echo Protocol) packet building functionality

import Testing
import Foundation
import AppleTalkCore
@testable import AFPProtocol

@Suite("AEP Packet Builder Tests")
struct AEPPacketBuilderTests {

    // MARK: - Constants Tests

    @Test("AEP protocol type is 0x04")
    func aepProtocolType() {
        #expect(AEPConstants.protocolType == 0x04)
    }

    @Test("Echoer socket is 4")
    func echoerSocketNumber() {
        #expect(AEPConstants.echoerSocket == 4)
    }

    @Test("Echo request function code is 1")
    func echoRequestCode() {
        #expect(AEPConstants.echoRequest == 1)
    }

    @Test("Echo reply function code is 2")
    func echoReplyCode() {
        #expect(AEPConstants.echoReply == 2)
    }

    @Test("Minimum packet size is 1")
    func minimumPacketSize() {
        #expect(AEPConstants.minimumPacketSize == 1)
    }

    // MARK: - Echo Request Packet Building

    @Test("Build echo request with no data")
    func buildEmptyEchoRequest() {
        let packet = AEPPacketBuilder.echoRequestPacket()

        #expect(packet.count == 1)
        #expect(packet[0] == AEPConstants.echoRequest)
    }

    @Test("Build echo request with data")
    func buildEchoRequestWithData() {
        let echoData = Data([0x01, 0x02, 0x03, 0x04])
        let packet = AEPPacketBuilder.echoRequestPacket(echoData: echoData)

        #expect(packet.count == 5)
        #expect(packet[0] == AEPConstants.echoRequest)
        #expect(packet[1] == 0x01)
        #expect(packet[2] == 0x02)
        #expect(packet[3] == 0x03)
        #expect(packet[4] == 0x04)
    }

    // MARK: - Echo Reply Packet Building

    @Test("Build echo reply with no data")
    func buildEmptyEchoReply() {
        let packet = AEPPacketBuilder.echoReplyPacket(echoData: Data())

        #expect(packet.count == 1)
        #expect(packet[0] == AEPConstants.echoReply)
    }

    @Test("Build echo reply with data")
    func buildEchoReplyWithData() {
        let echoData = Data([0xAA, 0xBB, 0xCC])
        let packet = AEPPacketBuilder.echoReplyPacket(echoData: echoData)

        #expect(packet.count == 4)
        #expect(packet[0] == AEPConstants.echoReply)
        #expect(packet[1] == 0xAA)
        #expect(packet[2] == 0xBB)
        #expect(packet[3] == 0xCC)
    }

    // MARK: - Build Reply From Request

    @Test("Build reply from valid request with data")
    func buildReplyFromRequestWithData() {
        let request = Data([AEPConstants.echoRequest, 0x01, 0x02, 0x03])
        let reply = AEPPacketBuilder.buildReplyFromRequest(request)

        #expect(reply != nil)
        #expect(reply?.count == 4)
        #expect(reply?[0] == AEPConstants.echoReply)
        #expect(reply?[1] == 0x01)
        #expect(reply?[2] == 0x02)
        #expect(reply?[3] == 0x03)
    }

    @Test("Build reply from valid request with no data")
    func buildReplyFromRequestEmpty() {
        let request = Data([AEPConstants.echoRequest])
        let reply = AEPPacketBuilder.buildReplyFromRequest(request)

        #expect(reply != nil)
        #expect(reply?.count == 1)
        #expect(reply?[0] == AEPConstants.echoReply)
    }

    @Test("Build reply from invalid request returns nil")
    func buildReplyFromInvalidRequest() {
        // Wrong function code
        let wrongFunc = Data([AEPConstants.echoReply, 0x01])
        #expect(AEPPacketBuilder.buildReplyFromRequest(wrongFunc) == nil)

        // Empty data
        #expect(AEPPacketBuilder.buildReplyFromRequest(Data()) == nil)

        // Unknown function code
        let unknownFunc = Data([0xFF, 0x01])
        #expect(AEPPacketBuilder.buildReplyFromRequest(unknownFunc) == nil)
    }

    // MARK: - Validation Tests

    @Test("Validate echo request - valid request with data")
    func validateValidEchoRequestWithData() {
        let datagram = AppleTalkDatagram(
            sourceNet: 3,
            sourceNode: 4,
            sourceSocket: 5,
            destinationNet: 1,
            destinationNode: 2,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest, 0xAA, 0xBB])
        )

        let result = AEPPacketBuilder.validateEchoRequest(datagram)

        #expect(result == .echoRequest(echoData: Data([0xAA, 0xBB])))
    }

    @Test("Validate echo request - valid request without data")
    func validateValidEchoRequestEmpty() {
        let datagram = AppleTalkDatagram(
            sourceNet: 3,
            sourceNode: 4,
            sourceSocket: 5,
            destinationNet: 1,
            destinationNode: 2,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest])
        )

        let result = AEPPacketBuilder.validateEchoRequest(datagram)

        #expect(result == .echoRequest(echoData: Data()))
    }

    @Test("Validate echo request - wrong protocol type")
    func validateWrongProtocolType() {
        let datagram = AppleTalkDatagram(
            sourceNet: 3,
            sourceNode: 4,
            sourceSocket: 5,
            destinationNet: 1,
            destinationNode: 2,
            destinationSocket: 4,
            protocolType: 0x03,  // ATP, not AEP
            payload: Data([AEPConstants.echoRequest])
        )

        let result = AEPPacketBuilder.validateEchoRequest(datagram)

        #expect(result == .notAEP)
    }

    @Test("Validate echo request - empty payload")
    func validateEmptyPayload() {
        let datagram = AppleTalkDatagram(
            sourceNet: 3,
            sourceNode: 4,
            sourceSocket: 5,
            destinationNet: 1,
            destinationNode: 2,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data()
        )

        let result = AEPPacketBuilder.validateEchoRequest(datagram)

        #expect(result == .invalid)
    }

    @Test("Validate echo request - echo reply instead of request")
    func validateEchoReplyNotRequest() {
        let datagram = AppleTalkDatagram(
            sourceNet: 3,
            sourceNode: 4,
            sourceSocket: 5,
            destinationNet: 1,
            destinationNode: 2,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoReply])
        )

        let result = AEPPacketBuilder.validateEchoRequest(datagram)

        #expect(result == .notEchoRequest)
    }

    // MARK: - Quick Check Tests

    @Test("isEchoRequest returns true for valid request")
    func isEchoRequestValid() {
        let datagram = AppleTalkDatagram(
            sourceNet: 3,
            sourceNode: 4,
            sourceSocket: 5,
            destinationNet: 1,
            destinationNode: 2,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest, 0x01])
        )

        #expect(AEPPacketBuilder.isEchoRequest(datagram) == true)
    }

    @Test("isEchoRequest returns false for wrong protocol")
    func isEchoRequestWrongProtocol() {
        let datagram = AppleTalkDatagram(
            sourceNet: 3,
            sourceNode: 4,
            sourceSocket: 5,
            destinationNet: 1,
            destinationNode: 2,
            destinationSocket: 4,
            protocolType: 0x03,  // ATP
            payload: Data([AEPConstants.echoRequest])
        )

        #expect(AEPPacketBuilder.isEchoRequest(datagram) == false)
    }

    @Test("isEchoRequest returns false for reply")
    func isEchoRequestForReply() {
        let datagram = AppleTalkDatagram(
            sourceNet: 3,
            sourceNode: 4,
            sourceSocket: 5,
            destinationNet: 1,
            destinationNode: 2,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoReply])
        )

        #expect(AEPPacketBuilder.isEchoRequest(datagram) == false)
    }

    // MARK: - Reply Destination Tests

    @Test("Reply destination uses source node when non-zero")
    func replyDestinationNonZeroSource() {
        let datagram = AppleTalkDatagram(
            sourceNet: 200,
            sourceNode: 50,
            sourceSocket: 100,
            destinationNet: 100,
            destinationNode: 10,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest])
        )

        let dest = AEPPacketBuilder.replyDestination(for: datagram, localNode: 99)

        #expect(dest.network == 200)
        #expect(dest.node == 50)
        #expect(dest.socket == 100)
    }

    @Test("Reply destination uses local node when source is zero")
    func replyDestinationZeroSource() {
        let datagram = AppleTalkDatagram(
            sourceNet: 200,
            sourceNode: 0,  // Broadcast origin
            sourceSocket: 100,
            destinationNet: 100,
            destinationNode: 10,
            destinationSocket: 4,
            protocolType: AEPConstants.protocolType,
            payload: Data([AEPConstants.echoRequest])
        )

        let dest = AEPPacketBuilder.replyDestination(for: datagram, localNode: 99)

        #expect(dest.network == 200)
        #expect(dest.node == 99)  // Uses local node
        #expect(dest.socket == 100)
    }

    // MARK: - Parsing Tests

    @Test("Parse echo request")
    func parseEchoRequest() {
        let payload = Data([AEPConstants.echoRequest, 0x01, 0x02])
        let packet = AEPPacketBuilder.parse(payload)

        #expect(packet == .request(echoData: Data([0x01, 0x02])))
        #expect(packet?.isRequest == true)
        #expect(packet?.isReply == false)
        #expect(packet?.echoData == Data([0x01, 0x02]))
    }

    @Test("Parse echo reply")
    func parseEchoReply() {
        let payload = Data([AEPConstants.echoReply, 0xAA])
        let packet = AEPPacketBuilder.parse(payload)

        #expect(packet == .reply(echoData: Data([0xAA])))
        #expect(packet?.isRequest == false)
        #expect(packet?.isReply == true)
        #expect(packet?.echoData == Data([0xAA]))
    }

    @Test("Parse empty echo request")
    func parseEmptyEchoRequest() {
        let payload = Data([AEPConstants.echoRequest])
        let packet = AEPPacketBuilder.parse(payload)

        #expect(packet == .request(echoData: Data()))
    }

    @Test("Parse empty echo reply")
    func parseEmptyEchoReply() {
        let payload = Data([AEPConstants.echoReply])
        let packet = AEPPacketBuilder.parse(payload)

        #expect(packet == .reply(echoData: Data()))
    }

    @Test("Parse empty payload returns nil")
    func parseEmptyPayload() {
        let packet = AEPPacketBuilder.parse(Data())

        #expect(packet == nil)
    }

    @Test("Parse unknown function code returns nil")
    func parseUnknownFunctionCode() {
        let payload = Data([0xFF, 0x01, 0x02])
        let packet = AEPPacketBuilder.parse(payload)

        #expect(packet == nil)
    }

    // MARK: - Round Trip Tests

    @Test("Echo request/reply round trip preserves data")
    func roundTripPreservesData() {
        let originalData = Data([0x01, 0x02, 0x03, 0x04, 0x05])

        // Build request
        let request = AEPPacketBuilder.echoRequestPacket(echoData: originalData)

        // Parse request
        let parsedRequest = AEPPacketBuilder.parse(request)
        #expect(parsedRequest?.isRequest == true)
        #expect(parsedRequest?.echoData == originalData)

        // Build reply from request
        let reply = AEPPacketBuilder.buildReplyFromRequest(request)!

        // Parse reply
        let parsedReply = AEPPacketBuilder.parse(reply)
        #expect(parsedReply?.isReply == true)
        #expect(parsedReply?.echoData == originalData)
    }
}
