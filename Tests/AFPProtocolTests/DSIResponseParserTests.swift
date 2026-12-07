// DSIResponseParserTests.swift
// AfterTalk Tests
//
// Tests for DSI response parsing functionality

import Testing
import Foundation
@testable import AFPProtocol

@Suite("DSI Response Parser Tests")
struct DSIResponseParserTests {

    // MARK: - OpenSession Response Tests

    @Test("Parse empty OpenSession response returns defaults")
    func parseEmptyOpenSessionResponse() {
        let result = DSIResponseParser.parseOpenSessionResponse(Data())

        #expect(result.attentionQuantum == 1024, "Default attention quantum should be 1024")
        #expect(result.sessionID == 0, "Default session ID should be 0")
    }

    @Test("Parse OpenSession response with attention quantum")
    func parseOpenSessionResponseWithQuantum() {
        // Option: type=0x01, length=4, value=2048 (0x00000800)
        let payload = Data([
            0x01,                   // Option type: Attention Quantum
            0x04,                   // Option length
            0x00, 0x00, 0x08, 0x00  // Value: 2048 big-endian
        ])

        let result = DSIResponseParser.parseOpenSessionResponse(payload)

        #expect(result.attentionQuantum == 2048)
    }

    @Test("Parse OpenSession response with session ID")
    func parseOpenSessionResponseWithSessionID() {
        // Option: type=0x02, length=4, value=0x12345678
        let payload = Data([
            0x02,                   // Option type: Session ID
            0x04,                   // Option length
            0x12, 0x34, 0x56, 0x78  // Value big-endian
        ])

        let result = DSIResponseParser.parseOpenSessionResponse(payload)

        #expect(result.sessionID == 0x12345678)
    }

    @Test("Parse OpenSession response with multiple options")
    func parseOpenSessionResponseMultipleOptions() {
        // Multiple options
        let payload = Data([
            0x01,                   // Attention Quantum
            0x04,
            0x00, 0x00, 0x10, 0x00, // 4096
            0x02,                   // Session ID
            0x04,
            0xAB, 0xCD, 0xEF, 0x12
        ])

        let result = DSIResponseParser.parseOpenSessionResponse(payload)

        #expect(result.attentionQuantum == 4096)
        #expect(result.sessionID == 0xABCDEF12)
    }

    @Test("Parse OpenSession response skips unknown options")
    func parseOpenSessionResponseSkipsUnknown() {
        let payload = Data([
            0xFF,                   // Unknown option type
            0x02,                   // Option length
            0xAA, 0xBB,             // Unknown data
            0x01,                   // Attention Quantum (known)
            0x04,
            0x00, 0x00, 0x04, 0x00  // 1024
        ])

        let result = DSIResponseParser.parseOpenSessionResponse(payload)

        #expect(result.attentionQuantum == 1024)
    }

    @Test("OpenSessionResult equality")
    func openSessionResultEquality() {
        let result1 = DSIResponseParser.OpenSessionResult(attentionQuantum: 1024, sessionID: 1)
        let result2 = DSIResponseParser.OpenSessionResult(attentionQuantum: 1024, sessionID: 1)
        let result3 = DSIResponseParser.OpenSessionResult(attentionQuantum: 2048, sessionID: 1)

        #expect(result1 == result2)
        #expect(result1 != result3)
    }

    // MARK: - Attention Flags Tests

    @Test("Parse empty attention payload returns empty flags")
    func parseEmptyAttentionPayload() {
        let flags = DSIResponseParser.parseAttentionFlags(Data())
        #expect(flags.isEmpty)
    }

    @Test("Parse single-byte attention payload returns empty flags")
    func parseSingleByteAttentionPayload() {
        let flags = DSIResponseParser.parseAttentionFlags(Data([0xFF]))
        #expect(flags.isEmpty)
    }

    @Test("Parse server shutdown flag")
    func parseServerShutdownFlag() {
        let payload = Data([0x80, 0x00])  // Bit 15 set
        let flags = DSIResponseParser.parseAttentionFlags(payload)

        #expect(flags.contains(.serverShutdown))
        #expect(flags.isShutdownNotification)
    }

    @Test("Parse server crash/maintenance flag")
    func parseServerCrashFlag() {
        let payload = Data([0x40, 0x00])  // Bit 14 set
        let flags = DSIResponseParser.parseAttentionFlags(payload)

        #expect(flags.contains(.serverCrash))
        #expect(flags.isShutdownNotification)
    }

    @Test("Parse server message flag")
    func parseServerMessageFlag() {
        let payload = Data([0x20, 0x00])  // Bit 13 set
        let flags = DSIResponseParser.parseAttentionFlags(payload)

        #expect(flags.contains(.serverMessage))
        #expect(!flags.isShutdownNotification)
    }

    @Test("Parse server disconnect flag")
    func parseServerDisconnectFlag() {
        let payload = Data([0x10, 0x00])  // Bit 12 set
        let flags = DSIResponseParser.parseAttentionFlags(payload)

        #expect(flags.contains(.serverDisconnect))
    }

    @Test("Parse multiple attention flags")
    func parseMultipleAttentionFlags() {
        let payload = Data([0xF0, 0x00])  // Bits 12-15 set
        let flags = DSIResponseParser.parseAttentionFlags(payload)

        #expect(flags.contains(.serverShutdown))
        #expect(flags.contains(.serverCrash))
        #expect(flags.contains(.serverMessage))
        #expect(flags.contains(.serverDisconnect))
    }

    @Test("Parse dont reconnect flag (bit 12)")
    func parseDontReconnectFlag() {
        let payload = Data([0x10, 0x00])  // Bit 12 set per AFP/DSI spec
        let flags = DSIResponseParser.parseAttentionFlags(payload)

        #expect(flags.contains(.dontReconnect))
        #expect(flags.contains(.serverDisconnect))
    }

    @Test("Parse OpenSession server quantum option 0x00 and break on truncated TLV")
    func parseServerQuantumAndTruncatedTLV() {
        let payload = Data([
            0x00, 0x04, 0x00, 0x02, 0x00, 0x00, // Server Quantum = 131072
            0x01, 0x04, 0x00, 0x00              // Truncated attention quantum (length 4, only 2 bytes)
        ])
        let result = DSIResponseParser.parseOpenSessionResponse(payload)
        #expect(result.serverQuantum == 131072)
        #expect(result.attentionQuantum == 1024)
    }

    @Test("Extract 12-bit shutdown minutes and cancelled sentinel from flags")
    func extractShutdownMinutes() {
        // Shutdown with 5 minutes remaining
        let payload = Data([0x80, 0x05])
        let flags = DSIResponseParser.parseAttentionFlags(payload)

        #expect(flags.shutdownMinutes == 5)
        #expect(!flags.isShutdownCancelled)

        // Shutdown with 0x0FFF sentinel (shutdown cancelled)
        let cancelled = DSIResponseParser.parseAttentionFlags(Data([0x8F, 0xFF]))
        #expect(cancelled.isShutdownCancelled)
        #expect(cancelled.shutdownMinutes == 0x0FFF)
    }

    // MARK: - Describe Attention Flags Tests

    @Test("Describe shutdown flags")
    func describeShutdownFlags() {
        let flags = DSIResponseParser.AttentionFlags([.serverShutdown, .serverCrash])
        let descriptions = DSIResponseParser.describeAttentionFlags(flags)

        #expect(descriptions.contains("Server shutting down (0 min)"))
        #expect(descriptions.contains("Server going down for maintenance"))
    }

    @Test("Describe all flags")
    func describeAllFlags() {
        let flags = DSIResponseParser.AttentionFlags([
            .serverShutdown, .serverCrash, .serverMessage,
            .serverDisconnect, .dontReconnect
        ])
        let descriptions = DSIResponseParser.describeAttentionFlags(flags)

        // serverDisconnect and dontReconnect share bit 12 (4 distinct upper-nibble flag bits)
        #expect(descriptions.count == 4)
    }

    @Test("Describe empty flags returns empty array")
    func describeEmptyFlags() {
        let descriptions = DSIResponseParser.describeAttentionFlags([])
        #expect(descriptions.isEmpty)
    }
}
