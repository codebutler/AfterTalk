// ServiceFactory.swift
// AFPSession
//
// Protocol for mode-dependent service creation.
// Implementations can provide different strategies for server discovery
// and transport creation (e.g., direct network access vs XPC).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
public import AppleTalkCore
public import AFPProtocol
public import Shared

/// Opens network services, directly or through the helper.
public protocol ServiceFactory: Sendable {
    /// Discover AppleTalk servers using the specified transport
    /// - Parameters:
    ///   - transport: Network transport (must be EtherTalk or UDP - throws for TCP)
    ///   - objectName: NBP object name filter (nil = "=")
    ///   - zone: NBP zone filter (nil = "*")
    ///   - timeout: Discovery timeout in seconds
    /// - Returns: Array of discovered servers
    /// - Throws: ServiceFactoryError.discoveryNotSupported for TCP transport
    func discoverServers(
        transport: NetworkTransport,
        objectName: String?,
        zone: String?,
        timeout: Double
    ) async throws -> [AppleTalkServer]

    /// Watch for servers appearing/disappearing (continuous discovery)
    /// - Parameter transport: Network transport (must be EtherTalk or UDP - throws for TCP)
    /// - Returns: AsyncThrowingStream of server lists
    /// - Throws: ServiceFactoryError.watchNotSupported if not available in this mode
    func watchServers(transport: NetworkTransport) -> AsyncThrowingStream<[AppleTalkServer], any Error>

    /// Create AFP transport for the specified network transport
    /// - Parameters:
    ///   - transport: Network transport configuration
    ///   - serverAddress: AppleTalk server address (required for EtherTalk/UDP, nil for TCP)
    ///   - localNode: Local AppleTalk node ID (required for EtherTalk/UDP, nil for TCP)
    /// - Returns: AFPTransport instance
    /// - Throws: `ServiceFactoryError.transportCreationFailed` for AppleTalk without a server address
    func createTransport(
        transport: NetworkTransport,
        serverAddress: AppleTalkAddress?,
        localNode: UInt8?
    ) throws -> any AFPTransport
}

/// Runtime mode for determining which ServiceFactory implementation to use
public enum RuntimeMode: String, CaseIterable, Sendable {
    /// Direct network access (BPF/raw sockets)
    case standalone

    /// XPC-based access through helper daemon (macOS only)
    case xpc
}
