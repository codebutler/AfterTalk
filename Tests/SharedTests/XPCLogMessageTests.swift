// XPCLogMessageTests.swift
// Tests
//
// Unit tests for XPCLogMessage NSSecureCoding

import Testing
import Foundation
@testable import Shared

#if os(macOS)
@Suite(.serialized) struct XPCLogMessageTests {

    // MARK: - Initialization Tests

    @Test func initializationSetsAllProperties() {
        let beforeInit = Date()
        let message = XPCLogMessage(
            level: "debug",
            category: "handler",
            message: "Test message"
        )
        let afterInit = Date()

        #expect(message.level == "debug")
        #expect(message.category == "handler")
        #expect(message.message == "Test message")
        #expect(message.timestamp >= beforeInit)
        #expect(message.timestamp <= afterInit)
    }

    @Test func initializationWithInfoLevel() {
        let message = XPCLogMessage(
            level: "info",
            category: "main",
            message: "Info message"
        )

        #expect(message.level == "info")
        #expect(message.category == "main")
    }

    @Test func initializationWithErrorLevel() {
        let message = XPCLogMessage(
            level: "error",
            category: "network",
            message: "Connection failed"
        )

        #expect(message.level == "error")
    }

    @Test func initializationWithFaultLevel() {
        let message = XPCLogMessage(
            level: "fault",
            category: "critical",
            message: "System fault occurred"
        )

        #expect(message.level == "fault")
    }

    // MARK: - NSSecureCoding Tests

    @Test func supportsSecureCoding() {
        #expect(XPCLogMessage.supportsSecureCoding == true)
    }

    @Test func encodeAndDecodeRoundTrip() throws {
        let original = XPCLogMessage(
            level: "debug",
            category: "handler",
            message: "Test round trip"
        )

        // Encode
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        // Decode
        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded != nil)
        #expect(decoded?.level == original.level)
        #expect(decoded?.category == original.category)
        #expect(decoded?.message == original.message)
        #expect(decoded?.timestamp == original.timestamp)
    }

    @Test func encodeAndDecodePreservesTimestamp() throws {
        let original = XPCLogMessage(
            level: "info",
            category: "test",
            message: "Timestamp test"
        )
        let originalTimestamp = original.timestamp

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded?.timestamp == originalTimestamp)
    }

    @Test func decodeFailsWithMissingTimestamp() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        // Don't encode timestamp
        archiver.encode("debug" as NSString, forKey: "level")
        archiver.encode("handler" as NSString, forKey: "category")
        archiver.encode("message" as NSString, forKey: "message")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingLevel() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(Date() as NSDate, forKey: "timestamp")
        // Don't encode level
        archiver.encode("handler" as NSString, forKey: "category")
        archiver.encode("message" as NSString, forKey: "message")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingCategory() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(Date() as NSDate, forKey: "timestamp")
        archiver.encode("debug" as NSString, forKey: "level")
        // Don't encode category
        archiver.encode("message" as NSString, forKey: "message")
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded == nil)
    }

    @Test func decodeFailsWithMissingMessage() throws {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.encode(Date() as NSDate, forKey: "timestamp")
        archiver.encode("debug" as NSString, forKey: "level")
        archiver.encode("handler" as NSString, forKey: "category")
        // Don't encode message
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded == nil)
    }

    // MARK: - NSObject Inheritance Tests

    @Test func inheritsFromNSObject() {
        let message = XPCLogMessage(
            level: "debug",
            category: "test",
            message: "test"
        )

        #expect(message.isKind(of: NSObject.self))
    }

    // MARK: - Edge Cases

    @Test func emptyStrings() throws {
        let original = XPCLogMessage(
            level: "",
            category: "",
            message: ""
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded?.level == "")
        #expect(decoded?.category == "")
        #expect(decoded?.message == "")
    }

    @Test func longMessage() throws {
        let longText = String(repeating: "A", count: 10000)
        let original = XPCLogMessage(
            level: "debug",
            category: "test",
            message: longText
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded?.message == longText)
        #expect(decoded?.message.count == 10000)
    }

    @Test func specialCharactersInMessage() throws {
        let original = XPCLogMessage(
            level: "debug",
            category: "test",
            message: "Error: file \"test.txt\" not found\nPath: /usr/local/bin"
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded?.message == "Error: file \"test.txt\" not found\nPath: /usr/local/bin")
    }

    @Test func unicodeInMessage() throws {
        let original = XPCLogMessage(
            level: "info",
            category: "test",
            message: "Connected to server at /Users/test/folder"
        )

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        original.encode(with: archiver)
        let data = archiver.encodedData

        let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
        unarchiver.requiresSecureCoding = true
        let decoded = XPCLogMessage(coder: unarchiver)

        #expect(decoded?.message == original.message)
    }

    @Test func multipleMessagesPreserveIndividualTimestamps() async throws {
        let message1 = XPCLogMessage(level: "debug", category: "a", message: "first")

        // Small delay to ensure different timestamps without blocking Swift's cooperative pool.
        try await Task.sleep(for: .milliseconds(10))

        let message2 = XPCLogMessage(level: "debug", category: "b", message: "second")

        #expect(message1.timestamp != message2.timestamp)
        #expect(message1.timestamp < message2.timestamp)
    }
}
#endif
