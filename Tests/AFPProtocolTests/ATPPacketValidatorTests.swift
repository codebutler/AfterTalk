// ATPPacketValidatorTests.swift
// AfterTalk Tests
//
// Tests for ATP packet validation functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("ATP Packet Validator Tests")
struct ATPPacketValidatorTests {

    // MARK: - Validation Tests

    @Test("Valid request packet")
    func validRequestPacket() {
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 0x1234,
            userBytes: 0xAABBCCDD,
            payload: Data([0x01, 0x02, 0x03])
        )

        let result = ATPPacketValidator.validate(packet)

        if case .valid(let info) = result {
            #expect(info.functionType == .request)
            #expect(info.transactionID == 0x1234)
            #expect(info.userBytes == 0xAABBCCDD)
            #expect(info.payloadSize == 3)
            #expect(info.isExactlyOnce)
        } else {
            Issue.record("Expected valid result")
        }
    }

    @Test("Valid response packet")
    func validResponsePacket() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 0x5678,
            sequenceNumber: 0,
            userBytes: 0x11223344,
            payload: Data([0xAA, 0xBB]),
            endOfMessage: true
        )

        let result = ATPPacketValidator.validate(packet)

        if case .valid(let info) = result {
            #expect(info.functionType == .response)
            #expect(info.transactionID == 0x5678)
            #expect(info.userBytes == 0x11223344)
            #expect(info.bitmapOrSequence == 0)
            #expect(info.isEndOfMessage)
        } else {
            Issue.record("Expected valid result")
        }
    }

    @Test("Valid release packet")
    func validReleasePacket() {
        let packet = ATPPacketBuilder.releasePacket(transactionID: 0x9ABC)

        let result = ATPPacketValidator.validate(packet)

        if case .valid(let info) = result {
            #expect(info.functionType == .release)
            #expect(info.transactionID == 0x9ABC)
            #expect(info.payloadSize == 0)
        } else {
            Issue.record("Expected valid result")
        }
    }

    @Test("Invalid packet too small")
    func invalidPacketTooSmall() {
        let packet = Data([0x60, 0xFF, 0x12])  // Only 3 bytes

        let result = ATPPacketValidator.validate(packet)

        if case .invalidSize(let actual, let minimum) = result {
            #expect(actual == 3)
            #expect(minimum == 8)
        } else {
            Issue.record("Expected invalidSize result")
        }
    }

    @Test("Invalid packet empty")
    func invalidPacketEmpty() {
        let packet = Data()

        let result = ATPPacketValidator.validate(packet)

        if case .invalidSize(let actual, _) = result {
            #expect(actual == 0)
        } else {
            Issue.record("Expected invalidSize result")
        }
    }

    @Test("Invalid function type")
    func invalidFunctionType() {
        // Create header with invalid control byte (0x00)
        var packet = Data(count: 8)
        packet[0] = 0x00  // Invalid control

        let result = ATPPacketValidator.validate(packet)

        if case .invalidFunctionType(let control) = result {
            #expect(control == 0x00)
        } else {
            Issue.record("Expected invalidFunctionType result")
        }
    }

    // MARK: - Size Check Tests

    @Test("isValidSize returns true for minimum size")
    func isValidSizeMinimum() {
        let packet = Data(count: 8)
        #expect(ATPPacketValidator.isValidSize(packet))
    }

    @Test("isValidSize returns true for larger packet")
    func isValidSizeLarger() {
        let packet = Data(count: 100)
        #expect(ATPPacketValidator.isValidSize(packet))
    }

    @Test("isValidSize returns false for too small")
    func isValidSizeTooSmall() {
        let packet = Data(count: 7)
        #expect(!ATPPacketValidator.isValidSize(packet))
    }

    // MARK: - Packet Type Check Tests

    @Test("isPacketType detects request")
    func isPacketTypeRequest() {
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )

        #expect(ATPPacketValidator.isPacketType(packet, type: .request))
        #expect(!ATPPacketValidator.isPacketType(packet, type: .response))
        #expect(!ATPPacketValidator.isPacketType(packet, type: .release))
    }

    @Test("isPacketType detects response")
    func isPacketTypeResponse() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data()
        )

        #expect(ATPPacketValidator.isPacketType(packet, type: .response))
        #expect(!ATPPacketValidator.isPacketType(packet, type: .request))
    }

    @Test("isPacketType detects release")
    func isPacketTypeRelease() {
        let packet = ATPPacketBuilder.releasePacket(transactionID: 1)

        #expect(ATPPacketValidator.isPacketType(packet, type: .release))
        #expect(!ATPPacketValidator.isPacketType(packet, type: .request))
    }

    @Test("isPacketType returns false for empty data")
    func isPacketTypeEmpty() {
        let packet = Data()

        #expect(!ATPPacketValidator.isPacketType(packet, type: .request))
    }
}

@Suite("ATP Response Classification Tests")
struct ATPResponseClassificationTests {

    @Test("Single packet response classification")
    func singlePacketResponse() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data(count: 100),
            endOfMessage: true
        )

        let classification = ATPPacketValidator.classifyResponse(data: packet)

        #expect(classification == .singlePacket)
    }

    @Test("Multi-packet response without EOM")
    func multiPacketResponseNoEOM() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data(count: 100),
            endOfMessage: false
        )

        let classification = ATPPacketValidator.classifyResponse(data: packet)

        #expect(classification == .multiPacket)
    }

    @Test("Multi-packet response with sequence > 0")
    func multiPacketResponseSequence() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 2,
            userBytes: 0,
            payload: Data(count: 100),
            endOfMessage: true
        )

        let classification = ATPPacketValidator.classifyResponse(data: packet)

        #expect(classification == .multiPacket)
    }

    @Test("Request classified as not response")
    func requestNotResponse() {
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: Data()
        )

        let classification = ATPPacketValidator.classifyResponse(data: packet)

        #expect(classification == .notResponse)
    }

    @Test("Invalid packet classified as not response")
    func invalidPacketNotResponse() {
        let packet = Data([0x01, 0x02, 0x03])

        let classification = ATPPacketValidator.classifyResponse(data: packet)

        #expect(classification == .notResponse)
    }
}

@Suite("ATP Request Validation Tests")
struct ATPRequestValidationTests {

    @Test("Valid request passes validation")
    func validRequestValidation() {
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: Data(count: 100),
            exactlyOnce: true,
            bitmap: 0xFF
        )

        if case .valid(let info) = ATPPacketValidator.validate(packet) {
            let validation = ATPPacketValidator.validateRequest(info)
            #expect(validation == .valid)
        } else {
            Issue.record("Expected valid packet")
        }
    }

    @Test("Response fails request validation")
    func responseFailsRequestValidation() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data()
        )

        if case .valid(let info) = ATPPacketValidator.validate(packet) {
            let validation = ATPPacketValidator.validateRequest(info)
            #expect(validation == .notRequest)
        } else {
            Issue.record("Expected valid packet")
        }
    }

    @Test("Request with zero bitmap is invalid")
    func requestZeroBitmapInvalid() {
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: Data(),
            bitmap: 0x00  // Invalid bitmap
        )

        if case .valid(let info) = ATPPacketValidator.validate(packet) {
            let validation = ATPPacketValidator.validateRequest(info)
            #expect(validation == .invalidBitmap)
        } else {
            Issue.record("Expected valid packet")
        }
    }

    @Test("Request with payload too large is invalid")
    func requestPayloadTooLarge() {
        // Create payload larger than maxUserData (578 bytes)
        let largePayload = Data(count: 600)
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: largePayload,
            exactlyOnce: true,
            bitmap: 0xFF
        )

        if case .valid(let info) = ATPPacketValidator.validate(packet) {
            let validation = ATPPacketValidator.validateRequest(info)
            if case .payloadTooLarge(let size, let max) = validation {
                #expect(size == 600)
                #expect(max == ATPPacketBuilder.maxUserData)
            } else {
                Issue.record("Expected payloadTooLarge, got \(validation)")
            }
        } else {
            Issue.record("Expected valid packet")
        }
    }
}

@Suite("ATP Transaction ID Matching Tests")
struct ATPTransactionIDMatchingTests {

    @Test("Response matches expected TID")
    func responseMatchesTID() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 0x1234,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data()
        )

        #expect(ATPPacketValidator.responseMatchesTransaction(data: packet, expectedTID: 0x1234))
    }

    @Test("Response does not match different TID")
    func responseMismatchTID() {
        let packet = ATPPacketBuilder.responsePacket(
            transactionID: 0x1234,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data()
        )

        #expect(!ATPPacketValidator.responseMatchesTransaction(data: packet, expectedTID: 0x5678))
    }

    @Test("Request does not match as response")
    func requestNotMatchAsResponse() {
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 0x1234,
            userBytes: 0,
            payload: Data()
        )

        #expect(!ATPPacketValidator.responseMatchesTransaction(data: packet, expectedTID: 0x1234))
    }

    @Test("Invalid packet does not match")
    func invalidPacketNotMatch() {
        let packet = Data([0x01, 0x02, 0x03])

        #expect(!ATPPacketValidator.responseMatchesTransaction(data: packet, expectedTID: 0x1234))
    }

    @Test("Extract TID from valid packet")
    func extractTIDValid() {
        let packet = ATPPacketBuilder.requestPacket(
            transactionID: 0xABCD,
            userBytes: 0,
            payload: Data()
        )

        #expect(ATPPacketValidator.extractTransactionID(from: packet) == 0xABCD)
    }

    @Test("Extract TID from invalid packet returns nil")
    func extractTIDInvalid() {
        let packet = Data([0x01, 0x02])

        #expect(ATPPacketValidator.extractTransactionID(from: packet) == nil)
    }
}

@Suite("ATP DDP Protocol Type Tests")
struct ATPDDPProtocolTypeTests {

    @Test("DDP protocol type constant is correct")
    func ddpProtocolTypeConstant() {
        #expect(ATPPacketValidator.ddpProtocolType == 0x03)
    }

    @Test("isATPProtocolType returns true for ATP")
    func isATPProtocolTypeTrue() {
        #expect(ATPPacketValidator.isATPProtocolType(0x03))
    }

    @Test("isATPProtocolType returns false for other types")
    func isATPProtocolTypeFalse() {
        #expect(!ATPPacketValidator.isATPProtocolType(0x01))
        #expect(!ATPPacketValidator.isATPProtocolType(0x02))
        #expect(!ATPPacketValidator.isATPProtocolType(0x04))
        #expect(!ATPPacketValidator.isATPProtocolType(0x00))
    }
}

@Suite("ATP Packet Info Tests")
struct ATPPacketInfoTests {

    @Test("Packet info isExactlyOnce detection")
    func packetInfoExactlyOnce() {
        let packetXO = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true
        )
        let packetNoXO = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: false
        )

        if case .valid(let infoXO) = ATPPacketValidator.validate(packetXO),
           case .valid(let infoNoXO) = ATPPacketValidator.validate(packetNoXO) {
            #expect(infoXO.isExactlyOnce)
            #expect(!infoNoXO.isExactlyOnce)
        } else {
            Issue.record("Expected valid packets")
        }
    }

    @Test("Packet info isEndOfMessage detection")
    func packetInfoEndOfMessage() {
        let packetEOM = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data(),
            endOfMessage: true
        )
        let packetNoEOM = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data(),
            endOfMessage: false
        )

        if case .valid(let infoEOM) = ATPPacketValidator.validate(packetEOM),
           case .valid(let infoNoEOM) = ATPPacketValidator.validate(packetNoEOM) {
            #expect(infoEOM.isEndOfMessage)
            #expect(!infoNoEOM.isEndOfMessage)
        } else {
            Issue.record("Expected valid packets")
        }
    }
}
