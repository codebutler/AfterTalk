// ServiceFactory.swift
// ClassicShareCLI
//
// Protocol for mode-dependent service creation with unified NetworkTransport

import Foundation
import AppleTalkCore
import AFPProtocol
import Shared

/// Protocol for mode-dependent service creation
protocol ServiceFactory: Sendable {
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
    func watchServers(transport: NetworkTransport) -> AsyncThrowingStream<[AppleTalkServer], Error>

    /// Create AFP transport for the specified network transport
    /// - Parameters:
    ///   - transport: Network transport configuration
    ///   - serverAddress: AppleTalk server address (required for EtherTalk/UDP, nil for TCP)
    ///   - localNode: Local AppleTalk node ID (required for EtherTalk/UDP, nil for TCP)
    /// - Returns: AFPTransport instance
    func createTransport(
        transport: NetworkTransport,
        serverAddress: AppleTalkAddress?,
        localNode: UInt8?
    ) -> AFPTransport
}

/// Factory function to create appropriate service factory for mode
func createServiceFactory(mode: RuntimeMode, receiveInterface: String?) -> ServiceFactory {
    switch mode {
    case .standalone:
        return StandaloneServiceFactory(receiveInterface: receiveInterface)
    case .xpc:
        #if os(macOS)
        return XPCServiceFactory()
        #else
        // XPC not available on Linux - fall back to standalone
        return StandaloneServiceFactory(receiveInterface: receiveInterface)
        #endif
    }
}
