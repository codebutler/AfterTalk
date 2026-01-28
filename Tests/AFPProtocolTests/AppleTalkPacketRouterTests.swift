// AppleTalkPacketRouterTests.swift
// AfterTalk Tests
//
// Tests for AppleTalk packet routing and classification functionality

import Testing
import Foundation
@testable import AFPProtocol
@testable import AppleTalkCore

// MARK: - Packet Filter Tests

@Suite("AppleTalk Packet Filter Tests")
struct AppleTalkPacketFilterTests {

    @Test("Self-echo detected when local node matches source node")
    func selfEchoDetected() {
        #expect(AppleTalkPacketFilter.isSelfEcho(localNode: 42, sourceNode: 42))
    }

    @Test("Self-echo not detected when nodes differ")
    func selfEchoNotDetectedDifferentNodes() {
        #expect(!AppleTalkPacketFilter.isSelfEcho(localNode: 42, sourceNode: 100))
    }

    @Test("Self-echo not detected when local node is 0")
    func selfEchoNotDetectedZeroLocalNode() {
        // Local node 0 means not yet assigned, so never filter
        #expect(!AppleTalkPacketFilter.isSelfEcho(localNode: 0, sourceNode: 42))
    }

    @Test("Self-echo not detected when both nodes are 0")
    func selfEchoNotDetectedBothZero() {
        #expect(!AppleTalkPacketFilter.isSelfEcho(localNode: 0, sourceNode: 0))
    }

    @Test("Self-echo detected via datagram overload")
    func selfEchoDetectedViaDatagram() {
        let datagram = AppleTalkDatagram(
            sourceNet: 0,
            sourceNode: 42,
            sourceSocket: 1,
            destinationNet: 0,
            destinationNode: 100,
            destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: Data()
        )
        #expect(AppleTalkPacketFilter.isSelfEcho(datagram: datagram, localNode: 42))
    }

    @Test("Self-echo not detected via datagram when different")
    func selfEchoNotDetectedViaDatagram() {
        let datagram = AppleTalkDatagram(
            sourceNet: 0,
            sourceNode: 42,
            sourceSocket: 1,
            destinationNet: 0,
            destinationNode: 100,
            destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: Data()
        )
        #expect(!AppleTalkPacketFilter.isSelfEcho(datagram: datagram, localNode: 100))
    }
}

// MARK: - Write Key Generator Tests

@Suite("Write Key Generator Tests")
struct WriteKeyGeneratorTests {

    @Test("Generate key combines session and sequence")
    func generateKey() {
        let key = WriteKeyGenerator.makeKey(sessionID: 0x12, sequence: 0x3456)
        #expect(key == 0x00123456)
    }

    @Test("Generate key with max values")
    func generateKeyMaxValues() {
        let key = WriteKeyGenerator.makeKey(sessionID: 0xFF, sequence: 0xFFFF)
        #expect(key == 0x00FFFFFF)
    }

    @Test("Generate key with zero values")
    func generateKeyZeroValues() {
        let key = WriteKeyGenerator.makeKey(sessionID: 0, sequence: 0)
        #expect(key == 0)
    }

    @Test("Extract session ID from key")
    func extractSessionID() {
        let key = WriteKeyGenerator.makeKey(sessionID: 0x42, sequence: 0x1234)
        let sessionID = WriteKeyGenerator.sessionID(from: key)
        #expect(sessionID == 0x42)
    }

    @Test("Extract sequence from key")
    func extractSequence() {
        let key = WriteKeyGenerator.makeKey(sessionID: 0x42, sequence: 0x1234)
        let sequence = WriteKeyGenerator.sequence(from: key)
        #expect(sequence == 0x1234)
    }

    @Test("Roundtrip session ID and sequence")
    func roundtrip() {
        let originalSession: UInt8 = 0xAB
        let originalSequence: UInt16 = 0xCDEF

        let key = WriteKeyGenerator.makeKey(sessionID: originalSession, sequence: originalSequence)
        let extractedSession = WriteKeyGenerator.sessionID(from: key)
        let extractedSequence = WriteKeyGenerator.sequence(from: key)

        #expect(extractedSession == originalSession)
        #expect(extractedSequence == originalSequence)
    }
}

// MARK: - ATP Response Router Tests

@Suite("ATP Response Router Tests")
struct ATPResponseRouterTests {

    // Helper to build an ATP control byte
    private func responseControl(eom: Bool) -> UInt8 {
        return ATPPacketBuilder.responseControlByte(endOfMessage: eom)
    }

    private func requestControl() -> UInt8 {
        return ATPPacketBuilder.requestControlByte(exactlyOnce: true)
    }

    @Test("Single packet response classification")
    func singlePacketResponse() {
        let result = ATPResponseRouter.classifyResponse(
            control: responseControl(eom: true),
            sequenceNumber: 0,
            payloadSize: 100,
            hasAssemblerInProgress: false
        )
        #expect(result == .singlePacket)
    }

    @Test("Multi-packet response - no EOM")
    func multiPacketNoEOM() {
        let result = ATPResponseRouter.classifyResponse(
            control: responseControl(eom: false),
            sequenceNumber: 0,
            payloadSize: 100,
            hasAssemblerInProgress: false
        )
        #expect(result == .multiPacket)
    }

    @Test("Multi-packet response - non-zero sequence")
    func multiPacketNonZeroSequence() {
        let result = ATPResponseRouter.classifyResponse(
            control: responseControl(eom: true),
            sequenceNumber: 1,  // Not the first packet
            payloadSize: 100,
            hasAssemblerInProgress: false
        )
        #expect(result == .multiPacket)
    }

    @Test("Multi-packet response - assembler in progress")
    func multiPacketAssemblerInProgress() {
        let result = ATPResponseRouter.classifyResponse(
            control: responseControl(eom: true),
            sequenceNumber: 0,
            payloadSize: 100,
            hasAssemblerInProgress: true  // Already assembling
        )
        #expect(result == .multiPacket)
    }

    @Test("Multi-packet response - large payload")
    func multiPacketLargePayload() {
        let result = ATPResponseRouter.classifyResponse(
            control: responseControl(eom: true),
            sequenceNumber: 0,
            payloadSize: 600,  // Larger than max single packet
            hasAssemblerInProgress: false
        )
        #expect(result == .multiPacket)
    }

    @Test("Not a response - request packet")
    func notResponseRequest() {
        let result = ATPResponseRouter.classifyResponse(
            control: requestControl(),
            sequenceNumber: 0,
            payloadSize: 100,
            hasAssemblerInProgress: false
        )
        #expect(result == .notResponse)
    }

    @Test("Not a response - release packet")
    func notResponseRelease() {
        let result = ATPResponseRouter.classifyResponse(
            control: ATPPacketBuilder.releaseControl,
            sequenceNumber: 0,
            payloadSize: 0,
            hasAssemblerInProgress: false
        )
        #expect(result == .notResponse)
    }

    @Test("Detect ATP response in datagram")
    func detectATPResponse() {
        // Build a TResp packet
        let atpPayload = ATPPacketBuilder.responsePacket(
            transactionID: 1,
            sequenceNumber: 0,
            userBytes: 0,
            payload: Data([0x01, 0x02]),
            endOfMessage: true
        )
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )
        #expect(ATPResponseRouter.isATPResponse(datagram: datagram))
        #expect(!ATPResponseRouter.isATPRequest(datagram: datagram))
    }

    @Test("Detect ATP request in datagram")
    func detectATPRequest() {
        // Build a TReq packet
        let atpPayload = ATPPacketBuilder.requestPacket(
            transactionID: 1,
            userBytes: 0,
            payload: Data([0x01, 0x02]),
            exactlyOnce: true
        )
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )
        #expect(ATPResponseRouter.isATPRequest(datagram: datagram))
        #expect(!ATPResponseRouter.isATPResponse(datagram: datagram))
    }

    @Test("Non-ATP datagram is neither request nor response")
    func nonATPDatagram() {
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: 2,  // NBP, not ATP
            payload: Data([0x01, 0x02])
        )
        #expect(!ATPResponseRouter.isATPRequest(datagram: datagram))
        #expect(!ATPResponseRouter.isATPResponse(datagram: datagram))
    }
}

// MARK: - ATP Header Extractor Tests

@Suite("ATP Header Extractor Tests")
struct ATPHeaderExtractorTests {

    @Test("Extract control byte")
    func extractControlByte() {
        let atpPayload = ATPPacketBuilder.requestPacket(
            transactionID: 0x1234,
            userBytes: 0xAABBCCDD,
            payload: Data(),
            exactlyOnce: true
        )
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )

        let control = ATPHeaderExtractor.controlByte(from: datagram)
        #expect(control == ATPPacketBuilder.requestControlByte(exactlyOnce: true))
    }

    @Test("Extract transaction ID")
    func extractTransactionID() {
        let atpPayload = ATPPacketBuilder.requestPacket(
            transactionID: 0x1234,
            userBytes: 0xAABBCCDD,
            payload: Data(),
            exactlyOnce: true
        )
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )

        let tid = ATPHeaderExtractor.transactionID(from: datagram)
        #expect(tid == 0x1234)
    }

    @Test("Extract bitmap from request")
    func extractBitmap() {
        let atpPayload = ATPPacketBuilder.requestPacket(
            transactionID: 0x1234,
            userBytes: 0,
            payload: Data(),
            exactlyOnce: true,
            bitmap: 0xFF
        )
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )

        let bitmap = ATPHeaderExtractor.bitmapOrSequence(from: datagram)
        #expect(bitmap == 0xFF)
    }

    @Test("Extract sequence from response")
    func extractSequence() {
        let atpPayload = ATPPacketBuilder.responsePacket(
            transactionID: 0x1234,
            sequenceNumber: 3,
            userBytes: 0,
            payload: Data(),
            endOfMessage: true
        )
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )

        let seq = ATPHeaderExtractor.bitmapOrSequence(from: datagram)
        #expect(seq == 3)
    }

    @Test("Extract user bytes")
    func extractUserBytes() {
        let atpPayload = ATPPacketBuilder.requestPacket(
            transactionID: 0x1234,
            userBytes: 0xAABBCCDD,
            payload: Data(),
            exactlyOnce: true
        )
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )

        let userBytes = ATPHeaderExtractor.userBytes(from: datagram)
        #expect(userBytes == 0xAABBCCDD)
    }

    @Test("Extract payload")
    func extractPayload() {
        let innerPayload = Data([0x01, 0x02, 0x03, 0x04])
        let atpPayload = ATPPacketBuilder.requestPacket(
            transactionID: 0x1234,
            userBytes: 0,
            payload: innerPayload,
            exactlyOnce: true
        )
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: atpPayload
        )

        let payload = ATPHeaderExtractor.payload(from: datagram)
        #expect(payload == innerPayload)
    }

    @Test("Extract from non-ATP returns nil")
    func extractFromNonATP() {
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: 2,  // NBP
            payload: Data([0x01, 0x02, 0x03])
        )

        #expect(ATPHeaderExtractor.controlByte(from: datagram) == nil)
        #expect(ATPHeaderExtractor.transactionID(from: datagram) == nil)
        #expect(ATPHeaderExtractor.userBytes(from: datagram) == nil)
        #expect(ATPHeaderExtractor.payload(from: datagram) == nil)
    }

    @Test("Extract from short payload returns nil")
    func extractFromShortPayload() {
        let datagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: Data([0x01, 0x02])  // Too short for full header
        )

        #expect(ATPHeaderExtractor.controlByte(from: datagram) != nil)  // Only needs 1 byte
        #expect(ATPHeaderExtractor.bitmapOrSequence(from: datagram) != nil)  // Only needs 2 bytes
        #expect(ATPHeaderExtractor.transactionID(from: datagram) == nil)  // Needs 4 bytes
        #expect(ATPHeaderExtractor.userBytes(from: datagram) == nil)  // Needs 8 bytes
        #expect(ATPHeaderExtractor.payload(from: datagram) == nil)  // Needs full header (8 bytes)
    }

    @Test("isATP correctly identifies ATP packets")
    func isATPIdentifiesCorrectly() {
        let atpDatagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: ATPConstants.protocolType,
            payload: Data()
        )
        let nbpDatagram = AppleTalkDatagram(
            sourceNet: 0, sourceNode: 1, sourceSocket: 1,
            destinationNet: 0, destinationNode: 2, destinationSocket: 2,
            protocolType: 2,  // NBP
            payload: Data()
        )

        #expect(ATPHeaderExtractor.isATP(atpDatagram))
        #expect(!ATPHeaderExtractor.isATP(nbpDatagram))
    }
}

// MARK: - Early Response Cache Tests

@Suite("Early Response Cache Tests")
struct EarlyResponseCacheTests {

    @Test("Cache needs cleanup when over limit")
    func needsCleanupOverLimit() {
        #expect(EarlyResponseCache.needsCleanup(currentSize: 65, maxSize: 64))
        #expect(EarlyResponseCache.needsCleanup(currentSize: 100, maxSize: 64))
    }

    @Test("Cache does not need cleanup when under limit")
    func noCleanupUnderLimit() {
        #expect(!EarlyResponseCache.needsCleanup(currentSize: 64, maxSize: 64))
        #expect(!EarlyResponseCache.needsCleanup(currentSize: 10, maxSize: 64))
        #expect(!EarlyResponseCache.needsCleanup(currentSize: 0, maxSize: 64))
    }

    @Test("Default max size is 64")
    func defaultMaxSize() {
        #expect(EarlyResponseCache.defaultMaxSize == 64)
        #expect(EarlyResponseCache.needsCleanup(currentSize: 65))
        #expect(!EarlyResponseCache.needsCleanup(currentSize: 64))
    }
}
