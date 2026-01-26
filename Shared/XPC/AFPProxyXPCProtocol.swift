// AFPProxyXPCProtocol.swift
// ClassicShare
//
// XPC protocol for AFP proxy communication between FSKit extension and ClassicShareHelper
// The unified ClassicShareHelper XPC service handles all network operations
//
// Architecture:
// - FSKit extension connects to ClassicShareHelper via XPC (NSXPCConnection(serviceName:))
// - ClassicShareHelper is embedded in the main app and auto-launches when needed
// - Each XPC connection gets its own AFP transport (DSI)
// - XPC protocol mirrors AFPTransport so FSKit can use AFPClient with XPCTransport

import Foundation

// Re-export the unified helper service name for convenience
public let AFPProxyServiceName = ClassicShareHelperServiceName

/// XPC protocol for AFP transport operations (mirrors AFPTransport)
/// ClassicShareHelper implements this protocol to provide network access
/// The FSKit extension uses XPCTransport which wraps this protocol
@objc public protocol AFPProxyXPCProtocol {
    /// Connect to the AFP server via TCP/DSI
    /// - Parameters:
    ///   - host: Server hostname or IP address
    ///   - port: Server port (default 548)
    ///   - reply: Callback with success flag and optional error message
    func connectTCP(
        host: String,
        port: UInt16,
        reply: @escaping (Bool, String?) -> Void
    )

    /// Disconnect from the AFP server
    /// - Parameter reply: Callback when disconnect is complete
    func disconnectTCP(reply: @escaping () -> Void)

    /// Get server status (FPGetSrvrInfo) without opening a session
    /// - Parameter reply: Callback with status data or error message
    func getServerStatus(reply: @escaping (Data?, String?) -> Void)

    /// Open the DSI/ASP session
    /// - Parameter reply: Callback with success flag and optional error message
    func openSession(reply: @escaping (Bool, String?) -> Void)

    /// Send an AFP command and receive the response
    /// - Parameters:
    ///   - commandData: The AFP command data
    ///   - reply: Callback with response data or error message
    func sendAFPCommand(_ commandData: Data, reply: @escaping (Data?, String?) -> Void)

    /// Send an AFP write command with data payload
    /// - Parameters:
    ///   - commandData: The AFP command data (FPWrite header)
    ///   - writeData: The data to write
    ///   - reply: Callback with response data or error message
    func sendAFPWrite(_ commandData: Data, writeData: Data, reply: @escaping (Data?, String?) -> Void)
}

// AFPProxyXPCClientProtocol is now ClassicShareHelperClientProtocol
// (defined in ClassicShareHelperProtocol.swift)
