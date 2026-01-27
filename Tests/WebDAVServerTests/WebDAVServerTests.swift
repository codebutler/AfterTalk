// WebDAVServerTests.swift
// Tests
//
// Unit tests for WebDAV server configuration and error types

import Foundation
import Testing
@testable import WebDAVServer

// MARK: - WebDAVServerConfig Tests

@Suite(.serialized) struct WebDAVServerConfigTests {

    @Test func defaultConfig() {
        let config = WebDAVServerConfig()

        #expect(config.port == 8080)
        #expect(config.host == "0.0.0.0")
    }

    @Test func customConfig() {
        let config = WebDAVServerConfig(port: 9000, host: "127.0.0.1")

        #expect(config.port == 9000)
        #expect(config.host == "127.0.0.1")
    }

    @Test func configWithCustomPort() {
        let config = WebDAVServerConfig(port: 443)

        #expect(config.port == 443)
        #expect(config.host == "0.0.0.0")  // Default host
    }

    @Test func configWithCustomHost() {
        let config = WebDAVServerConfig(port: 8080, host: "localhost")

        #expect(config.port == 8080)
        #expect(config.host == "localhost")
    }

    @Test func configPortRange() {
        // Test boundary ports
        let lowConfig = WebDAVServerConfig(port: 1)
        #expect(lowConfig.port == 1)

        let highConfig = WebDAVServerConfig(port: 65535)
        #expect(highConfig.port == 65535)
    }

    @Test func configWithIPv6Host() {
        let config = WebDAVServerConfig(port: 8080, host: "::1")

        #expect(config.host == "::1")
    }

    @Test func configMutability() {
        var config = WebDAVServerConfig()

        config.port = 3000
        config.host = "192.168.1.100"

        #expect(config.port == 3000)
        #expect(config.host == "192.168.1.100")
    }
}

// MARK: - WebDAVError Tests

@Suite(.serialized) struct WebDAVErrorTests {

    @Test func errorCases() {
        // Just verify all error cases can be created
        let errors: [WebDAVError] = [
            .noBackend,
            .notFound,
            .methodNotAllowed,
            .conflict,
            .preconditionFailed,
            .insufficientStorage,
            .locked,
            .badRequest,
            .forbidden,
            .unauthorized,
            .internalError("test message")
        ]

        #expect(errors.count == 11)
    }

    @Test func internalErrorWithMessage() {
        let error = WebDAVError.internalError("Something went wrong")

        if case .internalError(let message) = error {
            #expect(message == "Something went wrong")
        } else {
            Issue.record("Expected internalError case")
        }
    }

    @Test func internalErrorWithEmptyMessage() {
        let error = WebDAVError.internalError("")

        if case .internalError(let message) = error {
            #expect(message.isEmpty)
        } else {
            Issue.record("Expected internalError case")
        }
    }

    @Test func internalErrorWithLongMessage() {
        let longMessage = String(repeating: "error ", count: 1000)
        let error = WebDAVError.internalError(longMessage)

        if case .internalError(let message) = error {
            #expect(message == longMessage)
        } else {
            Issue.record("Expected internalError case")
        }
    }

    @Test func errorEquality() {
        // WebDAVError doesn't conform to Equatable, but we can verify pattern matching
        let error1 = WebDAVError.notFound
        let error2 = WebDAVError.notFound

        // Both should match the same pattern
        if case .notFound = error1, case .notFound = error2 {
            #expect(true)
        } else {
            Issue.record("Errors should match")
        }
    }

    @Test func errorIsError() {
        // Verify WebDAVError conforms to Error protocol
        let error: Error = WebDAVError.notFound
        #expect(error is WebDAVError)
    }
}

// MARK: - WebDAVServer Basic Tests

@Suite(.serialized) struct WebDAVServerBasicTests {

    @Test func serverCreationWithDefaultConfig() async {
        let server = WebDAVServer()

        // Server should be created successfully
        // We can't easily test internal state, but creation should not throw
        #expect(true)
    }

    @Test func serverCreationWithCustomConfig() async {
        let config = WebDAVServerConfig(port: 9999, host: "127.0.0.1")
        let server = WebDAVServer(config: config)

        // Server should be created with custom config
        #expect(true)
    }
}

@Suite(.serialized) struct WebDAVServerConfigSendabilityTests {

    @Test func configIsSendable() async {
        let config = WebDAVServerConfig(port: 8080, host: "localhost")

        // Pass config across async boundary
        let result = await Task {
            return config.port
        }.value

        #expect(result == 8080)
    }

    @Test func configCanBeMutatedAndCopied() {
        var config1 = WebDAVServerConfig(port: 8080, host: "localhost")
        let config2 = config1

        config1.port = 9000

        // config2 should not be affected (value type)
        #expect(config1.port == 9000)
        #expect(config2.port == 8080)
    }
}

// MARK: - WebDAVError Extended Tests

@Suite(.serialized) struct WebDAVErrorExtendedTests {

    @Test func errorIsEquatableByPattern() {
        // While WebDAVError is not Equatable, we can pattern match
        let errors: [(WebDAVError, WebDAVError, Bool)] = [
            (.noBackend, .noBackend, true),
            (.notFound, .notFound, true),
            (.methodNotAllowed, .methodNotAllowed, true),
            (.conflict, .conflict, true),
            (.preconditionFailed, .preconditionFailed, true),
            (.insufficientStorage, .insufficientStorage, true),
            (.locked, .locked, true),
            (.badRequest, .badRequest, true),
            (.forbidden, .forbidden, true),
            (.unauthorized, .unauthorized, true),
            (.notFound, .conflict, false),
        ]

        for (error1, error2, shouldMatch) in errors {
            let matches = errorMatches(error1, error2)
            #expect(matches == shouldMatch, "Mismatch for \(error1) vs \(error2)")
        }
    }

    @Test func internalErrorMessagesAreDifferent() {
        let error1 = WebDAVError.internalError("error 1")
        let error2 = WebDAVError.internalError("error 2")

        if case .internalError(let msg1) = error1,
           case .internalError(let msg2) = error2 {
            #expect(msg1 != msg2)
        }
    }

    @Test func errorConformsToErrorProtocol() {
        let errors: [Error] = [
            WebDAVError.noBackend,
            WebDAVError.notFound,
            WebDAVError.internalError("test")
        ]

        for error in errors {
            #expect(error is WebDAVError)
        }
    }

    private func errorMatches(_ e1: WebDAVError, _ e2: WebDAVError) -> Bool {
        switch (e1, e2) {
        case (.noBackend, .noBackend): return true
        case (.notFound, .notFound): return true
        case (.methodNotAllowed, .methodNotAllowed): return true
        case (.conflict, .conflict): return true
        case (.preconditionFailed, .preconditionFailed): return true
        case (.insufficientStorage, .insufficientStorage): return true
        case (.locked, .locked): return true
        case (.badRequest, .badRequest): return true
        case (.forbidden, .forbidden): return true
        case (.unauthorized, .unauthorized): return true
        case (.internalError, .internalError): return true
        default: return false
        }
    }
}
