// AppleTalkDatagramTests.swift
// Tests
//
// Unit tests for AppleTalkDatagram

import Foundation
import Testing
@testable import AppleTalkCore

@Suite(.serialized) struct AppleTalkDatagramTests {

    // MARK: - Initialization Tests

    @Test func datagramInit() {
        let payload = Data([0x01, 0x02, 0x03, 0x04])
        let datagram = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 254,
            destinationNet: 100,
            destinationNode: 50,
            destinationSocket: 25,
            protocolType: 3,
            payload: payload
        )

        #expect(datagram.sourceNet == 65280)
        #expect(datagram.sourceNode == 226)
        #expect(datagram.sourceSocket == 254)
        #expect(datagram.destinationNet == 100)
        #expect(datagram.destinationNode == 50)
        #expect(datagram.destinationSocket == 25)
        #expect(datagram.protocolType == 3)
        #expect(datagram.payload == payload)
    }

    @Test func datagramInitZeroValues() {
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

        #expect(datagram.sourceNet == 0)
        #expect(datagram.sourceNode == 0)
        #expect(datagram.sourceSocket == 0)
        #expect(datagram.destinationNet == 0)
        #expect(datagram.destinationNode == 0)
        #expect(datagram.destinationSocket == 0)
        #expect(datagram.protocolType == 0)
        #expect(datagram.payload.isEmpty)
    }

    @Test func datagramInitMaxValues() {
        let largePayload = Data(repeating: 0xFF, count: 1024)
        let datagram = AppleTalkDatagram(
            sourceNet: UInt16.max,
            sourceNode: UInt8.max,
            sourceSocket: UInt8.max,
            destinationNet: UInt16.max,
            destinationNode: UInt8.max,
            destinationSocket: UInt8.max,
            protocolType: UInt8.max,
            payload: largePayload
        )

        #expect(datagram.sourceNet == UInt16.max)
        #expect(datagram.sourceNode == UInt8.max)
        #expect(datagram.sourceSocket == UInt8.max)
        #expect(datagram.destinationNet == UInt16.max)
        #expect(datagram.destinationNode == UInt8.max)
        #expect(datagram.destinationSocket == UInt8.max)
        #expect(datagram.protocolType == UInt8.max)
        #expect(datagram.payload == largePayload)
    }

    // MARK: - Sendable Conformance

    @Test func datagramIsSendable() async {
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let datagram = AppleTalkDatagram(
            sourceNet: 100,
            sourceNode: 50,
            sourceSocket: 25,
            destinationNet: 200,
            destinationNode: 60,
            destinationSocket: 35,
            protocolType: 3,
            payload: payload
        )

        await withCheckedContinuation { continuation in
            Task {
                // Use in another task (requires Sendable)
                #expect(datagram.sourceNet == 100)
                #expect(datagram.payload == payload)
                continuation.resume()
            }
        }
    }

    // MARK: - Common AppleTalk Values

    @Test func datagramWithATPProtocol() {
        // ATP protocol type is 3
        let datagram = AppleTalkDatagram(
            sourceNet: 0xFF00,
            sourceNode: 0xE2,
            sourceSocket: 0xFE,
            destinationNet: 0xFF00,
            destinationNode: 0x01,
            destinationSocket: 0x04,
            protocolType: 3,  // ATP
            payload: Data([0x40, 0x00, 0x00, 0x01])
        )

        #expect(datagram.protocolType == 3)
    }

    @Test func datagramWithNBPProtocol() {
        // NBP protocol type is 2
        let datagram = AppleTalkDatagram(
            sourceNet: 0,
            sourceNode: 128,
            sourceSocket: 2,
            destinationNet: 0,
            destinationNode: 255,  // Broadcast
            destinationSocket: 2,  // NBP socket
            protocolType: 2,  // NBP
            payload: Data([0x21, 0x01])  // NBP lookup
        )

        #expect(datagram.protocolType == 2)
        #expect(datagram.destinationNode == 255)
    }

    #if canImport(ObjectiveC)
    // MARK: - NSSecureCoding Tests (macOS only)

    @Test func supportsSecureCoding() {
        #expect(AppleTalkDatagram.supportsSecureCoding == true)
    }

    @Test func encodeAndDecodeRoundTrip() throws {
        let originalPayload = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        let original = AppleTalkDatagram(
            sourceNet: 65280,
            sourceNode: 226,
            sourceSocket: 254,
            destinationNet: 100,
            destinationNode: 50,
            destinationSocket: 25,
            protocolType: 3,
            payload: originalPayload
        )

        // Encode
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let encodedData = archiver.encodedData

        // Decode
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: encodedData)
        unarchiver.requiresSecureCoding = true
        let decoded = AppleTalkDatagram(coder: unarchiver)

        #expect(decoded != nil)
        #expect(decoded?.sourceNet == original.sourceNet)
        #expect(decoded?.sourceNode == original.sourceNode)
        #expect(decoded?.sourceSocket == original.sourceSocket)
        #expect(decoded?.destinationNet == original.destinationNet)
        #expect(decoded?.destinationNode == original.destinationNode)
        #expect(decoded?.destinationSocket == original.destinationSocket)
        #expect(decoded?.protocolType == original.protocolType)
        #expect(decoded?.payload == original.payload)
    }

    @Test func encodeAndDecodeZeroValues() throws {
        let original = AppleTalkDatagram(
            sourceNet: 0,
            sourceNode: 0,
            sourceSocket: 0,
            destinationNet: 0,
            destinationNode: 0,
            destinationSocket: 0,
            protocolType: 0,
            payload: Data()
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let encodedData = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: encodedData)
        unarchiver.requiresSecureCoding = true
        let decoded = AppleTalkDatagram(coder: unarchiver)

        #expect(decoded != nil)
        #expect(decoded?.sourceNet == 0)
        #expect(decoded?.sourceNode == 0)
        #expect(decoded?.sourceSocket == 0)
        #expect(decoded?.destinationNet == 0)
        #expect(decoded?.destinationNode == 0)
        #expect(decoded?.destinationSocket == 0)
        #expect(decoded?.protocolType == 0)
        #expect(decoded?.payload == Data())
    }

    @Test func encodeAndDecodeMaxValues() throws {
        let largePayload = Data(repeating: 0xFF, count: 512)
        let original = AppleTalkDatagram(
            sourceNet: UInt16.max,
            sourceNode: UInt8.max,
            sourceSocket: UInt8.max,
            destinationNet: UInt16.max,
            destinationNode: UInt8.max,
            destinationSocket: UInt8.max,
            protocolType: UInt8.max,
            payload: largePayload
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let encodedData = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: encodedData)
        unarchiver.requiresSecureCoding = true
        let decoded = AppleTalkDatagram(coder: unarchiver)

        #expect(decoded != nil)
        #expect(decoded?.sourceNet == UInt16.max)
        #expect(decoded?.sourceNode == UInt8.max)
        #expect(decoded?.sourceSocket == UInt8.max)
        #expect(decoded?.destinationNet == UInt16.max)
        #expect(decoded?.destinationNode == UInt8.max)
        #expect(decoded?.destinationSocket == UInt8.max)
        #expect(decoded?.protocolType == UInt8.max)
        #expect(decoded?.payload == largePayload)
    }

    @Test func decodeWithMissingPayloadReturnsNil() throws {
        // Create an archiver with missing payload key
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(Int32(100), forKey: "sourceNet")
        archiver.encode(Int32(50), forKey: "sourceNode")
        archiver.encode(Int32(25), forKey: "sourceSocket")
        archiver.encode(Int32(200), forKey: "destinationNet")
        archiver.encode(Int32(60), forKey: "destinationNode")
        archiver.encode(Int32(35), forKey: "destinationSocket")
        archiver.encode(Int32(3), forKey: "protocolType")
        // Note: payload key is missing
        archiver.finishEncoding()
        let encodedData = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: encodedData)
        unarchiver.requiresSecureCoding = true
        let decoded = AppleTalkDatagram(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func encodeAllFieldsCorrectly() {
        let payload = Data([0xAB, 0xCD, 0xEF])
        let datagram = AppleTalkDatagram(
            sourceNet: 1234,
            sourceNode: 56,
            sourceSocket: 78,
            destinationNet: 4321,
            destinationNode: 87,
            destinationSocket: 65,
            protocolType: 9,
            payload: payload
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        datagram.encode(with: archiver)

        // Verify encoding by decoding individual fields
        archiver.finishEncoding()

        // The encode method should have set all the fields
        // We verify by doing a full round-trip
        let encodedData = archiver.encodedData
        let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: encodedData)
        unarchiver?.requiresSecureCoding = true

        if let unarchiver = unarchiver {
            #expect(unarchiver.decodeInt32(forKey: "sourceNet") == 1234)
            #expect(unarchiver.decodeInt32(forKey: "sourceNode") == 56)
            #expect(unarchiver.decodeInt32(forKey: "sourceSocket") == 78)
            #expect(unarchiver.decodeInt32(forKey: "destinationNet") == 4321)
            #expect(unarchiver.decodeInt32(forKey: "destinationNode") == 87)
            #expect(unarchiver.decodeInt32(forKey: "destinationSocket") == 65)
            #expect(unarchiver.decodeInt32(forKey: "protocolType") == 9)

            let decodedPayload = unarchiver.decodeObject(of: NSData.self, forKey: "payload") as Data?
            #expect(decodedPayload == payload)
        }
    }

    @Test func nsObjectInheritance() {
        let datagram = AppleTalkDatagram(
            sourceNet: 100,
            sourceNode: 50,
            sourceSocket: 25,
            destinationNet: 200,
            destinationNode: 60,
            destinationSocket: 35,
            protocolType: 3,
            payload: Data([0x01])
        )

        // Verify it's an NSObject subclass
        #expect(datagram.isKind(of: NSObject.self))
    }

    @Test func objcClassName() {
        // Verify the @objc name is set correctly
        let className = NSStringFromClass(AppleTalkDatagram.self)
        #expect(className == "AppleTalkDatagram")
    }

    @Test func unarchiverWithSecureCoding() throws {
        let payload = Data([0x01, 0x02])
        let original = AppleTalkDatagram(
            sourceNet: 100,
            sourceNode: 50,
            sourceSocket: 25,
            destinationNet: 200,
            destinationNode: 60,
            destinationSocket: 35,
            protocolType: 3,
            payload: payload
        )

        // Use NSKeyedArchiver/Unarchiver for secure coding
        let data = try NSKeyedArchiver.archivedData(
            withRootObject: original,
            requiringSecureCoding: true
        )

        let decoded = try NSKeyedUnarchiver.unarchivedObject(
            ofClass: AppleTalkDatagram.self,
            from: data
        )

        #expect(decoded != nil)
        #expect(decoded?.sourceNet == 100)
        #expect(decoded?.destinationNet == 200)
        #expect(decoded?.payload == payload)
    }
    #endif
}
