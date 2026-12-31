// XPCConnectionInfoTests.swift
// Tests
//
// Unit tests for XPCConnectionInfo NSSecureCoding

import Testing
import Foundation
@testable import Shared

#if os(macOS)
@Suite(.serialized) struct XPCConnectionInfoTests {

    // MARK: - Initialization Tests

    @Test func initializationSetsAllProperties() {
        let date = Date()
        let info = XPCConnectionInfo(
            connectionID: "conn-123",
            transportType: "tcp",
            serverAddress: "192.168.1.100:548",
            username: "testuser",
            connectedAt: date,
            isSessionOpen: true
        )

        #expect(info.connectionID == "conn-123")
        #expect(info.transportType == "tcp")
        #expect(info.serverAddress == "192.168.1.100:548")
        #expect(info.username == "testuser")
        #expect(info.connectedAt == date)
        #expect(info.isSessionOpen == true)
    }

    @Test func initializationWithEmptyUsername() {
        let date = Date()
        let info = XPCConnectionInfo(
            connectionID: "conn-456",
            transportType: "ethertalk",
            serverAddress: "65280.226.254",
            username: "",
            connectedAt: date,
            isSessionOpen: false
        )

        #expect(info.username == "")
        #expect(info.isSessionOpen == false)
    }

    @Test func initializationWithEtherTalkTransport() {
        let date = Date()
        let info = XPCConnectionInfo(
            connectionID: "conn-789",
            transportType: "ethertalk",
            serverAddress: "65280.226.254",
            username: "eric",
            connectedAt: date,
            isSessionOpen: true
        )

        #expect(info.transportType == "ethertalk")
        #expect(info.serverAddress == "65280.226.254")
    }

    // MARK: - NSSecureCoding Tests

    @Test func supportsSecureCoding() {
        #expect(XPCConnectionInfo.supportsSecureCoding == true)
    }

    @Test func encodeAndDecodeRoundTrip() throws {
        let date = Date()
        let original = XPCConnectionInfo(
            connectionID: "conn-roundtrip",
            transportType: "tcp",
            serverAddress: "10.0.0.1:548",
            username: "admin",
            connectedAt: date,
            isSessionOpen: true
        )

        // Encode
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        // Decode
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded != nil)
        #expect(decoded?.connectionID == original.connectionID)
        #expect(decoded?.transportType == original.transportType)
        #expect(decoded?.serverAddress == original.serverAddress)
        #expect(decoded?.username == original.username)
        #expect(decoded?.connectedAt == original.connectedAt)
        #expect(decoded?.isSessionOpen == original.isSessionOpen)
    }

    @Test("The answer to a DDP bind keeps the zone name", arguments: ["Lab", nil])
    func bindResultRoundTrip(zoneName: String?) throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        XPCDDPBindResult(network: 42, node: 9, socket: 130, zoneName: zoneName).encode(with: archiver)
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        unarchiver.requiresSecureCoding = true
        let decoded = try #require(XPCDDPBindResult(coder: unarchiver))
        #expect(decoded.network == 42 && decoded.node == 9 && decoded.socket == 130)
        #expect(decoded.zoneName == zoneName)
    }

    @Test func encodeAndDecodeWithSessionClosed() throws {
        let date = Date()
        let original = XPCConnectionInfo(
            connectionID: "conn-closed",
            transportType: "ethertalk",
            serverAddress: "1.2.254",
            username: "",
            connectedAt: date,
            isSessionOpen: false
        )

        // Encode
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        // Decode
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded != nil)
        #expect(decoded?.isSessionOpen == false)
        #expect(decoded?.username == "")
    }

    @Test func decodeFailsWithMissingConnectionID() throws {
        // Create an archiver and encode only partial data
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        // Don't encode connectionID
        archiver.encode("tcp" as NSString, forKey: "transportType")
        archiver.encode("host:548" as NSString, forKey: "serverAddress")
        archiver.encode("user" as NSString, forKey: "username")
        archiver.encode(Date() as NSDate, forKey: "connectedAt")
        archiver.encode(true, forKey: "isSessionOpen")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingTransportType() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode("conn-1" as NSString, forKey: "connectionID")
        // Don't encode transportType
        archiver.encode("host:548" as NSString, forKey: "serverAddress")
        archiver.encode("user" as NSString, forKey: "username")
        archiver.encode(Date() as NSDate, forKey: "connectedAt")
        archiver.encode(true, forKey: "isSessionOpen")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingServerAddress() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode("conn-1" as NSString, forKey: "connectionID")
        archiver.encode("tcp" as NSString, forKey: "transportType")
        // Don't encode serverAddress
        archiver.encode("user" as NSString, forKey: "username")
        archiver.encode(Date() as NSDate, forKey: "connectedAt")
        archiver.encode(true, forKey: "isSessionOpen")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingUsername() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode("conn-1" as NSString, forKey: "connectionID")
        archiver.encode("tcp" as NSString, forKey: "transportType")
        archiver.encode("host:548" as NSString, forKey: "serverAddress")
        // Don't encode username
        archiver.encode(Date() as NSDate, forKey: "connectedAt")
        archiver.encode(true, forKey: "isSessionOpen")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingConnectedAt() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode("conn-1" as NSString, forKey: "connectionID")
        archiver.encode("tcp" as NSString, forKey: "transportType")
        archiver.encode("host:548" as NSString, forKey: "serverAddress")
        archiver.encode("user" as NSString, forKey: "username")
        // Don't encode connectedAt
        archiver.encode(true, forKey: "isSessionOpen")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded == nil)
    }

    // MARK: - NSObject Inheritance Tests

    @Test func inheritsFromNSObject() {
        let info = XPCConnectionInfo(
            connectionID: "test",
            transportType: "tcp",
            serverAddress: "localhost:548",
            username: "user",
            connectedAt: Date(),
            isSessionOpen: true
        )

        #expect(info.isKind(of: NSObject.self))
    }

    // MARK: - Edge Cases

    @Test func specialCharactersInStrings() throws {
        let date = Date()
        let original = XPCConnectionInfo(
            connectionID: "conn-!@#$%^&*()",
            transportType: "tcp",
            serverAddress: "server.example.com:548",
            username: "user with spaces",
            connectedAt: date,
            isSessionOpen: true
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded?.connectionID == "conn-!@#$%^&*()")
        #expect(decoded?.username == "user with spaces")
    }

    @Test func unicodeInStrings() throws {
        let date = Date()
        let original = XPCConnectionInfo(
            connectionID: "conn-12345",
            transportType: "tcp",
            serverAddress: "server.example.com:548",
            username: "user@domain.com",
            connectedAt: date,
            isSessionOpen: true
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded?.username == "user@domain.com")
    }

    @Test func datePreservesFullPrecision() throws {
        // Use a date with sub-second precision
        let date = Date(timeIntervalSince1970: 1706300000.123456)
        let original = XPCConnectionInfo(
            connectionID: "conn-date",
            transportType: "tcp",
            serverAddress: "localhost:548",
            username: "user",
            connectedAt: date,
            isSessionOpen: true
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCConnectionInfo(coder: unarchiver)

        #expect(decoded?.connectedAt == date)
    }
}
#endif
