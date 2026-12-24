// AfterTalkDSIProtocol.swift
// Shared
//
// XPC protocol for DSI (Data Stream Interface) I/O over TCP.
// The helper handles TCP connection and DSI framing only.
// All DSI semantics (tickle, attention, request IDs) are handled by the client.
//
// 1 XPC connection = 1 DSI session = 1 TCP connection

#if os(macOS)
import Foundation

/// XPC protocol for low-level DSI I/O operations
/// The helper manages the TCP connection and delivers complete DSI frames
/// (16-byte header + payload). The client handles all protocol semantics.
@objc public protocol AfterTalkDSIProtocol {
    /// Connect to a DSI/AFP server over TCP
    /// - Parameters:
    ///   - host: Server hostname or IP address
    ///   - port: TCP port (typically 548)
    ///   - reply: Callback with optional error
    func connect(host: String, port: UInt16, reply: @escaping @Sendable (Error?) -> Void)

    /// Send a complete DSI frame (header + payload) to the server
    /// - Parameters:
    ///   - frame: Complete DSI frame data (16-byte header + payload)
    ///   - reply: Callback with optional error
    func sendFrame(_ frame: Data, reply: @escaping @Sendable (Error?) -> Void)

    /// Receive the next complete DSI frame from the server
    /// Blocks until a complete frame is available or an error occurs.
    /// - Parameter reply: Callback with frame data (header + payload) or error
    func recvFrame(reply: @escaping @Sendable (Data?, Error?) -> Void)

    /// Disconnect from the server and close the TCP connection
    /// - Parameter reply: Callback with optional error
    func disconnect(reply: @escaping @Sendable (Error?) -> Void)
}

/// Helper for creating NSXPCInterface for the DSI protocol
public enum AfterTalkDSIXPC {
    /// Create a properly configured NSXPCInterface for AfterTalkDSIProtocol
    public static func interface() -> NSXPCInterface {
        NSXPCInterface(with: AfterTalkDSIProtocol.self)
    }
}
#endif
