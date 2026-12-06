// SMBConnectionTests.swift
// Tests
//
// Unit tests for SMBConnection and SMBSessionManager

import Foundation
import Logging
import Testing
@testable import SMBServer

@Suite(.serialized) struct SMBConnectionStateTests {

    // MARK: - SMBConnectionState Tests

    @Test func initialState() {
        let state = SMBConnectionState.initial
        if case .initial = state {
            // Success
        } else {
            Issue.record("Expected .initial state")
        }
    }

    @Test func negotiatingState() {
        let state = SMBConnectionState.negotiating
        if case .negotiating = state {
            // Success
        } else {
            Issue.record("Expected .negotiating state")
        }
    }

    @Test func negotiatedState() {
        let state = SMBConnectionState.negotiated(dialect: .smb210)
        if case .negotiated(let dialect) = state {
            #expect(dialect == .smb210)
        } else {
            Issue.record("Expected .negotiated state")
        }
    }

    @Test func sessionSetupState() {
        let state = SMBConnectionState.sessionSetup
        if case .sessionSetup = state {
            // Success
        } else {
            Issue.record("Expected .sessionSetup state")
        }
    }

    @Test func authenticatedState() {
        let state = SMBConnectionState.authenticated
        if case .authenticated = state {
            // Success
        } else {
            Issue.record("Expected .authenticated state")
        }
    }

    @Test func disconnectedState() {
        let state = SMBConnectionState.disconnected
        if case .disconnected = state {
            // Success
        } else {
            Issue.record("Expected .disconnected state")
        }
    }

    @Test func negotiatedStateWithAllDialects() {
        // Test all dialects work with negotiated state
        let dialects: [SMB2Dialect] = [.smb202, .smb210, .smb300, .smb302, .smb311]
        for dialect in dialects {
            let state = SMBConnectionState.negotiated(dialect: dialect)
            if case .negotiated(let d) = state {
                #expect(d == dialect)
            } else {
                Issue.record("Expected .negotiated state for dialect \(dialect)")
            }
        }
    }
}

@Suite(.serialized) struct SMBConnectionTests {

    // MARK: - Initialization Tests

    @Test func initWithMinimalParameters() async {
        let serverGuid = UUID()
        let connection = SMBConnection(remoteAddress: "192.168.1.1", serverGuid: serverGuid)

        #expect(await connection.remoteAddress == "192.168.1.1")
        #expect(await connection.serverGuid == serverGuid)
        #expect(await connection.connectionId != UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
    }

    @Test func initSetsInitialState() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        let state = await connection.state
        if case .initial = state {
            // Success
        } else {
            Issue.record("Expected .initial state")
        }
    }

    @Test func initSetsNegotiatedDialectToNil() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        #expect(await connection.negotiatedDialect == nil)
    }

    @Test func initSetsDefaultMaxSizes() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        #expect(await connection.maxTransactSize == 65536)
        #expect(await connection.maxReadSize == 65536)
        #expect(await connection.maxWriteSize == 65536)
    }

    @Test func initSetsAAPLNegotiatedToFalse() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        #expect(await connection.aaplNegotiated == false)
        #expect(await connection.aaplServerCaps.isEmpty)
        #expect(await connection.aaplClientCaps.isEmpty)
    }

    @Test func connectionIdIsUnique() async {
        let serverGuid = UUID()
        let connection1 = SMBConnection(remoteAddress: "test1", serverGuid: serverGuid)
        let connection2 = SMBConnection(remoteAddress: "test2", serverGuid: serverGuid)

        let id1 = await connection1.connectionId
        let id2 = await connection2.connectionId
        #expect(id1 != id2)
    }

    // MARK: - State Management Tests

    @Test func beginNegotiation() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        await connection.beginNegotiation()

        let state = await connection.state
        if case .negotiating = state {
            // Success
        } else {
            Issue.record("Expected .negotiating state")
        }
    }

    @Test func completeNegotiation() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        await connection.completeNegotiation(dialect: .smb300)

        let state = await connection.state
        if case .negotiated(let dialect) = state {
            #expect(dialect == .smb300)
        } else {
            Issue.record("Expected .negotiated state")
        }
        #expect(await connection.negotiatedDialect == .smb300)
    }

    @Test func completeNegotiationWithDifferentDialects() async {
        let dialects: [SMB2Dialect] = [.smb202, .smb210, .smb300, .smb302, .smb311]

        for dialect in dialects {
            let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
            await connection.completeNegotiation(dialect: dialect)

            #expect(await connection.negotiatedDialect == dialect)
        }
    }

    @Test func beginSessionSetup() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        await connection.beginSessionSetup()

        let state = await connection.state
        if case .sessionSetup = state {
            // Success
        } else {
            Issue.record("Expected .sessionSetup state")
        }
    }

    @Test func markAuthenticated() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        await connection.markAuthenticated()

        let state = await connection.state
        if case .authenticated = state {
            // Success
        } else {
            Issue.record("Expected .authenticated state")
        }
    }

    @Test func disconnect() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        await connection.disconnect()

        let state = await connection.state
        if case .disconnected = state {
            // Success
        } else {
            Issue.record("Expected .disconnected state")
        }
    }

    @Test func fullStateTransitionFlow() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        // Initial -> Negotiating
        await connection.beginNegotiation()
        if case .negotiating = await connection.state {} else {
            Issue.record("Expected .negotiating")
        }

        // Negotiating -> Negotiated
        await connection.completeNegotiation(dialect: .smb210)
        if case .negotiated(let d) = await connection.state {
            #expect(d == .smb210)
        } else {
            Issue.record("Expected .negotiated")
        }

        // Negotiated -> SessionSetup
        await connection.beginSessionSetup()
        if case .sessionSetup = await connection.state {} else {
            Issue.record("Expected .sessionSetup")
        }

        // SessionSetup -> Authenticated
        await connection.markAuthenticated()
        if case .authenticated = await connection.state {} else {
            Issue.record("Expected .authenticated")
        }

        // Authenticated -> Disconnected
        await connection.disconnect()
        if case .disconnected = await connection.state {} else {
            Issue.record("Expected .disconnected")
        }
    }

    // MARK: - AAPL Extension Tests

    @Test func setAAPLNegotiated() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        let serverCaps: AAPLServerCaps = [.supportsReadDirAttr, .unixBased]
        let clientCaps: AAPLServerCaps = [.supportsReadDirAttr]

        await connection.setAAPLNegotiated(serverCaps: serverCaps, clientCaps: clientCaps)

        #expect(await connection.aaplNegotiated == true)
        #expect(await connection.aaplServerCaps == serverCaps)
        #expect(await connection.aaplClientCaps == clientCaps)
    }

    @Test func supportsReadDirAttrWhenAAPLNegotiatedWithCapability() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        await connection.setAAPLNegotiated(
            serverCaps: [],
            clientCaps: [.supportsReadDirAttr]
        )

        #expect(await connection.supportsReadDirAttr == true)
    }

    @Test func supportsReadDirAttrFalseWhenNotNegotiated() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        #expect(await connection.supportsReadDirAttr == false)
    }

    @Test func supportsReadDirAttrFalseWhenClientLacksCapability() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        await connection.setAAPLNegotiated(
            serverCaps: [.supportsReadDirAttr],
            clientCaps: []  // Client doesn't have the capability
        )

        #expect(await connection.supportsReadDirAttr == false)
    }

    @Test func aaplServerCapsAllValues() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        let allCaps: AAPLServerCaps = [
            .supportsReadDirAttr,
            .supportsOSXCopyfile,
            .unixBased,
            .supportsNFSACE
        ]

        await connection.setAAPLNegotiated(serverCaps: allCaps, clientCaps: allCaps)

        let caps = await connection.aaplServerCaps
        #expect(caps.contains(.supportsReadDirAttr))
        #expect(caps.contains(.supportsOSXCopyfile))
        #expect(caps.contains(.unixBased))
        #expect(caps.contains(.supportsNFSACE))
    }

    // MARK: - Session Management Tests

    @Test func createSession() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        let session = await connection.createSession()

        let sid = await session.sessionId
        #expect(sid != 0)
        #expect(sid != UInt64.max)
        #expect(await session.flags == .isGuest)
    }

    @Test func createSessionWithCustomFlags() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        let session = await connection.createSession(flags: [.isNull])

        #expect(await session.flags == .isNull)
    }

    @Test func createMultipleSessions() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        let session1 = await connection.createSession()
        let session2 = await connection.createSession()
        let session3 = await connection.createSession()

        let id1 = await session1.sessionId
        let id2 = await session2.sessionId
        let id3 = await session3.sessionId
        let ids: Set<UInt64> = [id1, id2, id3]
        #expect(ids.count == 3)
        #expect(!ids.contains(0))
    }

    @Test func getSession() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        let retrieved = await connection.getSession(sessionId)
        #expect(retrieved != nil)
        #expect(await retrieved?.sessionId == sessionId)
    }

    @Test func getSessionReturnsNilForNonexistent() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        let retrieved = await connection.getSession(999)
        #expect(retrieved == nil)
    }

    @Test func removeSession() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        let session = await connection.createSession()
        let sessionId = await session.sessionId

        let removed = await connection.removeSession(sessionId)
        #expect(removed != nil)
        #expect(await removed?.sessionId == sessionId)

        // Should not be found anymore
        let retrieved = await connection.getSession(sessionId)
        #expect(retrieved == nil)
    }

    @Test func removeSessionReturnsNilForNonexistent() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        let removed = await connection.removeSession(999)
        #expect(removed == nil)
    }

    @Test func allSessions() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        _ = await connection.createSession()
        _ = await connection.createSession()
        _ = await connection.createSession()

        let sessions = await connection.allSessions()
        #expect(sessions.count == 3)
    }

    @Test func allSessionsReturnsEmptyWhenNone() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        let sessions = await connection.allSessions()
        #expect(sessions.isEmpty)
    }

    // MARK: - Message ID Management Tests

    @Test func validateMessageIdAcceptsZero() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        let valid = await connection.validateMessageId(0)
        #expect(valid == true)
    }

    @Test func validateMessageIdAcceptsSequential() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        #expect(await connection.validateMessageId(0) == true)
        #expect(await connection.validateMessageId(1) == true)
        #expect(await connection.validateMessageId(2) == true)
    }

    @Test func validateMessageIdAcceptsSkippedIds() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        #expect(await connection.validateMessageId(0) == true)
        #expect(await connection.validateMessageId(5) == true)  // Skip ahead
        #expect(await connection.validateMessageId(10) == true)  // Skip more
    }

    @Test func validateMessageIdRejectsDuplicates() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        #expect(await connection.validateMessageId(0) == true)
        #expect(await connection.validateMessageId(0) == false)  // Duplicate
    }

    @Test func validateMessageIdRejectsOldIds() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        #expect(await connection.validateMessageId(5) == true)
        #expect(await connection.validateMessageId(3) == false)  // Old ID
    }

    @Test func getNextMessageId() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        #expect(await connection.getNextMessageId() == 0)

        _ = await connection.validateMessageId(0)
        #expect(await connection.getNextMessageId() == 1)

        _ = await connection.validateMessageId(5)
        #expect(await connection.getNextMessageId() == 6)
    }

    // MARK: - Credit Management Tests

    @Test func grantCredits() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        await connection.grantCredits(5)

        // creditsToGrant should return up to 8
        let credits = await connection.creditsToGrant()
        #expect(credits == 5)
    }

    @Test func creditsToGrantMinimumOne() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        await connection.grantCredits(0)

        let credits = await connection.creditsToGrant()
        #expect(credits == 1)  // Should grant at least 1
    }

    @Test func creditsToGrantMaximumEight() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        await connection.grantCredits(100)

        let credits = await connection.creditsToGrant()
        #expect(credits == 8)  // Should cap at 8
    }

    @Test func creditsToGrantDefaultValue() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())
        // Default creditsGranted is 1
        let credits = await connection.creditsToGrant()
        #expect(credits == 1)
    }

    @Test func creditsToGrantVariousValues() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        // Test boundary values
        await connection.grantCredits(1)
        #expect(await connection.creditsToGrant() == 1)

        await connection.grantCredits(8)
        #expect(await connection.creditsToGrant() == 8)

        await connection.grantCredits(4)
        #expect(await connection.creditsToGrant() == 4)
    }
}

@Suite(.serialized) struct SMBSessionManagerTests {

    // MARK: - Initialization Tests

    @Test func initWithDefaults() async {
        let manager = SMBSessionManager()

        #expect(await manager.serverName == "AfterTalk")
        #expect(await manager.serverGuid != UUID(uuidString: "00000000-0000-0000-0000-000000000000"))
    }

    @Test func initWithCustomServerName() async {
        let manager = SMBSessionManager(serverName: "CustomServer")
        #expect(await manager.serverName == "CustomServer")
    }

    @Test func serverGuidIsUnique() async {
        let manager1 = SMBSessionManager()
        let manager2 = SMBSessionManager()

        let guid1 = await manager1.serverGuid
        let guid2 = await manager2.serverGuid
        #expect(guid1 != guid2)
    }

    // MARK: - Connection Management Tests

    @Test func createConnection() async {
        let manager = SMBSessionManager()
        let connection = await manager.createConnection(remoteAddress: "192.168.1.100")

        #expect(await connection.remoteAddress == "192.168.1.100")
        let connectionGuid = await connection.serverGuid
        let managerGuid = await manager.serverGuid
        #expect(connectionGuid == managerGuid)
    }

    @Test func createMultipleConnections() async {
        let manager = SMBSessionManager()

        let conn1 = await manager.createConnection(remoteAddress: "192.168.1.1")
        let conn2 = await manager.createConnection(remoteAddress: "192.168.1.2")
        let conn3 = await manager.createConnection(remoteAddress: "192.168.1.3")

        let id1 = await conn1.connectionId
        let id2 = await conn2.connectionId
        let id3 = await conn3.connectionId

        #expect(id1 != id2)
        #expect(id2 != id3)
        #expect(id1 != id3)
    }

    @Test func getConnection() async {
        let manager = SMBSessionManager()
        let connection = await manager.createConnection(remoteAddress: "test")
        let connectionId = await connection.connectionId

        let retrieved = await manager.getConnection(connectionId)
        #expect(retrieved != nil)
        #expect(await retrieved?.connectionId == connectionId)
    }

    @Test func getConnectionReturnsNilForNonexistent() async {
        let manager = SMBSessionManager()
        let retrieved = await manager.getConnection(UUID())
        #expect(retrieved == nil)
    }

    @Test func removeConnection() async {
        let manager = SMBSessionManager()
        let connection = await manager.createConnection(remoteAddress: "test")
        let connectionId = await connection.connectionId

        await manager.removeConnection(connectionId)

        // Should not be found anymore
        let retrieved = await manager.getConnection(connectionId)
        #expect(retrieved == nil)
    }

    @Test func removeConnectionSetsDisconnectedState() async throws {
        let manager = SMBSessionManager()
        let connection = await manager.createConnection(remoteAddress: "test")
        let connectionId = await connection.connectionId

        await manager.removeConnection(connectionId)

        // Give the Task a moment to execute
        try await Task.sleep(for: .milliseconds(50))

        let state = await connection.state
        if case .disconnected = state {
            // Success
        } else {
            Issue.record("Expected .disconnected state after removal")
        }
    }

    @Test func removeNonexistentConnectionDoesNothing() async {
        let manager = SMBSessionManager()
        // Should not throw or crash
        await manager.removeConnection(UUID())
        #expect(await manager.connectionCount == 0)
    }

    @Test func allConnections() async {
        let manager = SMBSessionManager()

        _ = await manager.createConnection(remoteAddress: "192.168.1.1")
        _ = await manager.createConnection(remoteAddress: "192.168.1.2")
        _ = await manager.createConnection(remoteAddress: "192.168.1.3")

        let connections = await manager.allConnections()
        #expect(connections.count == 3)
    }

    @Test func allConnectionsReturnsEmptyWhenNone() async {
        let manager = SMBSessionManager()
        let connections = await manager.allConnections()
        #expect(connections.isEmpty)
    }

    @Test func connectionCount() async {
        let manager = SMBSessionManager()

        #expect(await manager.connectionCount == 0)

        _ = await manager.createConnection(remoteAddress: "test1")
        #expect(await manager.connectionCount == 1)

        _ = await manager.createConnection(remoteAddress: "test2")
        #expect(await manager.connectionCount == 2)
    }

    @Test func connectionCountAfterRemoval() async {
        let manager = SMBSessionManager()

        let conn1 = await manager.createConnection(remoteAddress: "test1")
        _ = await manager.createConnection(remoteAddress: "test2")
        #expect(await manager.connectionCount == 2)

        await manager.removeConnection(await conn1.connectionId)
        #expect(await manager.connectionCount == 1)
    }

    @Test func connectionsShareServerGuid() async {
        let manager = SMBSessionManager()

        let conn1 = await manager.createConnection(remoteAddress: "test1")
        let conn2 = await manager.createConnection(remoteAddress: "test2")

        let guid1 = await conn1.serverGuid
        let guid2 = await conn2.serverGuid
        let managerGuid = await manager.serverGuid

        #expect(guid1 == managerGuid)
        #expect(guid2 == managerGuid)
    }
}

// MARK: - Additional Coverage Tests for SMBConnection

@Suite(.serialized) struct SMBConnectionCoverageTests {

    /// Test that creating a connection with a custom logger works correctly
    /// This covers the optional logger parameter path in SMBConnection.init
    @Test func initWithCustomLogger() async {
        let serverGuid = UUID()
        var logger = Logging.Logger(label: "test.smb.connection")
        logger.logLevel = .debug

        let connection = SMBConnection(
            remoteAddress: "192.168.1.100",
            serverGuid: serverGuid,
            logger: logger
        )

        #expect(await connection.remoteAddress == "192.168.1.100")
        #expect(await connection.serverGuid == serverGuid)
    }

    /// Test SMBSessionManager with a custom logger
    /// This covers the optional logger parameter path in SMBSessionManager.init
    @Test func sessionManagerWithCustomLogger() async {
        var logger = Logging.Logger(label: "test.smb.sessions")
        logger.logLevel = .debug

        let manager = SMBSessionManager(serverName: "TestServer", logger: logger)

        #expect(await manager.serverName == "TestServer")
    }

    /// Test that removeConnection handles already-removed connection correctly
    /// This ensures the if-let path in removeConnection is covered when connection doesn't exist
    @Test func removeConnectionTwice() async throws {
        let manager = SMBSessionManager()
        let connection = await manager.createConnection(remoteAddress: "test")
        let connectionId = await connection.connectionId

        // First removal
        await manager.removeConnection(connectionId)

        // Wait for disconnect task to complete
        try await Task.sleep(for: .milliseconds(50))

        // Second removal should do nothing (connection already removed)
        await manager.removeConnection(connectionId)

        // Connection count should still be 0
        #expect(await manager.connectionCount == 0)
    }
}

// MARK: - Additional Edge Case Tests for Full Coverage

@Suite(.serialized) struct SMBConnectionFullCoverageTests {

    /// Test validateMessageId returns false for message ID less than expected
    /// This specifically tests the else branch (line 165)
    @Test func validateMessageIdReturnsFlaseForPastIds() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        // First validate message 10
        _ = await connection.validateMessageId(10)
        // Now 11 should be valid
        #expect(await connection.validateMessageId(11) == true)
        // But 5 should be invalid (already past)
        #expect(await connection.validateMessageId(5) == false)
        // And 10 should also be invalid (already used)
        #expect(await connection.validateMessageId(10) == false)
    }

    /// Test that removeSession logs appropriately even for non-existent sessions
    @Test func removeSessionNonExistentLogsDebug() async {
        let connection = SMBConnection(remoteAddress: "test-remove", serverGuid: UUID())

        // Removing non-existent session should return nil
        let result = await connection.removeSession(999999)
        #expect(result == nil)

        // Removing session 0 should also return nil
        let result2 = await connection.removeSession(0)
        #expect(result2 == nil)
    }

    /// Test supportsReadDirAttr when AAPL is negotiated but client doesn't support it
    @Test func supportsReadDirAttrFalseWhenClientDoesntSupport() async {
        let connection = SMBConnection(remoteAddress: "test", serverGuid: UUID())

        // Negotiate AAPL with server having the capability but client not having it
        await connection.setAAPLNegotiated(
            serverCaps: [.supportsReadDirAttr, .unixBased],
            clientCaps: [.unixBased]  // Client has unixBased but NOT supportsReadDirAttr
        )

        #expect(await connection.aaplNegotiated == true)
        #expect(await connection.supportsReadDirAttr == false)
    }
}

@Suite(.serialized) struct AAPLServerCapsTests {

    @Test func emptyCapabilities() {
        let caps = AAPLServerCaps()
        #expect(caps.isEmpty)
        #expect(caps.rawValue == 0)
    }

    @Test func singleCapability() {
        let caps: AAPLServerCaps = [.supportsReadDirAttr]
        #expect(caps.contains(.supportsReadDirAttr))
        #expect(!caps.contains(.unixBased))
        #expect(caps.rawValue == 1)
    }

    @Test func multipleCapabilities() {
        let caps: AAPLServerCaps = [.supportsReadDirAttr, .unixBased]
        #expect(caps.contains(.supportsReadDirAttr))
        #expect(caps.contains(.unixBased))
        #expect(!caps.contains(.supportsOSXCopyfile))
    }

    @Test func allCapabilities() {
        let caps: AAPLServerCaps = [
            .supportsReadDirAttr,
            .supportsOSXCopyfile,
            .unixBased,
            .supportsNFSACE
        ]
        #expect(caps.rawValue == 15)  // 1 + 2 + 4 + 8
    }

    @Test func rawValues() {
        #expect(AAPLServerCaps.supportsReadDirAttr.rawValue == 1)
        #expect(AAPLServerCaps.supportsOSXCopyfile.rawValue == 2)
        #expect(AAPLServerCaps.unixBased.rawValue == 4)
        #expect(AAPLServerCaps.supportsNFSACE.rawValue == 8)
    }
}
