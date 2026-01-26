// ClassicShareHelperProtocol.swift
// ClassicShare
//
// XPC protocols for the ClassicShareHelper service
// Split into Transport (FSKit extension) and Monitor (GUI app) protocols

import Foundation

/// Service name for the ClassicShareHelper XPC service
public let ClassicShareHelperServiceName = "com.retromount.app.helper"

// MARK: - Transport Protocol (FSKit Extension)

/// XPC protocol for AFP transport operations
/// Used by FSKit extension to communicate with AFP servers via the helper daemon
@objc public protocol ClassicShareTransportProtocol {
    /// Connect using a NetworkTransport specification
    /// - Parameters:
    ///   - transport: The transport configuration (TCP, EtherTalk, or UDP)
    ///   - serverNet: AppleTalk network number (ignored for TCP)
    ///   - serverNode: AppleTalk node number (ignored for TCP)
    ///   - serverSocket: AppleTalk socket number (ignored for TCP)
    ///   - reply: Callback with success flag and optional error message
    func connect(transport: XPCNetworkTransport, serverNet: UInt16, serverNode: UInt8, serverSocket: UInt8, reply: @escaping (Bool, String?) -> Void)

    /// Disconnect from any active transport
    /// - Parameter reply: Callback when disconnect is complete
    func disconnect(reply: @escaping () -> Void)

    /// Get server status (FPGetSrvrInfo) without opening a session
    /// - Parameter reply: Callback with status payload or error message
    func getServerStatus(reply: @escaping (Data?, String?) -> Void)

    /// Open the DSI session
    /// - Parameter reply: Callback with success flag and optional error message
    func openSession(reply: @escaping (Bool, String?) -> Void)

    /// Send an AFP command and receive the response
    /// - Parameters:
    ///   - commandData: The AFP command data
    ///   - reply: Callback with response payload or error message
    func sendAFPCommand(_ commandData: Data, reply: @escaping (Data?, String?) -> Void)

    /// Send an AFP write command with data payload
    /// - Parameters:
    ///   - commandData: The AFP command data (FPWrite header)
    ///   - writeData: The data to write
    ///   - reply: Callback with response payload or error message
    func sendAFPWrite(_ commandData: Data, writeData: Data, reply: @escaping (Data?, String?) -> Void)

    // MARK: - Connection Tracking

    /// Set connection info (called by FSKit extension after login to report username)
    /// - Parameters:
    ///   - username: The authenticated username
    ///   - reply: Callback when info is updated
    func setConnectionInfo(username: String, reply: @escaping () -> Void)

    // MARK: - Logging

    /// Send a log message from a remote client (e.g., FSKit extension) to be broadcast
    /// - Parameters:
    ///   - level: Log level (debug, info, error, fault)
    ///   - category: Log category (e.g., "XPCTransport", "AFPClient")
    ///   - message: The log message
    func sendLog(level: String, category: String, message: String)
}

// MARK: - Monitor Protocol (GUI App)

/// XPC protocol for monitoring helper operations
/// Used by GUI app to display logs and track active connections
@objc public protocol ClassicShareMonitorProtocol {
    // MARK: - Log Subscription

    /// Subscribe to receive log messages from the helper
    /// Returns all existing log entries, then sends new ones via didReceiveLogMessage callback
    /// The client must implement ClassicShareMonitorClientProtocol to receive new logs
    /// - Parameter reply: Callback with existing log entries array
    func subscribeToLogs(reply: @escaping ([XPCLogMessage]) -> Void)

    /// Unsubscribe from log messages
    func unsubscribeFromLogs(reply: @escaping () -> Void)

    // MARK: - Connection Monitoring

    /// Get current connection count (for status display)
    /// - Parameter reply: Callback with number of active connections
    func getConnectionCount(reply: @escaping (Int) -> Void)

    /// Get details of all active connections
    /// - Parameter reply: Callback with array of connection info objects
    func getActiveConnections(reply: @escaping ([XPCConnectionInfo]) -> Void)

    // MARK: - Server Discovery

    /// Discover servers using the specified transport
    /// - Parameters:
    ///   - transport: The transport configuration (EtherTalk or UDP - throws for TCP)
    ///   - timeout: Discovery timeout in seconds
    ///   - reply: Callback with array of discovered servers and optional error message
    func discoverServers(transport: XPCNetworkTransport, timeout: Double, reply: @escaping ([XPCServerInfo], String?) -> Void)

    /// Subscribe to continuous server discovery updates
    /// - Parameters:
    ///   - transport: The transport configuration (EtherTalk or UDP - throws for TCP)
    ///   - reply: Callback with initial server list
    func subscribeToServerDiscovery(transport: XPCNetworkTransport, reply: @escaping ([XPCServerInfo]) -> Void)

    /// Unsubscribe from server discovery updates
    /// - Parameter reply: Callback when unsubscribed
    func unsubscribeFromServerDiscovery(reply: @escaping () -> Void)
}

// MARK: - Client Callback Protocols

/// XPC protocol for callbacks from helper to transport clients (FSKit extension)
@objc public protocol ClassicShareTransportClientProtocol {
    /// Called when the connection is lost unexpectedly
    func connectionDidClose(error: String?)

    /// Called when unsolicited data is received (e.g., attention packets)
    func didReceiveData(_ data: Data)
}

/// XPC protocol for callbacks from helper to monitor clients (GUI app)
@objc public protocol ClassicShareMonitorClientProtocol {
    /// Called when a log message is generated (for monitoring clients)
    @objc optional func didReceiveLogMessage(_ message: XPCLogMessage)

    /// Called when active connections change (connect, disconnect, auth)
    @objc optional func didReceiveConnectionUpdate(_ connections: [XPCConnectionInfo])

    /// Called when server discovery results are updated (continuous watch mode)
    @objc optional func didReceiveServerUpdate(_ servers: [XPCServerInfo])
}

// MARK: - Combined Protocols

/// Combined protocol for helpers that support both transport and monitor operations
@objc public protocol ClassicShareHelperProtocol: ClassicShareTransportProtocol, ClassicShareMonitorProtocol {}

/// Combined client protocol for helpers that need both callback types
@objc public protocol ClassicShareHelperClientProtocol: ClassicShareTransportClientProtocol, ClassicShareMonitorClientProtocol {}
