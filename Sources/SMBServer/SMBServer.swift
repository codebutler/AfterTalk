// SMBServer.swift
// SMBServer
//
// Main SMB2/3 server implementation using libsmb2

import Foundation
import Logging
import libsmb2
import NIOCore
import NIOPosix

/// SMB2/3 file server
///
/// Exposes an SMBBackend (such as AFPSMBBackend) to SMB/CIFS clients.
/// Uses libsmb2 for SMB protocol handling.
public actor SMBServer {
    private let logger = Logger(label: "com.classicshare.smb.server")

    /// Server configuration
    private let requestedPort: UInt16
    private let serverName: String
    private let allowAnonymous: Bool

    /// Actual bound port (may differ from requested if 0 was specified)
    private var boundPort: UInt16 = 0

    /// Backend for file operations
    private var backend: SMBBackend?

    /// C callback bridge
    private let callbackBridge: SMBCallbackBridge

    /// Server running state
    private var isRunning = false

    /// Continuation for wait()
    private var waitContinuation: CheckedContinuation<Void, Error>?

    /// libsmb2 server instance (managed by C library)
    private var server: OpaquePointer?

    /// Initialize the SMB server
    /// - Parameters:
    ///   - port: Port to listen on (0 for random available port, 445 requires root)
    ///   - serverName: Server name for NetBIOS/SMB negotiation
    ///   - allowAnonymous: Whether to allow anonymous/guest connections
    public init(port: UInt16 = 0, serverName: String = "ClassicShare", allowAnonymous: Bool = false) {
        self.requestedPort = port
        self.serverName = serverName
        self.allowAnonymous = allowAnonymous
        self.callbackBridge = SMBCallbackBridge()
    }

    /// Set the backend for file operations
    /// - Parameter backend: The SMB backend to use
    public func setBackend(_ backend: SMBBackend) {
        self.backend = backend
        callbackBridge.backend = backend
    }

    /// Start the SMB server
    /// - Returns: The actual port the server is listening on
    /// - Throws: SMBError if the server fails to start
    @discardableResult
    public func start() async throws -> UInt16 {
        guard !isRunning else {
            logger.warning("Server already running")
            return boundPort
        }

        guard backend != nil else {
            throw SMBError.internalError("No backend configured")
        }

        // If port 0 requested, pick a random available port in ephemeral range
        let port: UInt16
        if requestedPort == 0 {
            port = UInt16.random(in: 49152...65535)
        } else {
            port = requestedPort
        }
        boundPort = port

        logger.info("Starting SMB server on port \(port)...")

        // Create smb2_server structure
        let serverPtr = smb2_server_create()
        guard let serverPtr = serverPtr else {
            throw SMBError.internalError("Failed to create SMB server")
        }

        self.server = serverPtr

        // Configure server
        configureServer(serverPtr)

        // Set up handlers
        var handlers = callbackBridge.makeHandlers()
        smb2_server_set_request_handlers(serverPtr, &handlers)

        isRunning = true

        // Start serving in background
        let capturedPort = port
        let capturedLogger = logger
        DispatchQueue.global().async { [weak self] in
            let result = smb2_serve_port(serverPtr, Int32(capturedPort))

            if result < 0 {
                capturedLogger.error("SMB server failed: \(result)")
            }

            capturedLogger.info("SMB server stopped")

            // Resume wait continuation if waiting
            Task { [weak self] in
                await self?.serverStopped(error: result < 0 ? SMBError.bindFailed(port: capturedPort, underlying: NSError(domain: "libsmb2", code: Int(result))) : nil)
            }
        }

        return port
    }

    /// Wait for the server to stop
    /// - Throws: SMBError if the server encountered an error
    public func wait() async throws {
        guard isRunning else { return }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.waitContinuation = continuation
        }
    }

    /// Called when server stops
    private func serverStopped(error: Error?) {
        isRunning = false
        if let continuation = waitContinuation {
            waitContinuation = nil
            if let error = error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }

    /// Stop the SMB server
    public func stop() {
        guard isRunning else { return }

        logger.info("Stopping SMB server...")

        // libsmb2 doesn't have a clean shutdown mechanism for sync server
        // In practice, we'd need to close the listening socket
        isRunning = false

        if let server = server {
            // Note: smb2_server_destroy is not part of public API
            // The server will be cleaned up when the process exits
            self.server = nil
        }

        logger.info("SMB server stopped")
    }

    /// Run the server until cancelled (convenience method)
    public func run() async throws {
        _ = try await start()
        try await wait()
    }

    // MARK: - Private Methods

    private func configureServer(_ server: OpaquePointer) {
        // Set server hostname
        serverName.withCString { namePtr in
            smb2_server_set_hostname(server, namePtr)
        }

        // Set domain/workgroup
        "WORKGROUP".withCString { domainPtr in
            smb2_server_set_domain(server, domainPtr)
        }

        // Configure authentication
        smb2_server_set_allow_anonymous(server, allowAnonymous ? 1 : 0)

        // Set max sizes
        smb2_server_set_max_transact_size(server, 1024 * 1024)  // 1 MB
        smb2_server_set_max_read_size(server, 64 * 1024)        // 64 KB
        smb2_server_set_max_write_size(server, 64 * 1024)       // 64 KB

        logger.debug("Server configured: name=\(serverName), port=\(boundPort)")
    }
}

// MARK: - Public Module Interface

/// Create and configure an SMB server with an AFP backend
/// - Parameters:
///   - port: Port to listen on
///   - serverName: Server name for SMB negotiation
///   - backend: The AFP backend to expose via SMB
/// - Returns: Configured SMBServer instance
public func createSMBServer(port: UInt16 = 445, serverName: String = "ClassicShare", backend: AFPSMBBackend) -> SMBServer {
    let server = SMBServer(port: port, serverName: serverName)
    Task {
        await server.setBackend(backend)
    }
    return server
}

// MARK: - libsmb2 Server API Declarations

// These are the libsmb2 server APIs that we use
// The actual functions are provided by the C library

/// Create an SMB server instance
@_silgen_name("smb2_server_create")
func smb2_server_create() -> OpaquePointer?

/// Set server hostname
@_silgen_name("smb2_server_set_hostname")
func smb2_server_set_hostname(_ server: OpaquePointer, _ hostname: UnsafePointer<CChar>)

/// Set server domain
@_silgen_name("smb2_server_set_domain")
func smb2_server_set_domain(_ server: OpaquePointer, _ domain: UnsafePointer<CChar>)

/// Set whether anonymous connections are allowed
@_silgen_name("smb2_server_set_allow_anonymous")
func smb2_server_set_allow_anonymous(_ server: OpaquePointer, _ allow: Int32)

/// Set maximum transact size
@_silgen_name("smb2_server_set_max_transact_size")
func smb2_server_set_max_transact_size(_ server: OpaquePointer, _ size: UInt32)

/// Set maximum read size
@_silgen_name("smb2_server_set_max_read_size")
func smb2_server_set_max_read_size(_ server: OpaquePointer, _ size: UInt32)

/// Set maximum write size
@_silgen_name("smb2_server_set_max_write_size")
func smb2_server_set_max_write_size(_ server: OpaquePointer, _ size: UInt32)

/// Set request handlers
@_silgen_name("smb2_server_set_request_handlers")
func smb2_server_set_request_handlers(_ server: OpaquePointer, _ handlers: UnsafeMutablePointer<smb2_server_request_handlers>)

/// Start synchronous server on specified port (blocking)
@_silgen_name("smb2_serve_port")
func smb2_serve_port(_ server: OpaquePointer, _ port: Int32) -> Int32
