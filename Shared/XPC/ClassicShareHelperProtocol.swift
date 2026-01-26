// ClassicShareHelperProtocol.swift
// ClassicShare
//
// XPC protocol for the unified ClassicShareHelper service
// Handles both AFP/DSI (TCP) and EtherTalk (AppleTalk) network operations

import Foundation
import AppleTalkCore

/// Service name for the unified ClassicShareHelper XPC service
public let ClassicShareHelperServiceName = "com.retromount.app.helper"

/// Unified XPC protocol for ClassicShareHelper
/// Combines AFP/DSI operations and EtherTalk operations into a single service
@objc public protocol ClassicShareHelperProtocol {
    // MARK: - AFP over TCP (DSI)

    /// Connect to an AFP server via TCP
    /// - Parameters:
    ///   - host: Server hostname or IP address
    ///   - port: Server port (default 548)
    ///   - reply: Callback with success flag and optional error message
    func connectTCP(host: String, port: UInt16, reply: @escaping (Bool, String?) -> Void)

    /// Disconnect from the AFP server
    /// - Parameter reply: Callback when disconnect is complete
    func disconnectTCP(reply: @escaping () -> Void)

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

    // MARK: - EtherTalk (AppleTalk over Ethernet)

    /// Open an EtherTalk interface for AppleTalk communication
    /// - Parameters:
    ///   - interface: Network interface name (e.g., "vmenet0", "en0")
    ///   - promiscuous: Whether to enable promiscuous mode
    ///   - reply: Callback with success flag and optional error message
    func openEtherTalk(interface: String, promiscuous: Bool, reply: @escaping (Bool, String?) -> Void)

    /// Close the EtherTalk interface
    /// - Parameter reply: Callback when close is complete
    func closeEtherTalk(reply: @escaping () -> Void)

    /// Set the local AppleTalk address for outgoing packets
    /// - Parameters:
    ///   - network: AppleTalk network number
    ///   - node: AppleTalk node number
    ///   - reply: Callback with success flag and optional error message
    func setLocalAddress(network: UInt16, node: UInt8, reply: @escaping (Bool, String?) -> Void)

    /// Send a DDP datagram
    /// - Parameters:
    ///   - destinationNet: Destination network number
    ///   - destinationNode: Destination node number
    ///   - destinationSocket: Destination socket number
    ///   - sourceSocket: Source socket number
    ///   - protocolType: DDP protocol type
    ///   - payload: DDP payload data
    ///   - reply: Callback with success flag and optional error message
    func sendDDP(
        destinationNet: UInt16,
        destinationNode: UInt8,
        destinationSocket: UInt8,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data,
        reply: @escaping (Bool, String?) -> Void
    )

    /// Read a DDP datagram (blocks until one is available or times out)
    /// - Parameter reply: Callback with the datagram or error message
    func readDDP(reply: @escaping (AppleTalkDatagram?, String?) -> Void)

    // MARK: - Logging

    /// Send a log message from a remote client (e.g., FSKit extension) to be broadcast
    /// - Parameters:
    ///   - level: Log level (debug, info, error, fault)
    ///   - category: Log category (e.g., "XPCTransport", "AFPClient")
    ///   - message: The log message
    func sendLog(level: String, category: String, message: String)

    // MARK: - Monitoring

    /// Subscribe to receive log messages from the helper
    /// Returns all existing log entries, then sends new ones via didReceiveLogMessage callback
    /// The client must implement ClassicShareHelperClientProtocol to receive new logs
    /// - Parameter reply: Callback with existing log entries array
    func subscribeToLogs(reply: @escaping ([XPCLogMessage]) -> Void)

    /// Unsubscribe from log messages
    func unsubscribeFromLogs(reply: @escaping () -> Void)

    /// Get current connection count (for status display)
    /// - Parameter reply: Callback with number of active connections
    func getConnectionCount(reply: @escaping (Int) -> Void)
}

/// XPC protocol for callbacks from helper to clients (inbound: helper → client)
/// Clients implement this to receive async events
@objc public protocol ClassicShareHelperClientProtocol {
    /// Called when the TCP connection is lost unexpectedly
    func connectionDidClose(error: String?)

    /// Called when unsolicited data is received (e.g., attention packets)
    func didReceiveData(_ data: Data)

    /// Called when a log message is generated (for monitoring clients)
    @objc optional func didReceiveLogMessage(_ message: XPCLogMessage)
}
