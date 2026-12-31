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
