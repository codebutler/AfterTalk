// XPCLANPort.swift
// AFPProtocol

#if os(macOS)
public import AppleTalkCore
public import Foundation
import Shared

/// A ``LANPort`` that AfterTalkHelper opens, so that the app needs no administrator rights.
public final class XPCLANPort: LANPort {
    private let connection: XPCConnection<any AfterTalkLANProtocol>

    public init(interface: String) async throws {
        connection = XPCConnection(serviceName: AfterTalkHelperServiceName, interface: AfterTalkLANXPC.interface())
        do {
            try await connection.callVoid { $0.openLAN(interface: interface, reply: $1) }
        } catch {
            connection.invalidate()
            throw error
        }
    }

    public func setAddresses(_ addresses: [UInt32]) async throws {
        try await connection.callVoid { $0.setLANAddresses(addresses.map { NSNumber(value: $0) }, reply: $1) }
    }

    public func send(_ frame: Data) async throws {
        try await connection.callVoid { $0.sendLANFrame(frame, reply: $1) }
    }

    public func receive() async throws -> [Data] {
        try await connection.call { $0.receiveLANFrames(reply: $1) }
    }

    /// Ends the call that ``receive()`` waits for too.
    public func close() async { connection.invalidate() }
}
#endif
