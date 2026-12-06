// XPCServerInfoTests.swift
// Tests
//
// Unit tests for XPCServerInfo NSSecureCoding

import Testing
import Foundation
@testable import Shared

#if os(macOS)
@Suite(.serialized) struct XPCServerInfoTests {

    // MARK: - Initialization Tests

    @Test func initializationSetsAllProperties() {
        let info = XPCServerInfo(
            name: "Mac7",
            type: "AFPServer",
            nbpZone: "*",
            network: 65280,
            node: 226,
            socket: 254
        )

        #expect(info.name == "Mac7")
        #expect(info.type == "AFPServer")
        #expect(info.nbpZone == "*")
        #expect(info.network == 65280)
        #expect(info.node == 226)
        #expect(info.socket == 254)
        #expect(info.tcpAddresses.isEmpty)
    }

    @Test func initializationWithTCPAddresses() {
        let info = XPCServerInfo(
            name: "Mac9",
            type: "AFPServer",
            nbpZone: "*",
            network: 1,
            node: 2,
            socket: 254,
            tcpAddresses: ["192.168.1.100", "10.0.0.1"]
        )

        #expect(info.tcpAddresses.count == 2)
        #expect(info.tcpAddresses[0] == "192.168.1.100")
        #expect(info.tcpAddresses[1] == "10.0.0.1")
    }

    @Test func initializationWithEmptyTCPAddresses() {
        let info = XPCServerInfo(
            name: "Server",
            type: "AFPServer",
            nbpZone: "*",
            network: 100,
            node: 50,
            socket: 254,
            tcpAddresses: []
        )

        #expect(info.tcpAddresses.isEmpty)
    }

    // MARK: - NSSecureCoding Tests

    @Test func supportsSecureCoding() {
        #expect(XPCServerInfo.supportsSecureCoding == true)
    }

    @Test func encodeAndDecodeRoundTrip() throws {
        let original = XPCServerInfo(
            name: "TestServer",
            type: "AFPServer",
            nbpZone: "LocalZone",
            network: 1000,
            node: 100,
            socket: 254,
            tcpAddresses: ["192.168.0.1", "10.0.0.1"]
        )

        // Encode
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        // Decode
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded != nil)
        #expect(decoded?.name == original.name)
        #expect(decoded?.type == original.type)
        #expect(decoded?.nbpZone == original.nbpZone)
        #expect(decoded?.network == original.network)
        #expect(decoded?.node == original.node)
        #expect(decoded?.socket == original.socket)
        #expect(decoded?.tcpAddresses == original.tcpAddresses)
    }

    @Test func encodeAndDecodeWithEmptyTCPAddresses() throws {
        let original = XPCServerInfo(
            name: "Server",
            type: "AFPServer",
            nbpZone: "*",
            network: 65280,
            node: 226,
            socket: 254,
            tcpAddresses: []
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded != nil)
        #expect(decoded?.tcpAddresses.isEmpty == true)
    }

    @Test func decodeFailsWithMissingName() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        // Don't encode name
        archiver.encode("AFPServer" as NSString, forKey: "type")
        archiver.encode("*" as NSString, forKey: "nbpZone")
        archiver.encode(Int32(65280), forKey: "network")
        archiver.encode(Int32(226), forKey: "node")
        archiver.encode(Int32(254), forKey: "socket")
        archiver.encode([] as NSArray, forKey: "tcpAddresses")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingType() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode("Server" as NSString, forKey: "name")
        // Don't encode type
        archiver.encode("*" as NSString, forKey: "nbpZone")
        archiver.encode(Int32(65280), forKey: "network")
        archiver.encode(Int32(226), forKey: "node")
        archiver.encode(Int32(254), forKey: "socket")
        archiver.encode([] as NSArray, forKey: "tcpAddresses")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingNbpZone() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode("Server" as NSString, forKey: "name")
        archiver.encode("AFPServer" as NSString, forKey: "type")
        // Don't encode nbpZone
        archiver.encode(Int32(65280), forKey: "network")
        archiver.encode(Int32(226), forKey: "node")
        archiver.encode(Int32(254), forKey: "socket")
        archiver.encode([] as NSArray, forKey: "tcpAddresses")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingTcpAddresses() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode("Server" as NSString, forKey: "name")
        archiver.encode("AFPServer" as NSString, forKey: "type")
        archiver.encode("*" as NSString, forKey: "nbpZone")
        archiver.encode(Int32(65280), forKey: "network")
        archiver.encode(Int32(226), forKey: "node")
        archiver.encode(Int32(254), forKey: "socket")
        // Don't encode tcpAddresses
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded == nil)
    }

    // MARK: - Computed Properties Tests

    @Test func appleTalkAddressFormat() {
        let info = XPCServerInfo(
            name: "Mac7",
            type: "AFPServer",
            nbpZone: "*",
            network: 65280,
            node: 226,
            socket: 254
        )

        #expect(info.appleTalkAddress == "65280.226.254")
    }

    @Test func appleTalkAddressWithSmallValues() {
        let info = XPCServerInfo(
            name: "Server",
            type: "AFPServer",
            nbpZone: "*",
            network: 0,
            node: 1,
            socket: 2
        )

        #expect(info.appleTalkAddress == "0.1.2")
    }

    @Test func appleTalkAddressWithMaxValues() {
        let info = XPCServerInfo(
            name: "Server",
            type: "AFPServer",
            nbpZone: "*",
            network: 65535,
            node: 255,
            socket: 255
        )

        #expect(info.appleTalkAddress == "65535.255.255")
    }

    @Test func displayNameWithoutTCPAddresses() {
        let info = XPCServerInfo(
            name: "Mac7",
            type: "AFPServer",
            nbpZone: "*",
            network: 65280,
            node: 226,
            socket: 254
        )

        #expect(info.displayName == "Mac7:AFPServer:* (65280.226.254)")
    }

    @Test func displayNameWithTCPAddresses() {
        let info = XPCServerInfo(
            name: "Mac9",
            type: "AFPServer",
            nbpZone: "Zone1",
            network: 1,
            node: 2,
            socket: 254,
            tcpAddresses: ["192.168.1.100", "10.0.0.1"]
        )

        #expect(info.displayName == "Mac9:AFPServer:Zone1 (1.2.254) TCP: 192.168.1.100, 10.0.0.1")
    }

    @Test func displayNameWithSingleTCPAddress() {
        let info = XPCServerInfo(
            name: "Server",
            type: "AFPServer",
            nbpZone: "*",
            network: 100,
            node: 50,
            socket: 254,
            tcpAddresses: ["192.168.0.1"]
        )

        #expect(info.displayName == "Server:AFPServer:* (100.50.254) TCP: 192.168.0.1")
    }

    // MARK: - NSObject Inheritance Tests

    @Test func inheritsFromNSObject() {
        let info = XPCServerInfo(
            name: "Server",
            type: "AFPServer",
            nbpZone: "*",
            network: 1,
            node: 2,
            socket: 254
        )

        #expect(info.isKind(of: NSObject.self))
    }

    // MARK: - Edge Cases

    @Test func emptyStrings() throws {
        let original = XPCServerInfo(
            name: "",
            type: "",
            nbpZone: "",
            network: 0,
            node: 0,
            socket: 0,
            tcpAddresses: []
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded?.name == "")
        #expect(decoded?.type == "")
        #expect(decoded?.nbpZone == "")
        #expect(decoded?.appleTalkAddress == "0.0.0")
    }

    @Test func specialCharactersInName() throws {
        let original = XPCServerInfo(
            name: "Server's Test",
            type: "AFPServer",
            nbpZone: "Zone (Test)",
            network: 100,
            node: 50,
            socket: 254
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded?.name == "Server's Test")
        #expect(decoded?.nbpZone == "Zone (Test)")
    }

    @Test func unicodeInName() throws {
        let original = XPCServerInfo(
            name: "Server Name",
            type: "AFPServer",
            nbpZone: "*",
            network: 100,
            node: 50,
            socket: 254
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded?.name == original.name)
    }

    @Test func manyTCPAddresses() throws {
        let addresses = (1...100).map { "192.168.1.\($0)" }
        let original = XPCServerInfo(
            name: "Server",
            type: "AFPServer",
            nbpZone: "*",
            network: 100,
            node: 50,
            socket: 254,
            tcpAddresses: addresses
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded?.tcpAddresses.count == 100)
        #expect(decoded?.tcpAddresses == addresses)
    }

    @Test func networkNodeSocketBoundaryValues() throws {
        // Test with maximum UInt16 for network
        let original = XPCServerInfo(
            name: "Server",
            type: "AFPServer",
            nbpZone: "*",
            network: UInt16.max,
            node: UInt8.max,
            socket: UInt8.max
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded?.network == UInt16.max)
        #expect(decoded?.node == UInt8.max)
        #expect(decoded?.socket == UInt8.max)
    }

    @Test func networkNodeSocketZeroValues() throws {
        let original = XPCServerInfo(
            name: "Server",
            type: "AFPServer",
            nbpZone: "*",
            network: 0,
            node: 0,
            socket: 0
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCServerInfo(coder: unarchiver)

        #expect(decoded?.network == 0)
        #expect(decoded?.node == 0)
        #expect(decoded?.socket == 0)
    }

    @Test func displayNameContainsAllComponents() {
        let info = XPCServerInfo(
            name: "TestMac",
            type: "FileShare",
            nbpZone: "Engineering",
            network: 12345,
            node: 67,
            socket: 89,
            tcpAddresses: ["10.1.2.3"]
        )

        let displayName = info.displayName
        #expect(displayName.contains("TestMac"))
        #expect(displayName.contains("FileShare"))
        #expect(displayName.contains("Engineering"))
        #expect(displayName.contains("12345.67.89"))
        #expect(displayName.contains("10.1.2.3"))
    }
}
#endif
