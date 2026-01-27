// DSITypesTests.swift
// AfterTalk Tests
//
// Tests for DSI enum types: DSICommand and DSIError

import Testing
import Foundation
@testable import AFPProtocol

// MARK: - DSICommand Tests

@Suite("DSI Command Tests")
struct DSICommandTests {

    // MARK: - Raw Value Tests

    @Test("closeSession has raw value 1")
    func closeSessionRawValue() {
        #expect(DSICommand.closeSession.rawValue == 1)
    }

    @Test("command has raw value 2")
    func commandRawValue() {
        #expect(DSICommand.command.rawValue == 2)
    }

    @Test("getStatus has raw value 3")
    func getStatusRawValue() {
        #expect(DSICommand.getStatus.rawValue == 3)
    }

    @Test("openSession has raw value 4")
    func openSessionRawValue() {
        #expect(DSICommand.openSession.rawValue == 4)
    }

    @Test("tickle has raw value 5")
    func tickleRawValue() {
        #expect(DSICommand.tickle.rawValue == 5)
    }

    @Test("write has raw value 6")
    func writeRawValue() {
        #expect(DSICommand.write.rawValue == 6)
    }

    @Test("attention has raw value 8")
    func attentionRawValue() {
        #expect(DSICommand.attention.rawValue == 8)
    }

    // MARK: - All Raw Values Test

    @Test("All command raw values are correct")
    func allRawValues() {
        let expectedValues: [(DSICommand, UInt8)] = [
            (.closeSession, 1),
            (.command, 2),
            (.getStatus, 3),
            (.openSession, 4),
            (.tickle, 5),
            (.write, 6),
            (.attention, 8)
        ]

        for (command, expected) in expectedValues {
            #expect(command.rawValue == expected, "Expected \(command) to have raw value \(expected)")
        }
    }

    // MARK: - Description Tests

    @Test("closeSession description is CloseSession")
    func closeSessionDescription() {
        #expect(DSICommand.closeSession.description == "CloseSession")
    }

    @Test("command description is Command")
    func commandDescription() {
        #expect(DSICommand.command.description == "Command")
    }

    @Test("getStatus description is GetStatus")
    func getStatusDescription() {
        #expect(DSICommand.getStatus.description == "GetStatus")
    }

    @Test("openSession description is OpenSession")
    func openSessionDescription() {
        #expect(DSICommand.openSession.description == "OpenSession")
    }

    @Test("tickle description is Tickle")
    func tickleDescription() {
        #expect(DSICommand.tickle.description == "Tickle")
    }

    @Test("write description is Write")
    func writeDescription() {
        #expect(DSICommand.write.description == "Write")
    }

    @Test("attention description is Attention")
    func attentionDescription() {
        #expect(DSICommand.attention.description == "Attention")
    }

    // MARK: - All Descriptions Test

    @Test("All command descriptions are correct")
    func allDescriptions() {
        let expectedDescriptions: [(DSICommand, String)] = [
            (.closeSession, "CloseSession"),
            (.command, "Command"),
            (.getStatus, "GetStatus"),
            (.openSession, "OpenSession"),
            (.tickle, "Tickle"),
            (.write, "Write"),
            (.attention, "Attention")
        ]

        for (command, expected) in expectedDescriptions {
            #expect(command.description == expected, "Expected \(command) description to be \(expected)")
        }
    }

    // MARK: - Initialization from Raw Value Tests

    @Test("Initialize from valid raw values succeeds")
    func initFromValidRawValue() {
        #expect(DSICommand(rawValue: 1) == .closeSession)
        #expect(DSICommand(rawValue: 2) == .command)
        #expect(DSICommand(rawValue: 3) == .getStatus)
        #expect(DSICommand(rawValue: 4) == .openSession)
        #expect(DSICommand(rawValue: 5) == .tickle)
        #expect(DSICommand(rawValue: 6) == .write)
        #expect(DSICommand(rawValue: 8) == .attention)
    }

    @Test("Initialize from invalid raw value returns nil")
    func initFromInvalidRawValue() {
        #expect(DSICommand(rawValue: 0) == nil)
        #expect(DSICommand(rawValue: 7) == nil)  // Gap between write(6) and attention(8)
        #expect(DSICommand(rawValue: 9) == nil)
        #expect(DSICommand(rawValue: 255) == nil)
    }

    // MARK: - Sendable Conformance Test

    @Test("DSICommand is Sendable")
    func isSendable() {
        let command: DSICommand = .command
        // If this compiles, DSICommand conforms to Sendable
        let _: any Sendable = command
        #expect(true)  // Compilation success is the test
    }

    // MARK: - CustomStringConvertible Test

    @Test("String interpolation uses description")
    func stringInterpolation() {
        let command = DSICommand.openSession
        let result = "\(command)"
        #expect(result == "OpenSession")
    }
}

// MARK: - DSIError Tests

@Suite("DSI Error Tests")
struct DSIErrorTests {

    // MARK: - Error Description Tests

    @Test("notConnected error description")
    func notConnectedDescription() {
        let error = DSIError.notConnected
        #expect(error.errorDescription == "Not connected to server")
    }

    @Test("alreadyConnected error description")
    func alreadyConnectedDescription() {
        let error = DSIError.alreadyConnected
        #expect(error.errorDescription == "Already connected")
    }

    @Test("connectionCancelled error description")
    func connectionCancelledDescription() {
        let error = DSIError.connectionCancelled
        #expect(error.errorDescription == "Connection was cancelled")
    }

    @Test("connectionClosed error description")
    func connectionClosedDescription() {
        let error = DSIError.connectionClosed
        #expect(error.errorDescription == "Connection closed by server")
    }

    @Test("sessionClosed error description")
    func sessionClosedDescription() {
        let error = DSIError.sessionClosed
        #expect(error.errorDescription == "DSI session closed by server")
    }

    @Test("invalidHeader error description")
    func invalidHeaderDescription() {
        let error = DSIError.invalidHeader
        #expect(error.errorDescription == "Invalid DSI header")
    }

    @Test("unknownCommand error description includes command byte")
    func unknownCommandDescription() {
        let error = DSIError.unknownCommand(42)
        #expect(error.errorDescription == "Unknown DSI command: 42")
    }

    @Test("unknownCommand error description with various values")
    func unknownCommandDescriptionValues() {
        #expect(DSIError.unknownCommand(0).errorDescription == "Unknown DSI command: 0")
        #expect(DSIError.unknownCommand(7).errorDescription == "Unknown DSI command: 7")
        #expect(DSIError.unknownCommand(255).errorDescription == "Unknown DSI command: 255")
    }

    @Test("incompleteRead error description")
    func incompleteReadDescription() {
        let error = DSIError.incompleteRead
        #expect(error.errorDescription == "Incomplete data read from server")
    }

    @Test("timeout error description")
    func timeoutDescription() {
        let error = DSIError.timeout
        #expect(error.errorDescription == "Request timed out")
    }

    // MARK: - All Error Descriptions Test

    @Test("All error descriptions are non-nil")
    func allDescriptionsNonNil() {
        let errors: [DSIError] = [
            .notConnected,
            .alreadyConnected,
            .connectionCancelled,
            .connectionClosed,
            .sessionClosed,
            .invalidHeader,
            .unknownCommand(0),
            .incompleteRead,
            .timeout
        ]

        for error in errors {
            #expect(error.errorDescription != nil, "Error \(error) should have a description")
        }
    }

    // MARK: - Error Conformance Tests

    @Test("DSIError conforms to Error protocol")
    func conformsToError() {
        let error: any Error = DSIError.notConnected
        #expect(error is DSIError)
    }

    @Test("DSIError conforms to LocalizedError protocol")
    func conformsToLocalizedError() {
        let error: any LocalizedError = DSIError.notConnected
        #expect(error.errorDescription != nil)
    }

    @Test("localizedDescription returns error description")
    func localizedDescriptionWorks() {
        let error = DSIError.timeout
        // localizedDescription comes from LocalizedError.errorDescription
        #expect(error.localizedDescription == "Request timed out")
    }

    // MARK: - Associated Value Tests

    @Test("unknownCommand stores associated value correctly")
    func unknownCommandAssociatedValue() {
        if case .unknownCommand(let value) = DSIError.unknownCommand(123) {
            #expect(value == 123)
        } else {
            Issue.record("Failed to extract associated value")
        }
    }

    @Test("unknownCommand with boundary values")
    func unknownCommandBoundaryValues() {
        // Test minimum value
        if case .unknownCommand(let minValue) = DSIError.unknownCommand(0) {
            #expect(minValue == 0)
        } else {
            Issue.record("Failed to extract min value")
        }

        // Test maximum value
        if case .unknownCommand(let maxValue) = DSIError.unknownCommand(255) {
            #expect(maxValue == 255)
        } else {
            Issue.record("Failed to extract max value")
        }
    }

    // MARK: - Equality Tests

    @Test("Same error cases are equal")
    func sameErrorsAreEqual() {
        #expect(DSIError.notConnected == DSIError.notConnected)
        #expect(DSIError.alreadyConnected == DSIError.alreadyConnected)
        #expect(DSIError.connectionCancelled == DSIError.connectionCancelled)
        #expect(DSIError.connectionClosed == DSIError.connectionClosed)
        #expect(DSIError.sessionClosed == DSIError.sessionClosed)
        #expect(DSIError.invalidHeader == DSIError.invalidHeader)
        #expect(DSIError.incompleteRead == DSIError.incompleteRead)
        #expect(DSIError.timeout == DSIError.timeout)
    }

    @Test("unknownCommand with same value are equal")
    func unknownCommandSameValueEqual() {
        #expect(DSIError.unknownCommand(42) == DSIError.unknownCommand(42))
    }

    @Test("unknownCommand with different values are not equal")
    func unknownCommandDifferentValuesNotEqual() {
        #expect(DSIError.unknownCommand(1) != DSIError.unknownCommand(2))
    }

    @Test("Different error cases are not equal")
    func differentErrorsNotEqual() {
        #expect(DSIError.notConnected != DSIError.alreadyConnected)
        #expect(DSIError.timeout != DSIError.incompleteRead)
        #expect(DSIError.invalidHeader != DSIError.unknownCommand(0))
    }

    // MARK: - Pattern Matching Tests

    @Test("Pattern matching works for all cases")
    func patternMatching() {
        let errors: [DSIError] = [
            .notConnected,
            .alreadyConnected,
            .connectionCancelled,
            .connectionClosed,
            .sessionClosed,
            .invalidHeader,
            .unknownCommand(99),
            .incompleteRead,
            .timeout
        ]

        for error in errors {
            switch error {
            case .notConnected:
                #expect(error == .notConnected)
            case .alreadyConnected:
                #expect(error == .alreadyConnected)
            case .connectionCancelled:
                #expect(error == .connectionCancelled)
            case .connectionClosed:
                #expect(error == .connectionClosed)
            case .sessionClosed:
                #expect(error == .sessionClosed)
            case .invalidHeader:
                #expect(error == .invalidHeader)
            case .unknownCommand(let cmd):
                #expect(cmd == 99)
            case .incompleteRead:
                #expect(error == .incompleteRead)
            case .timeout:
                #expect(error == .timeout)
            }
        }
    }

    // MARK: - Throwing and Catching Tests

    @Test("Can throw and catch DSIError")
    func throwAndCatch() {
        func throwingFunction() throws {
            throw DSIError.timeout
        }

        do {
            try throwingFunction()
            Issue.record("Should have thrown")
        } catch let error as DSIError {
            #expect(error == .timeout)
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }

    @Test("Can catch unknownCommand with associated value")
    func catchUnknownCommand() {
        func throwingFunction() throws {
            throw DSIError.unknownCommand(77)
        }

        do {
            try throwingFunction()
            Issue.record("Should have thrown")
        } catch DSIError.unknownCommand(let cmd) {
            #expect(cmd == 77)
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }
}
