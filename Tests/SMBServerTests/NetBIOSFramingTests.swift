// NetBIOSFramingTests.swift
// AfterTalk Tests
//
// Tests for NetBIOS framing functionality

import Testing
import Foundation
@testable import SMBServer

@Suite("NetBIOS Frame Parser Tests")
struct NetBIOSFrameParserTests {

    // MARK: - Header Parsing Tests

    @Test("Parse valid session message header")
    func parseSessionMessageHeader() {
        let data = Data([0x00, 0x00, 0x01, 0x00])  // Type 0, length 256

        let header = NetBIOSFrameParser.parseHeader(data)

        #expect(header?.type == 0x00)
        #expect(header?.length == 256)
        #expect(header?.isSMBMessage == true)
        #expect(header?.isKeepAlive == false)
    }

    @Test("Parse keep-alive header")
    func parseKeepAliveHeader() {
        let data = Data([0x85, 0x00, 0x00, 0x00])

        let header = NetBIOSFrameParser.parseHeader(data)

        #expect(header?.type == 0x85)
        #expect(header?.length == 0)
        #expect(header?.isKeepAlive == true)
    }

    @Test("Parse large length value")
    func parseLargeLengthValue() {
        let data = Data([0x00, 0x12, 0x34, 0x56])  // Length = 0x123456

        let header = NetBIOSFrameParser.parseHeader(data)

        #expect(header?.length == 0x123456)
    }

    @Test("Parse returns nil for short data")
    func parseReturnsNilForShortData() {
        let shortData = Data([0x00, 0x00, 0x01])  // Only 3 bytes

        let header = NetBIOSFrameParser.parseHeader(shortData)

        #expect(header == nil)
    }

    @Test("Parse returns nil for empty data")
    func parseReturnsNilForEmpty() {
        let header = NetBIOSFrameParser.parseHeader(Data())

        #expect(header == nil)
    }

    // MARK: - Message Type Tests

    @Test("Message type enum mapping")
    func messageTypeMapping() {
        let sessionMsg = NetBIOSFrameParser.Header(type: 0x00, length: 0)
        let sessionReq = NetBIOSFrameParser.Header(type: 0x81, length: 0)
        let keepAlive = NetBIOSFrameParser.Header(type: 0x85, length: 0)
        let unknown = NetBIOSFrameParser.Header(type: 0xFF, length: 0)

        #expect(sessionMsg.messageType == .sessionMessage)
        #expect(sessionReq.messageType == .sessionRequest)
        #expect(keepAlive.messageType == .keepAlive)
        #expect(unknown.messageType == nil)
    }

    // MARK: - Frame Size Tests

    @Test("Frame size calculation")
    func frameSizeCalculation() {
        #expect(NetBIOSFrameParser.frameSize(payloadLength: 0) == 4)
        #expect(NetBIOSFrameParser.frameSize(payloadLength: 100) == 104)
        #expect(NetBIOSFrameParser.frameSize(payloadLength: 0xFFFF) == 4 + 0xFFFF)
    }

    // MARK: - Frame Availability Tests

    @Test("Check frame availability - need header")
    func checkFrameNeedHeader() {
        let data = Data([0x00, 0x00])  // Only 2 bytes

        let (headerPresent, complete) = NetBIOSFrameParser.checkFrameAvailability(data)

        #expect(!headerPresent)
        #expect(!complete)
    }

    @Test("Check frame availability - header only")
    func checkFrameHeaderOnly() {
        let data = Data([0x00, 0x00, 0x00, 0x10])  // Header says 16 bytes payload

        let (headerPresent, complete) = NetBIOSFrameParser.checkFrameAvailability(data)

        #expect(headerPresent)
        #expect(!complete)
    }

    @Test("Check frame availability - complete")
    func checkFrameComplete() {
        var data = Data([0x00, 0x00, 0x00, 0x04])  // Header says 4 bytes payload
        data.append(contentsOf: [0x01, 0x02, 0x03, 0x04])  // Payload

        let (headerPresent, complete) = NetBIOSFrameParser.checkFrameAvailability(data)

        #expect(headerPresent)
        #expect(complete)
    }
}

@Suite("NetBIOS Frame Encoder Tests")
struct NetBIOSFrameEncoderTests {

    @Test("Encode session message header")
    func encodeSessionMessageHeader() {
        let header = NetBIOSFrameEncoder.encodeSessionMessageHeader(payloadLength: 256)

        #expect(header.count == 4)
        #expect(header[0] == 0x00)  // Session message type
        #expect(header[1] == 0x00)  // Length high byte
        #expect(header[2] == 0x01)  // Length middle byte
        #expect(header[3] == 0x00)  // Length low byte
    }

    @Test("Encode large length")
    func encodeLargeLength() {
        let header = NetBIOSFrameEncoder.encodeHeader(
            messageType: 0x00,
            payloadLength: 0x123456
        )

        #expect(header[1] == 0x12)
        #expect(header[2] == 0x34)
        #expect(header[3] == 0x56)
    }

    @Test("Encode keep-alive")
    func encodeKeepAlive() {
        let keepAlive = NetBIOSFrameEncoder.encodeKeepAlive()

        #expect(keepAlive.count == 4)
        #expect(keepAlive[0] == 0x85)  // Keep-alive type
        #expect(keepAlive[1] == 0x00)  // Zero length
        #expect(keepAlive[2] == 0x00)
        #expect(keepAlive[3] == 0x00)
    }

    @Test("Encode complete frame")
    func encodeCompleteFrame() {
        let payload = Data([0xAA, 0xBB, 0xCC, 0xDD])
        let frame = NetBIOSFrameEncoder.encodeFrame(payload: payload)

        #expect(frame.count == 8)  // 4 header + 4 payload
        #expect(frame[0] == 0x00)  // Session message
        #expect(frame[3] == 0x04)  // Length = 4
        #expect(frame[4] == 0xAA)  // Payload start
    }

    @Test("Encode empty frame")
    func encodeEmptyFrame() {
        let frame = NetBIOSFrameEncoder.encodeFrame(payload: Data())

        #expect(frame.count == 4)  // Header only
        #expect(frame[3] == 0x00)  // Zero length
    }
}

@Suite("NetBIOS Framer Tests")
struct NetBIOSFramerTests {

    @Test("New framer has zero pending bytes")
    func newFramerEmpty() {
        let framer = NetBIOSFramer()
        #expect(framer.pendingBytes == 0)
    }

    @Test("Feed data increases pending bytes")
    func feedIncreasesBytes() {
        var framer = NetBIOSFramer()
        framer.feed(Data([0x01, 0x02, 0x03]))

        #expect(framer.pendingBytes == 3)
    }

    @Test("Extract single frame")
    func extractSingleFrame() {
        var framer = NetBIOSFramer()

        // Feed complete frame
        var frame = Data([0x00, 0x00, 0x00, 0x04])  // Header
        frame.append(contentsOf: [0xAA, 0xBB, 0xCC, 0xDD])  // Payload
        framer.feed(frame)

        let result = framer.extractFrame()

        if case .frame(let type, let payload) = result {
            #expect(type == 0x00)
            #expect(payload == Data([0xAA, 0xBB, 0xCC, 0xDD]))
        } else {
            Issue.record("Expected frame result")
        }

        #expect(framer.pendingBytes == 0)
    }

    @Test("Extract returns needMoreData for partial header")
    func extractNeedMoreDataPartialHeader() {
        var framer = NetBIOSFramer()
        framer.feed(Data([0x00, 0x00]))  // Partial header

        let result = framer.extractFrame()

        #expect(result == .needMoreData)
    }

    @Test("Extract returns needMoreData for partial payload")
    func extractNeedMoreDataPartialPayload() {
        var framer = NetBIOSFramer()

        var frame = Data([0x00, 0x00, 0x00, 0x10])  // Header: 16 bytes payload
        frame.append(contentsOf: [0x01, 0x02, 0x03])  // Only 3 bytes
        framer.feed(frame)

        let result = framer.extractFrame()

        #expect(result == .needMoreData)
    }

    @Test("Extract keep-alive")
    func extractKeepAlive() {
        var framer = NetBIOSFramer()
        framer.feed(Data([0x85, 0x00, 0x00, 0x00]))

        let result = framer.extractFrame()

        #expect(result == .keepAlive)
        #expect(framer.pendingBytes == 0)
    }

    @Test("Extract multiple frames")
    func extractMultipleFrames() {
        var framer = NetBIOSFramer()

        // Two frames
        var data = Data([0x00, 0x00, 0x00, 0x02, 0xAA, 0xBB])  // Frame 1
        data.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0xCC])  // Frame 2
        framer.feed(data)

        let results = framer.extractAllFrames()

        #expect(results.count == 2)

        if case .frame(_, let payload1) = results[0] {
            #expect(payload1 == Data([0xAA, 0xBB]))
        }
        if case .frame(_, let payload2) = results[1] {
            #expect(payload2 == Data([0xCC]))
        }
    }

    @Test("Split frame across multiple feeds")
    func splitFrameAcrossFeeds() {
        var framer = NetBIOSFramer()

        // Feed header
        framer.feed(Data([0x00, 0x00, 0x00, 0x04]))
        #expect(framer.extractFrame() == .needMoreData)

        // Feed partial payload
        framer.feed(Data([0x01, 0x02]))
        #expect(framer.extractFrame() == .needMoreData)

        // Feed rest of payload
        framer.feed(Data([0x03, 0x04]))

        let result = framer.extractFrame()
        if case .frame(_, let payload) = result {
            #expect(payload == Data([0x01, 0x02, 0x03, 0x04]))
        } else {
            Issue.record("Expected frame")
        }
    }

    @Test("Reset clears buffer")
    func resetClearsBuffer() {
        var framer = NetBIOSFramer()
        framer.feed(Data([0x01, 0x02, 0x03]))

        framer.reset()

        #expect(framer.pendingBytes == 0)
    }
}
