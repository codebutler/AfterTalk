// DSIFrameTransport.swift
// AFPProtocol
//
// Abstraction for DSI frame-level I/O.
// DSISession uses this protocol to send/receive complete DSI frames,
// regardless of whether the underlying transport is direct TCP (NIO)
// or proxied via XPC to the helper daemon.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

/// Protocol for DSI frame-level I/O transport
/// Implementations handle TCP connection management and DSI framing.
/// DSISession handles all protocol semantics (tickle, attention, request IDs).
public protocol DSIFrameTransport: Sendable {
    /// Connect to the server
    func connect() async throws

    /// Send a complete DSI frame (16-byte header + payload)
    func send(_ frame: Data) async throws

    /// Receive the next complete DSI frame (16-byte header + payload)
    /// Blocks until a frame is available. Throws once the connection is closed, also for a call that is
    /// already waiting: ``DSISession`` waits for that before it connects again.
    func recv() async throws -> Data

    /// Disconnect and close the connection
    func disconnect() async
}
