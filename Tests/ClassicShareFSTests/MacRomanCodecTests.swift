// MacRomanCodecTests.swift
// Tests
//
// Unit tests for MacRoman encoding/decoding

import XCTest
@testable import Utilities

final class MacRomanCodecTests: XCTestCase {

    func testEncodeASCII() {
        let result = MacRomanCodec.encode("Hello")
        XCTAssertEqual(result, Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    func testDecodeASCII() {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])
        let result = MacRomanCodec.decode(data)
        XCTAssertEqual(result, "Hello")
    }

    func testEncodeSpecialCharacters() {
        // Test some MacRoman-specific characters
        // Ä = 0x80 in MacRoman
        let result = MacRomanCodec.encode("Ä")
        XCTAssertEqual(result, Data([0x80]))
    }

    func testDecodeSpecialCharacters() {
        // 0x80 = Ä in MacRoman
        let data = Data([0x80])
        let result = MacRomanCodec.decode(data)
        XCTAssertEqual(result, "Ä")
    }

    func testSanitizeFilename() {
        // Test colon replacement (: is path separator in Classic Mac)
        let result = MacRomanCodec.sanitizeFilename("Test:File.txt")
        XCTAssertEqual(result, "Test-File.txt")
    }

    func testSanitizeFilenameTruncation() {
        // HFS limit is 31 characters
        let longName = String(repeating: "A", count: 50)
        let result = MacRomanCodec.sanitizeFilename(longName, forHFSPlus: false)
        XCTAssertEqual(result.count, 31)
    }

    func testSanitizeFilenameHFSPlus() {
        // HFS+ limit is 255 characters
        let longName = String(repeating: "A", count: 300)
        let result = MacRomanCodec.sanitizeFilename(longName, forHFSPlus: true)
        XCTAssertEqual(result.count, 255)
    }

    func testSanitizeEmptyFilename() {
        let result = MacRomanCodec.sanitizeFilename("")
        XCTAssertEqual(result, "Untitled")
    }

    func testConvertPathToMacFormat() {
        let unixPath = "/Users/test/Documents"
        let result = MacRomanCodec.convertPathToMacFormat(unixPath)
        XCTAssertEqual(result, "Users:test:Documents")
    }

    func testConvertPathToUnixFormat() {
        let macPath = "Macintosh HD:Users:test"
        let result = MacRomanCodec.convertPathToUnixFormat(macPath)
        XCTAssertEqual(result, "/Macintosh HD/Users/test")
    }

    func testStringExtensionMacRomanData() {
        let string = "Hello"
        let data = string.macRomanData
        XCTAssertEqual(data, Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    func testStringExtensionAsMacFilename() {
        let string = "Test:File.txt"
        let result = string.asMacFilename()
        XCTAssertEqual(result, "Test-File.txt")
    }
}
