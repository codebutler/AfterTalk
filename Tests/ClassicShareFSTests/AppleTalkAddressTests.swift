// AppleTalkAddressTests.swift
// Tests
//
// Unit tests for AppleTalk address handling

import XCTest
@testable import AppleTalkCore
@testable import ClassicShareCLI

final class AppleTalkAddressTests: XCTestCase {

    // MARK: - AppleTalkAddress Initialization Tests

    func testAddressInit() {
        let address = AppleTalkAddress(network: 65280, node: 1, socket: 4)

        XCTAssertEqual(address.network, 65280)
        XCTAssertEqual(address.node, 1)
        XCTAssertEqual(address.socket, 4)
    }

    func testAddressInitZero() {
        let address = AppleTalkAddress(network: 0, node: 0, socket: 0)

        XCTAssertEqual(address.network, 0)
        XCTAssertEqual(address.node, 0)
        XCTAssertEqual(address.socket, 0)
    }

    func testAddressInitMax() {
        let address = AppleTalkAddress(network: UInt16.max, node: UInt8.max, socket: UInt8.max)

        XCTAssertEqual(address.network, UInt16.max)
        XCTAssertEqual(address.node, UInt8.max)
        XCTAssertEqual(address.socket, UInt8.max)
    }

    // MARK: - Equality Tests

    func testAddressEquality() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 50, socket: 25)

        XCTAssertEqual(address1, address2)
    }

    func testAddressInequalityNetwork() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 101, node: 50, socket: 25)

        XCTAssertNotEqual(address1, address2)
    }

    func testAddressInequalityNode() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 51, socket: 25)

        XCTAssertNotEqual(address1, address2)
    }

    func testAddressInequalitySocket() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 50, socket: 26)

        XCTAssertNotEqual(address1, address2)
    }

    // MARK: - Hashing Tests

    func testAddressHashing() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 50, socket: 25)

        var set = Set<AppleTalkAddress>()
        set.insert(address1)
        set.insert(address2)

        XCTAssertEqual(set.count, 1)
    }

    func testAddressHashingDifferent() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 200, node: 50, socket: 25)

        var set = Set<AppleTalkAddress>()
        set.insert(address1)
        set.insert(address2)

        XCTAssertEqual(set.count, 2)
    }

    // MARK: - Common Address Values

    func testLocalTalkAddress() {
        // LocalTalk uses network 0
        let address = AppleTalkAddress(network: 0, node: 128, socket: 250)
        XCTAssertEqual(address.network, 0)
    }

    func testEtherTalkAddress() {
        // EtherTalk often uses network 0xFF00 (65280)
        let address = AppleTalkAddress(network: 0xFF00, node: 226, socket: 254)
        XCTAssertEqual(address.network, 65280)
    }

    func testWellKnownSockets() {
        // RTMP socket
        let rtmpAddress = AppleTalkAddress(network: 0, node: 1, socket: 1)
        XCTAssertEqual(rtmpAddress.socket, 1)

        // NBP socket
        let nbpAddress = AppleTalkAddress(network: 0, node: 1, socket: 2)
        XCTAssertEqual(nbpAddress.socket, 2)

        // AEP socket
        let aepAddress = AppleTalkAddress(network: 0, node: 1, socket: 4)
        XCTAssertEqual(aepAddress.socket, 4)

        // ZIP socket
        let zipAddress = AppleTalkAddress(network: 0, node: 1, socket: 6)
        XCTAssertEqual(zipAddress.socket, 6)
    }

    // MARK: - AppleTalkAddressParser Tests

    func testParseValidDotSeparated() throws {
        let address = try AppleTalkAddressParser.parse("65280.226.254")

        XCTAssertEqual(address.network, 65280)
        XCTAssertEqual(address.node, 226)
        XCTAssertEqual(address.socket, 254)
    }

    func testParseValidColonSeparated() throws {
        let address = try AppleTalkAddressParser.parse("65280:226:254")

        XCTAssertEqual(address.network, 65280)
        XCTAssertEqual(address.node, 226)
        XCTAssertEqual(address.socket, 254)
    }

    func testParseValidMixedSeparators() throws {
        let address = try AppleTalkAddressParser.parse("65280.226:254")

        XCTAssertEqual(address.network, 65280)
        XCTAssertEqual(address.node, 226)
        XCTAssertEqual(address.socket, 254)
    }

    func testParseValidZeroNetwork() throws {
        let address = try AppleTalkAddressParser.parse("0.128.250")

        XCTAssertEqual(address.network, 0)
        XCTAssertEqual(address.node, 128)
        XCTAssertEqual(address.socket, 250)
    }

    func testParseValidMaxValues() throws {
        let address = try AppleTalkAddressParser.parse("65535.255.255")

        XCTAssertEqual(address.network, 65535)
        XCTAssertEqual(address.node, 255)
        XCTAssertEqual(address.socket, 255)
    }

    func testParseValidMinValues() throws {
        let address = try AppleTalkAddressParser.parse("0.0.0")

        XCTAssertEqual(address.network, 0)
        XCTAssertEqual(address.node, 0)
        XCTAssertEqual(address.socket, 0)
    }

    // MARK: - Parser Error Tests

    func testParseInvalidTooFewParts() {
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("65280.226")) { error in
            // Should throw an error
            XCTAssertNotNil(error)
        }
    }

    func testParseInvalidTooManyParts() {
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("65280.226.254.1")) { error in
            XCTAssertNotNil(error)
        }
    }

    func testParseInvalidEmptyString() {
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("")) { error in
            XCTAssertNotNil(error)
        }
    }

    func testParseInvalidNonNumeric() {
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("abc.def.ghi")) { error in
            XCTAssertNotNil(error)
        }
    }

    func testParseInvalidNetworkTooLarge() {
        // Network must fit in UInt16 (max 65535)
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("100000.1.1")) { error in
            XCTAssertNotNil(error)
        }
    }

    func testParseInvalidNodeTooLarge() {
        // Node must fit in UInt8 (max 255)
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("0.300.1")) { error in
            XCTAssertNotNil(error)
        }
    }

    func testParseInvalidSocketTooLarge() {
        // Socket must fit in UInt8 (max 255)
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("0.1.300")) { error in
            XCTAssertNotNil(error)
        }
    }

    func testParseInvalidNegative() {
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("-1.1.1")) { error in
            XCTAssertNotNil(error)
        }
    }

    func testParseInvalidPartiallyNumeric() {
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("65280.abc.254")) { error in
            XCTAssertNotNil(error)
        }
    }

    func testParseInvalidWithSpaces() {
        XCTAssertThrowsError(try AppleTalkAddressParser.parse("65280. 226.254")) { error in
            XCTAssertNotNil(error)
        }
    }

    // MARK: - Sendable Conformance

    func testAddressIsSendable() {
        // This test ensures AppleTalkAddress conforms to Sendable
        // by using it in a context that requires Sendable
        let address = AppleTalkAddress(network: 100, node: 50, socket: 25)

        let expectation = expectation(description: "Address can be sent to another task")

        Task {
            let _ = address  // Use in another task (requires Sendable)
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 1.0)
    }

    // MARK: - Use as Dictionary Key

    func testAddressAsDictionaryKey() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 200, node: 60, socket: 35)

        var dict = [AppleTalkAddress: String]()
        dict[address1] = "Server 1"
        dict[address2] = "Server 2"

        XCTAssertEqual(dict[address1], "Server 1")
        XCTAssertEqual(dict[address2], "Server 2")
    }

    func testAddressAsDictionaryKeyDuplicate() {
        let address1 = AppleTalkAddress(network: 100, node: 50, socket: 25)
        let address2 = AppleTalkAddress(network: 100, node: 50, socket: 25)

        var dict = [AppleTalkAddress: String]()
        dict[address1] = "Server 1"
        dict[address2] = "Server 2"

        XCTAssertEqual(dict.count, 1)
        XCTAssertEqual(dict[address1], "Server 2")  // Second write wins
    }
}
