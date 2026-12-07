// SMBServer.swift
// SMBServer
//
// Main SMB2/3 server implementation - pure Swift

import Foundation
import Logging

/// SMB2/3 file server
///
/// Exposes an SMBBackend (such as AFPSMBBackend) to SMB/CIFS clients.
/// Uses SwiftNIO for network handling with custom SMB2 protocol implementation.
public actor SMBServer {
    private let logger: Logger

    /// Server configuration
    private let requestedPort: UInt16
    private let serverName: String
    private let host: String
    private let authConfiguration: SMBAuthConfiguration

    /// Internal TCP server
    private var tcpServer: SMBTCPServer?

    /// Backend for file operations
    private var backend: SMBBackend?

    /// Server running state
    public var isRunning: Bool {
        get async {
            return await tcpServer?.isRunning ?? false
        }
    }

    /// Actual bound port
    public var boundPort: UInt16? {
        get async {
            return await tcpServer?.boundPort
        }
    }

    /// Initialize the SMB server
    /// - Parameters:
    ///   - port: Port to listen on (0 for random available port, 445 requires root)
    ///   - serverName: Server name for NetBIOS/SMB negotiation
    ///   - host: Host address to bind to (default: localhost only)
    ///   - authConfiguration: Authentication policy (defaults to guest on loopback)
    public init(
        port: UInt16 = 0,
        serverName: String = "AfterTalk",
        host: String = "127.0.0.1",
        authConfiguration: SMBAuthConfiguration = .guest
    ) {
        self.requestedPort = port
        self.serverName = serverName
        self.host = host
        self.authConfiguration = authConfiguration
        self.logger = Logger(label: "com.codebutler.aftertalk.smb.server")
    }

    /// Set the backend for file operations
    /// - Parameter backend: The SMB backend to use
    public func setBackend(_ backend: SMBBackend) async {
        self.backend = backend
        if let server = tcpServer {
            await server.setBackend(backend)
        }
    }

    /// Start the SMB server
    /// - Returns: The actual port the server is listening on
    /// - Throws: SMBError if the server fails to start
    @discardableResult
    public func start() async throws -> UInt16 {
        let running = await isRunning
        guard !running else {
            logger.warning("Server already running")
            return await boundPort ?? 0
        }

        // Create TCP server
        let server = SMBTCPServer(
            host: host,
            port: requestedPort,
            serverName: serverName,
            authConfiguration: authConfiguration,
            logger: logger
        )
        self.tcpServer = server

        // Set backend if available
        if let backend = backend {
            await server.setBackend(backend)
        } else {
            // Use memory backend for testing if no backend configured
            let memoryBackend = MemoryBackend()
            await server.setBackend(memoryBackend)
            self.backend = memoryBackend
        }

        // Start the server
        let port = try await server.start()
        logger.info("SMB server started on \(host):\(port)")

        return port
    }

    /// Wait for the server to stop
    /// - Throws: SMBError if the server encountered an error
    public func wait() async throws {
        guard let server = tcpServer else { return }
        try await server.wait()
    }

    /// Stop the SMB server
    public func stop() async throws {
        guard let server = tcpServer else { return }
        logger.info("Stopping SMB server...")
        try await server.stop()
        logger.info("SMB server stopped")
    }

    /// Run the server until cancelled (convenience method)
    public func run() async throws {
        _ = try await start()
        try await wait()
    }
}

// MARK: - SMB Errors

/// Errors from SMB operations
public enum SMBError: Error {
    case internalError(String)
    case bindFailed(port: UInt16, underlying: Error?)
    case connectionFailed(String)
    case protocolError(String)
    case authenticationFailed
    case accessDenied
    case fileNotFound(String)
    case notSupported(String)
}

// MARK: - Public Module Interface

/// Create and configure an SMB server with an AFP backend
/// - Parameters:
///   - port: Port to listen on
///   - serverName: Server name for SMB negotiation
///   - backend: The backend to expose via SMB
///   - host: Host address to bind to
/// - Returns: Configured SMBServer instance
public func createSMBServer(
    port: UInt16 = 0,
    serverName: String = "AfterTalk",
    backend: SMBBackend,
    host: String = "127.0.0.1"
) async -> SMBServer {
    let server = SMBServer(port: port, serverName: serverName, host: host)
    await server.setBackend(backend)
    return server
}
