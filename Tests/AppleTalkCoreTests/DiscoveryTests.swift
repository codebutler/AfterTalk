// DiscoveryTests.swift
// Tests for AppleTalk discovery types and address parsing

import Testing
import Foundation
@testable import AppleTalkCore

@Suite("Discovered Server Tests")
struct DiscoveredServerTests {
    @Test("DiscoveredServer initialization")
    func testInitialization() {
        let server = DiscoveredServer(
            object: "TestServer",
            type: "AFPServer",
            zone: "*",
            address: AppleTalkAddress(network: 65280, node: 1, socket: 250),
            tcpAddresses: ["192.168.1.100"]
        )

        #expect(server.object == "TestServer")
        #expect(server.type == "AFPServer")
        #expect(server.zone == "*")
        #expect(server.address?.network == 65280)
        #expect(server.address?.node == 1)
        #expect(server.address?.socket == 250)
        #expect(server.tcpAddresses == ["192.168.1.100"])
    }

    @Test("DiscoveredServer NBP name")
    func testNBPName() {
        let server = DiscoveredServer(
            object: "MyMac",
            type: "AFPServer",
            zone: "Engineering"
        )

        #expect(server.nbpName == "MyMac:AFPServer@Engineering")
    }

    @Test("DiscoveredServer display name with address")
    func testDisplayNameWithAddress() {
        let server = DiscoveredServer(
            object: "MyMac",
            type: "AFPServer",
            zone: "*",
            address: AppleTalkAddress(network: 100, node: 5, socket: 250)
        )

        #expect(server.displayName == "MyMac:AFPServer@* (100.5.250)")
    }

    @Test("DiscoveredServer display name with TCP")
    func testDisplayNameWithTCP() {
        let server = DiscoveredServer(
            object: "MyMac",
            type: "AFPServer",
            zone: "*",
            tcpAddresses: ["192.168.1.1", "10.0.0.1"]
        )

        #expect(server.displayName == "MyMac:AFPServer@* 192.168.1.1 10.0.0.1")
    }

    @Test("DiscoveredServer equality")
    func testEquality() {
        let server1 = DiscoveredServer(
            id: UUID(),
            object: "Server",
            type: "AFPServer",
            zone: "*"
        )
        let server2 = DiscoveredServer(
            id: UUID(),
            object: "Server",
            type: "AFPServer",
            zone: "*"
        )
        let server3 = DiscoveredServer(
            object: "OtherServer",
            type: "AFPServer",
            zone: "*"
        )

        // Same name/type/zone should be equal even with different IDs
        #expect(server1 == server2)
        #expect(server1 != server3)
    }

    @Test("DiscoveredServer hash")
    func testHash() {
        let server1 = DiscoveredServer(object: "Server", type: "AFPServer", zone: "*")
        let server2 = DiscoveredServer(object: "Server", type: "AFPServer", zone: "*")

        var set = Set<DiscoveredServer>()
        set.insert(server1)
        set.insert(server2)

        #expect(set.count == 1)
    }
}

@Suite("Discovery Error Tests")
struct DiscoveryErrorTests {
    @Test("Error descriptions")
    func testErrorDescriptions() {
        #expect(DiscoveryError.notAvailable("test").errorDescription == "test")
        #expect(DiscoveryError.timeout.errorDescription == "Discovery timed out")
        #expect(DiscoveryError.interfaceNotFound("en0").errorDescription == "Network interface not found: en0")
    }
}

@Suite("Address Parser Tests")
struct AddressParserTests {
    @Test("Parse full address with dots")
    func testParseAddressWithDots() throws {
        let addr = try AddressParser.parseAddress("65280.1.250")

        #expect(addr.network == 65280)
        #expect(addr.node == 1)
        #expect(addr.socket == 250)
    }

    @Test("Parse full address with colons")
    func testParseAddressWithColons() throws {
        let addr = try AddressParser.parseAddress("65280:1:250")

        #expect(addr.network == 65280)
        #expect(addr.node == 1)
        #expect(addr.socket == 250)
    }

    @Test("Parse address invalid format")
    func testParseAddressInvalid() {
        #expect(throws: DiscoveryError.self) {
            _ = try AddressParser.parseAddress("invalid")
        }
    }

    @Test("Parse address too few parts")
    func testParseAddressTooFewParts() {
        #expect(throws: DiscoveryError.self) {
            _ = try AddressParser.parseAddress("65280.1")
        }
    }

    @Test("Parse address node out of range")
    func testParseAddressNodeOutOfRange() {
        #expect(throws: DiscoveryError.self) {
            _ = try AddressParser.parseAddress("65280.256.250")
        }
    }

    @Test("Parse address without socket")
    func testParseAddressWithoutSocket() throws {
        #expect(AddressParser.parseNodeOrSocketAddress("65280.42") == AppleTalkAddress(network: 65280, node: 42, socket: 0))
        #expect(AddressParser.parseNodeOrSocketAddress("65280.42.6") == AppleTalkAddress(network: 65280, node: 42, socket: 6))
        // A bad socket must not turn into socket 0.
        #expect(AddressParser.parseNodeOrSocketAddress("65280.42.300") == nil)
        #expect(AddressParser.parseNodeOrSocketAddress("My.Server") == nil)
        // An empty type makes this the server "123" in zone "42", not an address.
        #expect(AddressParser.parseNodeOrSocketAddress("123::42") == nil)
        let (network, node) = try AddressParser.parseAddressWithoutSocket("65280.42")

        #expect(network == 65280)
        #expect(node == 42)
    }

    @Test("Parse NBP tuple full")
    func testParseNBPTupleFull() {
        let tuple = AddressParser.parseNBPTuple("MyServer:AFPServer@Engineering")

        #expect(tuple.object == "MyServer")
        #expect(tuple.type == "AFPServer")
        #expect(tuple.zone == "Engineering")
    }

    @Test("Parse NBP tuple name only")
    func testParseNBPTupleNameOnly() {
        let tuple = AddressParser.parseNBPTuple("MyServer")

        #expect(tuple.object == "MyServer")
        #expect(tuple.type == "AFPServer")  // Default
        #expect(tuple.zone == "*")  // Default
    }

    @Test("Parse NBP tuple name and type")
    func testParseNBPTupleNameAndType() {
        let tuple = AddressParser.parseNBPTuple("MyServer:LaserWriter")

        #expect(tuple.object == "MyServer")
        #expect(tuple.type == "LaserWriter")
        #expect(tuple.zone == "*")
    }

    @Test("Parse NBP tuple with zone only")
    func testParseNBPTupleWithZone() {
        let tuple = AddressParser.parseNBPTuple("=:AFPServer@Marketing")

        #expect(tuple.object == "=")
        #expect(tuple.type == "AFPServer")
        #expect(tuple.zone == "Marketing")
    }

    @Test("Parse NBP tuple wildcards")
    func testParseNBPTupleWildcards() {
        let tuple = AddressParser.parseNBPTuple("=:=@*")

        #expect(tuple.object == "=")
        #expect(tuple.type == "=")
        #expect(tuple.zone == "*")
    }
}

@Suite("NBP Lookup Tuple Tests")
struct NBPLookupTupleTests {
    @Test("Default values")
    func testDefaults() {
        let tuple = NBPLookupTuple()

        #expect(tuple.object == "=")
        #expect(tuple.type == "AFPServer")
        #expect(tuple.zone == "*")
    }

    @Test("Description")
    func testDescription() {
        let tuple = NBPLookupTuple(object: "Server", type: "LaserWriter", zone: "Zone1")

        #expect(tuple.description == "Server:LaserWriter@Zone1")
    }
}

@Suite("AppleTalk Address Extensions Tests")
struct AppleTalkAddressExtensionsTests {
    @Test("Address description")
    func testDescription() {
        let addr = AppleTalkAddress(network: 65280, node: 42, socket: 250)

        #expect(addr.description == "65280.42.250")
    }

    @Test("Address short description")
    func testShortDescription() {
        let addr = AppleTalkAddress(network: 65280, node: 42, socket: 250)

        #expect(addr.shortDescription == "65280.42")
    }
}
