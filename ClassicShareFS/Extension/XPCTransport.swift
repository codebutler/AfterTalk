// XPCTransport.swift
// ClassicShareFS
//
// AFPTransport implementation that forwards all calls via XPC to ClassicShareHelper
// The XPC service is embedded in the main app bundle and auto-launches when needed

import Foundation
import AFPProtocol
import Shared
import Logging

private let logger = Logger(label: "com.classicshare.fs.XPCTransport")

/// Parse an error message for AFP error codes
/// Returns an AFPError if the message matches "AFP error -XXXX: ..."
private func parseAFPErrorFromString(_ message: String) -> AFPError? {
    // Match pattern "AFP error -XXXX" where XXXX is a number
    let pattern = "AFP error (-?\\d+)"
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
          let codeRange = Range(match.range(at: 1), in: message),
          let code = Int32(message[codeRange]) else {
        return nil
    }
    return AFPError(code: code)
}

/// Error types for XPC transport operations
enum XPCTransportError: LocalizedError {
    case serviceUnavailable
    case connectionFailed(String)
    case commandFailed(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .serviceUnavailable:
            return "ClassicShareHelper XPC service unavailable"
        case .connectionFailed(let message):
            return "Connection failed: \(message)"
        case .commandFailed(let message):
            return "Command failed: \(message)"
        case .invalidResponse:
            return "Invalid response from XPC service"
        }
    }
}

/// AFPTransport implementation that forwards to ClassicShareHelper via XPC
/// The helper handles the actual network connection (TCP/DSI)
actor XPCTransport: AFPTransport {
    private var connection: NSXPCConnection?
    private var proxy: ClassicShareTransportProtocol?

    private let host: String
    private let port: UInt16

    /// Initialize for TCP transport
    /// - Parameters:
    ///   - host: Server hostname or IP address
    ///   - port: Server port (default 548)
    init(host: String, port: UInt16 = 548) {
        self.host = host
        self.port = port
    }

    // MARK: - AFPTransport Protocol

    func connect() async throws {
        logger.info("XPCTransport: connect() called for \(self.host):\(self.port)")

        // Reuse existing XPC connection if available, otherwise create new one
        let activeProxy: ClassicShareTransportProtocol
        if let existingProxy = proxy {
            logger.info("XPCTransport: Reusing existing XPC connection")
            activeProxy = existingProxy
        } else {
            // Create XPC connection to ClassicShareHelper using machServiceName
            // The service is registered with launchd and accessible by FSKit extension
            logger.info("XPCTransport: Creating NSXPCConnection to \(ClassicShareHelperServiceName)")
            let conn = NSXPCConnection(machServiceName: ClassicShareHelperServiceName, options: .privileged)
            conn.remoteObjectInterface = NSXPCInterface(with: ClassicShareTransportProtocol.self)

            // Set up client interface for callbacks
            conn.exportedInterface = NSXPCInterface(with: ClassicShareTransportClientProtocol.self)
            conn.exportedObject = XPCClientHandler()

            conn.invalidationHandler = { [weak self] in
                logger.info("XPCTransport: Connection INVALIDATED")
                Task { [weak self] in
                    await self?.handleConnectionInvalidated()
                }
            }

            logger.info("XPCTransport: Resuming connection...")
            conn.resume()
            self.connection = conn

            // Enable log forwarding to main app's XPCLogView
            OSLogHandler.xpcConnection = conn

            // Get proxy and verify it's available
            logger.info("XPCTransport: Getting remote proxy...")
            guard let remoteProxy = conn.remoteObjectProxy as? ClassicShareTransportProtocol else {
                logger.info("XPCTransport: Failed to get proxy!")
                throw XPCTransportError.serviceUnavailable
            }
            self.proxy = remoteProxy
            activeProxy = remoteProxy
        }

        logger.info("XPCTransport: Calling connectTCP...")

        // Connect to the AFP server via TCP
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            activeProxy.connectTCP(
                host: host,
                port: port
            ) { success, error in
                logger.info("XPCTransport: connectTCP reply: success=\(success), error=\(error ?? "nil")")
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: XPCTransportError.connectionFailed(error ?? "Unknown error"))
                }
            }
        }
        logger.info("XPCTransport: connect() completed successfully")
    }

    func disconnect() async {
        guard let proxy = proxy else { return }

        // Only disconnect TCP - keep XPC connection alive for reconnection
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            proxy.disconnectTCP {
                continuation.resume()
            }
        }
        // Note: Don't invalidate XPC connection here - we may need to reconnect
    }

    /// Fully close the XPC connection (call when done with transport)
    func close() async {
        await disconnect()
        connection?.invalidate()
        connection = nil
        self.proxy = nil
    }

    /// Report authenticated username to the helper for connection tracking
    func setConnectionInfo(username: String) async {
        guard let proxy = proxy else { return }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            proxy.setConnectionInfo(username: username) {
                continuation.resume()
            }
        }
    }

    func getServerStatus() async throws -> Data {
        guard let proxy = proxy else {
            throw XPCTransportError.serviceUnavailable
        }

        return try await withCheckedThrowingContinuation { continuation in
            proxy.getServerStatus { data, error in
                if let data = data {
                    // Helper's DSISession.getServerStatus() already returns just the payload
                    logger.debug("getServerStatus: received \(data.count) bytes")
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: XPCTransportError.commandFailed(error ?? "Unknown error"))
                }
            }
        }
    }

    func openSession() async throws {
        logger.info("XPCTransport: openSession() called")
        guard let proxy = proxy else {
            logger.error("XPCTransport: openSession() - proxy is nil!")
            throw XPCTransportError.serviceUnavailable
        }

        logger.info("XPCTransport: openSession() - calling proxy.openSession()")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            proxy.openSession { success, error in
                logger.info("XPCTransport: openSession() callback - success=\(success), error=\(error ?? "nil")")
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: XPCTransportError.commandFailed(error ?? "Unknown error"))
                }
            }
        }
        logger.info("XPCTransport: openSession() completed successfully")
    }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        guard let proxy = proxy else {
            throw XPCTransportError.serviceUnavailable
        }

        return try await withCheckedThrowingContinuation { continuation in
            proxy.sendAFPCommand(commandData) { data, error in
                if let data = data {
                    continuation.resume(returning: data)
                } else {
                    // Parse AFP error codes from the error string to preserve error type
                    if let errorMsg = error, let afpError = parseAFPErrorFromString(errorMsg) {
                        continuation.resume(throwing: afpError)
                    } else {
                        continuation.resume(throwing: XPCTransportError.commandFailed(error ?? "Unknown error"))
                    }
                }
            }
        }
    }


    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        guard let proxy = proxy else {
            throw XPCTransportError.serviceUnavailable
        }

        return try await withCheckedThrowingContinuation { continuation in
            proxy.sendAFPWrite(commandData, writeData: writeData) { data, error in
                if let data = data {
                    continuation.resume(returning: data)
                } else {
                    // Parse AFP error codes from the error string to preserve error type
                    if let errorMsg = error, let afpError = parseAFPErrorFromString(errorMsg) {
                        continuation.resume(throwing: afpError)
                    } else {
                        continuation.resume(throwing: XPCTransportError.commandFailed(error ?? "Unknown error"))
                    }
                }
            }
        }
    }

    // MARK: - Private

    private func handleConnectionInvalidated() {
        connection = nil
        proxy = nil
        OSLogHandler.xpcConnection = nil
    }
}

// MARK: - XPC Client Handler (receives callbacks from helper)

/// Handles callbacks from ClassicShareHelper to the extension
final class XPCClientHandler: NSObject, ClassicShareTransportClientProtocol {
    func connectionDidClose(error: String?) {
        // Connection was closed unexpectedly
        // The AFPClient/AFPVolume will handle reconnection
    }

    func didReceiveData(_ data: Data) {
        // Unsolicited data from server (attention packets, etc.)
        // For now we ignore these - they're typically server notifications
    }
}
