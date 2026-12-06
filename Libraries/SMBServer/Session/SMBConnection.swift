// SMBConnection.swift
// SMBServer
//
// Manages a single SMB2 TCP connection and its state

import Foundation
import Logging

/// Connection state during negotiation
public enum SMBConnectionState: Sendable {
    case initial
    case negotiating
    case negotiated(dialect: SMB2Dialect)
    case sessionSetup
    case authenticated
    case disconnected
}

/// Manages a single SMB2 TCP connection
public actor SMBConnection {
    /// Unique connection identifier
    public let connectionId: UUID

    /// Current connection state
    public private(set) var state: SMBConnectionState = .initial

    /// Negotiated dialect
    public private(set) var negotiatedDialect: SMB2Dialect?

    /// Server GUID
    public let serverGuid: UUID

    /// Maximum active sessions permitted per connection
    public static let maxSessionsPerConnection: Int = 64

    /// Sessions on this connection
    private var sessions: [UInt64: SMBSession] = [:]

    /// Negotiated security mode (for FSCTL_VALIDATE_NEGOTIATE_INFO)
    public private(set) var negotiatedSecurityMode: SMB2SecurityMode = []

    /// Negotiated server capabilities (for FSCTL_VALIDATE_NEGOTIATE_INFO)
    public private(set) var negotiatedCapabilities: SMB2Capabilities = []

    /// Next message ID expected
    private var nextMessageId: UInt64 = 0

    /// Maximum transaction size
    public let maxTransactSize: UInt32 = 65536

    /// Maximum read size
    public let maxReadSize: UInt32 = 65536

    /// Maximum write size
    public let maxWriteSize: UInt32 = 65536

    /// Credits granted to client
    private var creditsGranted: UInt16 = 1

    /// Logger
    private let logger: Logger

    // MARK: - AAPL Extension State

    /// Whether AAPL extension has been negotiated
    public private(set) var aaplNegotiated: Bool = false

    /// Server capabilities negotiated via AAPL
    public private(set) var aaplServerCaps: AAPLServerCaps = []

    /// Client capabilities from AAPL negotiation
    public private(set) var aaplClientCaps: AAPLServerCaps = []

    /// Remote address (for logging)
    public let remoteAddress: String

    public init(remoteAddress: String, serverGuid: UUID, logger: Logger? = nil) {
        self.connectionId = UUID()
        self.remoteAddress = remoteAddress
        self.serverGuid = serverGuid
        self.logger = logger ?? Logger(label: "com.codebutler.aftertalk.smb.connection")
    }

    // MARK: - State Management

    /// Transition to negotiating state
    public func beginNegotiation() {
        state = .negotiating
    }

    /// Complete negotiation with a dialect, security mode, and capabilities
    public func completeNegotiation(
        dialect: SMB2Dialect,
        securityMode: SMB2SecurityMode = [],
        capabilities: SMB2Capabilities = []
    ) {
        negotiatedDialect = dialect
        negotiatedSecurityMode = securityMode
        negotiatedCapabilities = capabilities
        state = .negotiated(dialect: dialect)
        logger.info("Negotiated SMB2 dialect: \(dialect)")
    }

    /// Begin session setup
    public func beginSessionSetup() {
        state = .sessionSetup
    }

    /// Mark as authenticated
    public func markAuthenticated() {
        state = .authenticated
    }

    /// Mark as disconnected
    public func disconnect() {
        state = .disconnected
        logger.info("Connection disconnected: \(remoteAddress)")
    }

    // MARK: - AAPL Extension

    /// Set AAPL extension as negotiated with given capabilities
    public func setAAPLNegotiated(
        serverCaps: AAPLServerCaps,
        clientCaps: AAPLServerCaps
    ) {
        aaplNegotiated = true
        aaplServerCaps = serverCaps
        aaplClientCaps = clientCaps
        logger.info("AAPL negotiated: server=\(serverCaps.rawValue), client=\(clientCaps.rawValue)")
    }

    /// Check if client supports AAPL ReadDirAttr (inline metadata in enumerate)
    public var supportsReadDirAttr: Bool {
        aaplNegotiated && aaplClientCaps.contains(.supportsReadDirAttr)
    }

    // MARK: - Session Management

    /// Create a new session with a cryptographically random 64-bit session ID
    public func createSession(
        flags: SMB2SessionFlags = .isGuest,
        state: SMBSessionState = .valid,
        pendingChallenge: Data? = nil
    ) -> SMBSession {
        // Evict oldest expired/inProgress session if at capacity
        if sessions.count >= Self.maxSessionsPerConnection {
            if let victimKey = sessions.keys.first {
                sessions.removeValue(forKey: victimKey)
            }
        }

        var sessionId: UInt64
        repeat {
            sessionId = NTLMAuth.generateSessionId()
        } while sessions[sessionId] != nil

        let session = SMBSession(
            sessionId: sessionId,
            flags: flags,
            state: state,
            pendingChallenge: pendingChallenge
        )
        sessions[sessionId] = session
        logger.debug("Created session \(sessionId) for \(remoteAddress)")
        return session
    }

    /// Remove and return all sessions (used during connection teardown)
    public func removeAllSessions() -> [SMBSession] {
        let all = Array(sessions.values)
        sessions.removeAll()
        return all
    }

    /// Get a session by ID
    public func getSession(_ sessionId: UInt64) -> SMBSession? {
        return sessions[sessionId]
    }

    /// Remove a session
    public func removeSession(_ sessionId: UInt64) -> SMBSession? {
        logger.debug("Removing session \(sessionId)")
        return sessions.removeValue(forKey: sessionId)
    }

    /// Get all sessions
    public func allSessions() -> [SMBSession] {
        return Array(sessions.values)
    }

    // MARK: - Message ID Management

    /// Check if a message ID is valid and update expected ID
    public func validateMessageId(_ messageId: UInt64) -> Bool {
        // For simplicity, we accept any message ID >= next expected
        // A real implementation would track a window of valid IDs
        if messageId >= nextMessageId {
            nextMessageId = messageId + 1
            return true
        }
        return false
    }

    /// Get the next expected message ID
    public func getNextMessageId() -> UInt64 {
        return nextMessageId
    }

    // MARK: - Credit Management

    /// Grant credits to the client
    public func grantCredits(_ count: UInt16) {
        creditsGranted = count
    }

    /// Get number of credits to grant in response
    public func creditsToGrant() -> UInt16 {
        // Simple credit strategy: grant at least 1, up to 8
        return max(1, min(creditsGranted, 8))
    }
}

/// Global session manager for the SMB server
public actor SMBSessionManager {
    /// Active connections by ID
    private var connections: [UUID: SMBConnection] = [:]

    /// Server GUID (shared across all connections)
    public let serverGuid: UUID

    /// Server name
    public let serverName: String

    /// Logger
    private let logger: Logger

    public init(serverName: String = "AfterTalk", logger: Logger? = nil) {
        self.serverGuid = UUID()
        self.serverName = serverName
        self.logger = logger ?? Logger(label: "com.codebutler.aftertalk.smb.sessions")
    }

    /// Create a new connection
    public func createConnection(remoteAddress: String) -> SMBConnection {
        let connection = SMBConnection(
            remoteAddress: remoteAddress,
            serverGuid: serverGuid,
            logger: logger
        )
        connections[connection.connectionId] = connection
        logger.info("New connection from \(remoteAddress)")
        return connection
    }

    /// Get a connection by ID
    public func getConnection(_ connectionId: UUID) -> SMBConnection? {
        return connections[connectionId]
    }

    /// Remove a connection and mark it disconnected
    @discardableResult
    public func removeConnection(_ connectionId: UUID) async -> SMBConnection? {
        guard let connection = connections.removeValue(forKey: connectionId) else {
            return nil
        }
        await connection.disconnect()
        return connection
    }

    /// Get all connections
    public func allConnections() -> [SMBConnection] {
        return Array(connections.values)
    }

    /// Number of active connections
    public var connectionCount: Int {
        return connections.count
    }
}
