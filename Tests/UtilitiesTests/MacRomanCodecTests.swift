// MacRomanCodecTests.swift
// Tests
//
// Unit tests for MacRoman encoding/decoding

import Foundation
import Testing
@testable import Utilities

@Suite(.serialized) struct MacRomanCodecTests {

    @Test func encodeASCII() {
        let result = MacRomanCodec.encode("Hello")
        #expect(result == Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    @Test func decodeASCII() {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])
        let result = MacRomanCodec.decode(data)
        #expect(result == "Hello")
    }

    // Note: These tests require Foundation's .macOSRoman encoding which is only
    // available on Apple platforms. On Linux, String.Encoding.macOSRoman is not
    // properly supported.
    #if canImport(Darwin)
    @Test func encodeSpecialCharacters() {
        // Test some MacRoman-specific characters
        // A-umlaut = 0x80 in MacRoman
        let result = MacRomanCodec.encode("\u{00C4}")
        #expect(result == Data([0x80]))
    }

    /// Also without Foundation's own normalization, which the browser build doesn't have.
    @Test func encodeDecomposedAccents() {
        #expect(MacRomanCodec.encode("Cafe\u{301} A\u{30A}") == MacRomanCodec.encode("Caf\u{E9} \u{C5}"))
        #expect(MacRomanCodec.encode("Cafe\u{301}") == Data([0x43, 0x61, 0x66, 0x8E]))
    }

    @Test func decodeSpecialCharacters() {
        // 0x80 = A-umlaut in MacRoman
        let data = Data([0x80])
        let result = MacRomanCodec.decode(data)
        #expect(result == "\u{00C4}")
    }
    #endif

    @Test func sanitizeFilename() {
        // Test colon replacement (: is path separator in Classic Mac)
        let result = MacRomanCodec.sanitizeFilename("Test:File.txt")
        #expect(result == "Test/File.txt")
    }

    @Test func sanitizeFilenameTruncation() {
        // HFS limit is 31 characters
        let longName = String(repeating: "A", count: 50)
        let result = MacRomanCodec.sanitizeFilename(longName, forHFSPlus: false)
        #expect(result.count == 31)
    }

    @Test func sanitizeFilenameHFSPlus() {
        // HFS+ limit is 255 characters
        let longName = String(repeating: "A", count: 300)
        let result = MacRomanCodec.sanitizeFilename(longName, forHFSPlus: true)
        #expect(result.count == 255)
    }

    @Test func sanitizeEmptyFilename() {
        let result = MacRomanCodec.sanitizeFilename("")
        #expect(result == "Untitled")
    }

    @Test func convertPathToMacFormat() {
        let unixPath = "/Users/test/Documents"
        let result = MacRomanCodec.convertPathToMacFormat(unixPath)
        #expect(result == "Users:test:Documents")
    }

    @Test func convertPathToUnixFormat() {
        let macPath = "Macintosh HD:Users:test"
        let result = MacRomanCodec.convertPathToUnixFormat(macPath)
        #expect(result == "/Macintosh HD/Users/test")
    }

    @Test func stringExtensionMacRomanData() {
        let string = "Hello"
        let data = string.macRomanData
        #expect(data == Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    @Test func stringExtensionAsMacFilename() {
        let string = "Test:File.txt"
        let result = string.asMacFilename()
        #expect(result == "Test/File.txt")
    }

    // MARK: - Additional Coverage Tests

    @Test func encodeWithReplacement() {
        // Test encoding with replacement for unencodable characters
        let result = MacRomanCodec.encodeWithReplacement("Hello\u{1F600}World")  // emoji
        #expect(result.contains(0x3F))  // The emoji should be replaced with '?' (0x3F)
    }

    @Test func encodeWithReplacementCustomReplacement() {
        // Test with custom replacement character
        let result = MacRomanCodec.encodeWithReplacement("Test\u{1F600}", replacement: 0x2A)  // '*'
        #expect(result.contains(0x2A))
    }

    @Test func encodeWithReplacementASCII() {
        // Pure ASCII should encode without replacements
        let result = MacRomanCodec.encodeWithReplacement("Hello")
        #expect(result == Data([0x48, 0x65, 0x6C, 0x6C, 0x6F]))
    }

    #if canImport(Darwin)
    @Test func encodeWithReplacementHighByteCharacters() {
        // Test MacRoman high-byte characters are correctly encoded
        let result = MacRomanCodec.encodeWithReplacement("\u{00C4}")  // 0x80 in MacRoman
        #expect(result == Data([0x80]))
    }
    #endif

    @Test func decodeFromBytesArray() {
        let bytes: [UInt8] = [0x48, 0x65, 0x6C, 0x6C, 0x6F]
        let result = MacRomanCodec.decode(bytes)
        #expect(result == "Hello")
    }

    @Test func decodeFromEmptyBytesArray() {
        let bytes: [UInt8] = []
        let result = MacRomanCodec.decode(bytes)
        #expect(result == "")
    }

    @Test func stringInitFromMacRomanData() {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])
        let result = String(macRoman: data)
        #expect(result == "Hello")
    }

    @Test func sanitizeFilenameControlCharacters() {
        // Test control character removal
        let result = MacRomanCodec.sanitizeFilename("Test\u{0001}\u{001F}File")
        #expect(result == "TestFile")
    }

    @Test func sanitizeFilenameDELCharacter() {
        // Test DEL character (127) removal
        let result = MacRomanCodec.sanitizeFilename("Test\u{007F}File")
        #expect(result == "TestFile")
    }

    @Test func sanitizeFilenameAllControlChars() {
        // Filename of only control characters should become "Untitled"
        let result = MacRomanCodec.sanitizeFilename("\u{0001}\u{0002}\u{0003}")
        #expect(result == "Untitled")
    }

    @Test func sanitizeFilenameMultipleColons() {
        let result = MacRomanCodec.sanitizeFilename("Test:Foo:Bar.txt")
        #expect(result == "Test/Foo/Bar.txt")
    }

    @Test func convertPathToUnixFormatRelative() {
        // Relative Mac paths start with :
        let macPath = ":Folder:File.txt"
        let result = MacRomanCodec.convertPathToUnixFormat(macPath)
        #expect(result == "Folder/File.txt")
    }

    @Test func convertPathToUnixFormatAbsolute() {
        // Absolute Mac paths don't start with :
        let macPath = "Volume:Folder:File.txt"
        let result = MacRomanCodec.convertPathToUnixFormat(macPath)
        #expect(result == "/Volume/Folder/File.txt")
    }

    @Test func convertPathToMacFormatRelative() {
        // Multi-component relative Unix paths require a leading ':' on Classic Mac
        // (without leading ':', Classic Mac interprets the first component as a volume name)
        let unixPath = "Folder/File.txt"
        let result = MacRomanCodec.convertPathToMacFormat(unixPath)
        #expect(result == ":Folder:File.txt")
    }

    @Test func convertPathToMacFormatEmpty() {
        let unixPath = ""
        let result = MacRomanCodec.convertPathToMacFormat(unixPath)
        #expect(result == "")
    }

    @Test func stringExtensionAsMacFilenameHFS() {
        let string = "Test:File.txt"
        let result = string.asMacFilename(forHFSPlus: false)
        #expect(result == "Test/File.txt")
    }

    @Test func encodeReturnsNil() {
        // For standard ASCII, encode should always succeed
        let result = MacRomanCodec.encode("Hello")
        #expect(result != nil)
    }

    @Test func decodeEmptyData() {
        let result = MacRomanCodec.decode(Data())
        #expect(result == "")
    }

    // MARK: - Additional Coverage Tests for 100%

    @Test func sanitizeFilenameWithOnlyControlChars() {
        // All control characters should result in empty string, then "Untitled"
        let result = MacRomanCodec.sanitizeFilename("\u{0000}\u{0001}\u{001F}\u{007F}")
        #expect(result == "Untitled")
    }

    @Test func sanitizeFilenameNormalCharacters() {
        // Normal characters should pass through unchanged
        let result = MacRomanCodec.sanitizeFilename("NormalFile.txt")
        #expect(result == "NormalFile.txt")
    }

    @Test func sanitizeFilenameWithMultipleColonsAndControl() {
        // Multiple colons and control characters
        let result = MacRomanCodec.sanitizeFilename("A:B\u{0001}:C")
        #expect(result == "A/B/C")
    }

    @Test func sanitizeFilenameExactlyMaxLength() {
        // HFS+ exactly 255 characters - should not truncate
        let name = String(repeating: "A", count: 255)
        let result = MacRomanCodec.sanitizeFilename(name, forHFSPlus: true)
        #expect(result.count == 255)
    }

    @Test func sanitizeFilenameJustOverMaxLength() {
        // HFS+ 256 characters - should truncate to 255
        let name = String(repeating: "A", count: 256)
        let result = MacRomanCodec.sanitizeFilename(name, forHFSPlus: true)
        #expect(result.count == 255)
    }

    @Test func sanitizeFilenameHFSExactlyMaxLength() {
        // HFS exactly 31 characters - should not truncate
        let name = String(repeating: "A", count: 31)
        let result = MacRomanCodec.sanitizeFilename(name, forHFSPlus: false)
        #expect(result.count == 31)
    }

    @Test func convertPathToMacFormatSingleComponent() {
        let unixPath = "file.txt"
        let result = MacRomanCodec.convertPathToMacFormat(unixPath)
        #expect(result == "file.txt")
    }

    @Test func convertPathToUnixFormatSingleComponent() {
        let macPath = "file.txt"
        let result = MacRomanCodec.convertPathToUnixFormat(macPath)
        #expect(result == "/file.txt")  // Absolute path (no leading colon)
    }

    @Test func convertPathToUnixFormatEmpty() {
        let macPath = ""
        let result = MacRomanCodec.convertPathToUnixFormat(macPath)
        #expect(result == "/")
    }

    @Test func stringInitFromMacRomanEmptyData() {
        let data = Data()
        let result = String(macRoman: data)
        #expect(result == "")
    }

    @Test func macRomanDataFromEmptyString() {
        let string = ""
        let data = string.macRomanData
        #expect(data == Data())
    }

    @Test func asMacFilenameDefault() {
        // Test default forHFSPlus: true parameter
        let result = "File:Name.txt".asMacFilename()
        #expect(result == "File/Name.txt")
    }

    @Test func encodeWithReplacementEmptyString() {
        let result = MacRomanCodec.encodeWithReplacement("")
        #expect(result == Data())
    }

    @Test func decodeFromSingleByte() {
        let bytes: [UInt8] = [0x41]  // 'A'
        let result = MacRomanCodec.decode(bytes)
        #expect(result == "A")
    }

    #if canImport(Darwin)
    @Test func encodeWithReplacementMixedContent() {
        // ASCII + MacRoman high byte + unencodable
        let result = MacRomanCodec.encodeWithReplacement("A\u{00C4}\u{1F600}")  // A + A-umlaut + emoji
        #expect(result[0] == 0x41)  // A
        #expect(result[1] == 0x80)  // A-umlaut in MacRoman
        #expect(result[2] == 0x3F)  // Replacement for emoji
    }
    #endif
}

// MARK: - MacRomanParsing Tests

import BinaryParsing

@Suite(.serialized) struct MacRomanParsingTests {

    // MARK: - Pascal String Parsing Tests

    @Test func parseMacRomanPascalEmpty() throws {
        let data = Data([0x00])  // Length = 0
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanPascal: &span)
        }
        #expect(result == "")
    }

    @Test func parseMacRomanPascalSimple() throws {
        let data = Data([0x05, 0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello"
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanPascal: &span)
        }
        #expect(result == "Hello")
    }

    @Test func parseMacRomanPascalMaxLength() throws {
        // Maximum Pascal string length is 255 bytes
        var data = Data([255])  // Length = 255
        for _ in 0..<255 {
            data.append(0x41)  // 'A'
        }
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanPascal: &span)
        }
        #expect(result.count == 255)
        #expect(result == String(repeating: "A", count: 255))
    }

    @Test func parseMacRomanPascalHighBytes() throws {
        // Test MacRoman high-byte characters (works cross-platform via MacRomanCodec)
        let data = Data([0x03, 0x80, 0x81, 0x82])  // MacRoman: A-umlaut, A-ring, C-cedilla
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanPascal: &span)
        }
        #expect(result.count == 3)
        // 0x80 = A-umlaut (U+00C4)
        #expect(result.unicodeScalars.first?.value == 0x00C4)
    }

    @Test func parseMacRomanPascalInsufficientData() throws {
        // Length byte says 10, but only 5 bytes of data follow
        let data = Data([0x0A, 0x48, 0x65, 0x6C, 0x6C, 0x6F])  // Length = 10, but only 5 chars
        #expect(throws: (any Error).self) {
            _ = try data.withParserSpan { span in
                try String(parsingMacRomanPascal: &span)
            }
        }
    }

    // MARK: - Null-Terminated String Parsing Tests

    @Test func parseMacRomanNulTerminatedSimple() throws {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x00])  // "Hello\0"
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanNulTerminated: &span)
        }
        #expect(result == "Hello")
    }

    @Test func parseMacRomanNulTerminatedEmpty() throws {
        let data = Data([0x00])  // Just null terminator
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanNulTerminated: &span)
        }
        #expect(result == "")
    }

    @Test func parseMacRomanNulTerminatedWithMaxLength() throws {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F, 0x57, 0x6F, 0x72, 0x6C, 0x64, 0x00])  // "HelloWorld\0"
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanNulTerminated: &span, maxLength: 5)
        }
        #expect(result == "Hello")  // Truncated at maxLength
    }

    @Test func parseMacRomanNulTerminatedMaxLengthBeforeNull() throws {
        let data = Data([0x41, 0x42, 0x43, 0x00, 0x44])  // "ABC\0D"
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanNulTerminated: &span, maxLength: 10)
        }
        #expect(result == "ABC")  // Stops at null, not maxLength
    }

    @Test func parseMacRomanNulTerminatedNoTerminator() throws {
        let data = Data([0x48, 0x65, 0x6C, 0x6C, 0x6F])  // "Hello" with no null
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanNulTerminated: &span)
        }
        // Should read until end of span
        #expect(result == "Hello")
    }

    @Test func parseMacRomanNulTerminatedHighBytes() throws {
        // MacRoman high bytes with null terminator (works cross-platform via MacRomanCodec)
        let data = Data([0x80, 0x81, 0x82, 0x00])
        let result = try data.withParserSpan { span in
            try String(parsingMacRomanNulTerminated: &span)
        }
        #expect(result.count == 3)
    }

    // MARK: - AFP Timestamp Parsing Tests

    @Test func parseAFPTimestampZero() throws {
        let data = Data([0x00, 0x00, 0x00, 0x00])  // 0 seconds since 2000-01-01
        let result = try data.withParserSpan { span in
            try Date(parsingAFPTimestamp: &span)
        }
        // AFP epoch is 2000-01-01 00:00:00 UTC
        let afpEpoch = Date(timeIntervalSince1970: 946_684_800)
        #expect(result == afpEpoch)
    }

    @Test func parseAFPTimestampPositive() throws {
        let data = Data([0x00, 0x00, 0x00, 0x3C])  // 60 seconds after epoch
        let result = try data.withParserSpan { span in
            try Date(parsingAFPTimestamp: &span)
        }
        let expected = Date(timeIntervalSince1970: 946_684_800 + 60)
        #expect(result == expected)
    }

    @Test func parseAFPTimestampNegative() throws {
        // Negative offset (before 2000)
        // 0xFFFFFFFF = -1 as signed 32-bit
        let data = Data([0xFF, 0xFF, 0xFF, 0xFF])
        let result = try data.withParserSpan { span in
            try Date(parsingAFPTimestamp: &span)
        }
        // -1 second from AFP epoch
        let expected = Date(timeIntervalSince1970: 946_684_800 - 1)
        #expect(result == expected)
    }

    @Test func parseAFPTimestampLargePositive() throws {
        // Large positive offset - just verify it parses correctly
        let data = Data([0x25, 0x9D, 0xA3, 0x00])  // 0x259DA300 = 631,153,408
        let result = try data.withParserSpan { span in
            try Date(parsingAFPTimestamp: &span)
        }
        let offset = Int32(bitPattern: 0x259DA300)
        let expected = Date(timeIntervalSince1970: 946_684_800 + Double(offset))
        #expect(result == expected)
    }

    @Test func parseAFPTimestampMaxPositive() throws {
        // Maximum positive value: 0x7FFFFFFF
        let data = Data([0x7F, 0xFF, 0xFF, 0xFF])
        let result = try data.withParserSpan { span in
            try Date(parsingAFPTimestamp: &span)
        }
        let expected = Date(timeIntervalSince1970: 946_684_800 + Double(Int32.max))
        #expect(result == expected)
    }

    @Test func parseAFPTimestampMinNegative() throws {
        // Minimum negative value: 0x80000000 = -2147483648
        let data = Data([0x80, 0x00, 0x00, 0x00])
        let result = try data.withParserSpan { span in
            try Date(parsingAFPTimestamp: &span)
        }
        let expected = Date(timeIntervalSince1970: 946_684_800 + Double(Int32.min))
        #expect(result == expected)
    }

    @Test func parseAFPTimestampInsufficientData() throws {
        let data = Data([0x00, 0x00])  // Only 2 bytes, need 4
        #expect(throws: (any Error).self) {
            _ = try data.withParserSpan { span in
                try Date(parsingAFPTimestamp: &span)
            }
        }
    }

    // MARK: - MacRomanDecodingError Tests

    @Test func macRomanDecodingErrorInit() {
        let error: any Error = MacRomanDecodingError()
        #expect(error is MacRomanDecodingError)
    }

    // MARK: - Tests for MacRomanDecodingError throws

    // Note: MacRomanDecodingError is thrown when String(data:encoding:.macOSRoman) returns nil.
    // On Darwin platforms, .macOSRoman never fails for any byte sequence since MacRoman
    // has a character defined for all 256 byte values. These error paths are defensive
    // and cannot be triggered with standard inputs on Darwin.
}
