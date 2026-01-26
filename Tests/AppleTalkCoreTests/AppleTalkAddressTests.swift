// AppleTalkAddressTests.swift
// Tests
//
// Unit tests for AppleTalk address handling

import Foundation
import Testing
@testable import AppleTalkCore
@testable import AfterTalkCLI

@Suite(.serialized) struct AppleTalkAddressTests {

    // MARK: - AppleTalkAddress Initialization Tests

    @Test func addressInit() {
        let address = AppleTalkAddress(network: 65280, node: 1, socket: 4)

        #expect(address.network == 65280)
        #expect(address.node == 1)
        #expect(address.socket == 4)
    }

    @Test func addressInitZero() {
        let address = AppleTalkAddress(network: 0, node: 0, socket: 0)

        #expect(address.network == 0)
        #expect(address.node == 0)
        #expect(address.socket == 0)
    }

    @Test func addressInitMax() {
        let address = AppleTalkAddress(network: UInt16.max, node: UInt8.max, socket: UInt8.max)

        #expect(address.network == UInt16.max)
        #expect(address.node == UInt8.max)
        #expect(address.socket == UInt8.max)
    }

    // MARK: - Equality Tests

    @Test func addressEquality() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 50, socket: 25)

        #expect(address1 == address2)
    }

    @Test func addressInequalityNetwork() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 101, node: 50, socket: 25)

        #expect(address1 != address2)
    }

    @Test func addressInequalityNode() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 51, socket: 25)

        #expect(address1 != address2)
    }

    @Test func addressInequalitySocket() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 50, socket: 26)

        #expect(address1 != address2)
    }

    // MARK: - Hashing Tests

    @Test func addressHashing() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 50, socket: 25)

        var set = Set<AppleTalkAddress>()
        set.insert(address1)
        set.insert(address2)

        #expect(set.count == 1)
    }

    @Test func addressHashingDifferent() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 200, node: 50, socket: 25)

        var set = Set<AppleTalkAddress>()
        set.insert(address1)
        set.insert(address2)

        #expect(set.count == 2)
    }

    // MARK: - Common Address Values

    @Test func localTalkAddress() {
        // LocalTalk uses network 0
        let address = AppleTalkAddress(network: 0, node: 128, socket: 250)
        #expect(address.network == 0)
    }

    @Test func etherTalkAddress() {
        // EtherTalk often uses network 0xFF00 (65280)
        let address = AppleTalkAddress(network: 0xFF00, node: 226, socket: 254)
        #expect(address.network == 65280)
    }

    @Test func wellKnownSockets() {
        // RTMP socket
        let rtmpAddress = AppleTalkAddress(network: 0, node: 1, socket: 1)
        #expect(rtmpAddress.socket == 1)

        // NBP socket
        let nbpAddress = AppleTalkAddress(network: 0, node: 1, socket: 2)
        #expect(nbpAddress.socket == 2)

        // AEP socket
        let aepAddress = AppleTalkAddress(network: 0, node: 1, socket: 4)
        #expect(aepAddress.socket == 4)

        // ZIP socket
        let zipAddress = AppleTalkAddress(network: 0, node: 1, socket: 6)
        #expect(zipAddress.socket == 6)
    }

    // MARK: - AppleTalkAddressParser Tests

    @Test func parseValidDotSeparated() throws {
        let address = try AppleTalkAddressParser.parse("65280.226.254")

        #expect(address.network == 65280)
        #expect(address.node == 226)
        #expect(address.socket == 254)
    }

    @Test func parseValidColonSeparated() throws {
        let address = try AppleTalkAddressParser.parse("65280:226:254")

        #expect(address.network == 65280)
        #expect(address.node == 226)
        #expect(address.socket == 254)
    }

    @Test func parseValidMixedSeparators() throws {
        let address = try AppleTalkAddressParser.parse("65280.226:254")

        #expect(address.network == 65280)
        #expect(address.node == 226)
        #expect(address.socket == 254)
    }

    @Test func parseValidZeroNetwork() throws {
        let address = try AppleTalkAddressParser.parse("0.128.250")

        #expect(address.network == 0)
        #expect(address.node == 128)
        #expect(address.socket == 250)
    }

    @Test func parseValidMaxValues() throws {
        let address = try AppleTalkAddressParser.parse("65535.255.255")

        #expect(address.network == 65535)
        #expect(address.node == 255)
        #expect(address.socket == 255)
    }

    @Test func parseValidMinValues() throws {
        let address = try AppleTalkAddressParser.parse("0.0.0")

        #expect(address.network == 0)
        #expect(address.node == 0)
        #expect(address.socket == 0)
    }

    // MARK: - Parser Error Tests

    @Test func parseInvalidTooFewParts() {
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("65280.226")
        }
    }

    @Test func parseInvalidTooManyParts() {
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("65280.226.254.1")
        }
    }

    @Test func parseInvalidEmptyString() {
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("")
        }
    }

    @Test func parseInvalidNonNumeric() {
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("abc.def.ghi")
        }
    }

    @Test func parseInvalidNetworkTooLarge() {
        // Network must fit in UInt16 (max 65535)
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("100000.1.1")
        }
    }

    @Test func parseInvalidNodeTooLarge() {
        // Node must fit in UInt8 (max 255)
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("0.300.1")
        }
    }

    @Test func parseInvalidSocketTooLarge() {
        // Socket must fit in UInt8 (max 255)
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("0.1.300")
        }
    }

    @Test func parseInvalidNegative() {
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("-1.1.1")
        }
    }

    @Test func parseInvalidPartiallyNumeric() {
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("65280.abc.254")
        }
    }

    @Test func parseInvalidWithSpaces() {
        #expect(throws: (any Error).self) {
            try AppleTalkAddressParser.parse("65280. 226.254")
        }
    }

    // MARK: - Sendable Conformance

    @Test func addressIsSendable() async {
        // This test ensures AppleTalkAddress conforms to Sendable
        // by using it in a context that requires Sendable
        let address = AppleTalkAddress(network: 100, node: 50, socket: 25)

        await withCheckedContinuation { continuation in
            Task {
                let _ = address  // Use in another task (requires Sendable)
                continuation.resume()
            }
        }
    }

    // MARK: - Use as Dictionary Key

    @Test func addressAsDictionaryKey() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 200, node: 60, socket: 35)

        var dict = [AppleTalkAddress: String]()
        dict[address1] = "Server 1"
        dict[address2] = "Server 2"

        #expect(dict[address1] == "Server 1")
        #expect(dict[address2] == "Server 2")
    }

    @Test func addressAsDictionaryKeyDuplicate() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 50, socket: 25)

        var dict = [AppleTalkAddress: String]()
        dict[address1] = "Server 1"
        dict[address2] = "Server 2"

        #expect(dict.count == 1)
        #expect(dict[address1] == "Server 2")  // Second write wins
    }
}
