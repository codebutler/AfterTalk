// ANAClientErrors.swift
// AppleNetworkAssistant
//
// Shared error and screen-frame stream result types for `ANAClient` and `ANASession`.
//
// Authoritative reverse-engineered specifications (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`):
// - 4-Tier Auth (`0x7D01` -> `0x7D00` / `0x7D02`): `Remote Desktop` `FUN_0000b08c`.
// - Screen Sharing & ARQ: `0x23` (`Handler_0x23`), `0x03` (`FUN_00003244`), `0x05` (`FUN_00035ea0`).

#if os(WASI)
import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Client Errors

/// High-level errors returned by `ANAClient` and `ANASession`.
public enum ANAClientError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Workstation rejected the supplied administrator credentials during `0x7D01`/`0x7D00` handshake.
    case authenticationFailed(String)
    /// Remote agent returned a non-OK `Int16` status code inside a `0x0000` RPC reply.
    case remoteError(ANAStatusCode, String)
    /// Session or underlying datagram transport was closed.
    case sessionClosed
    /// Peer sent an unexpected opcode or malformed reply.
    case unexpectedResponse(UInt16)
    /// Request timed out waiting for the remote workstation to reply.
    case timeout(String)
    /// Transport-level socket / I/O failure.
    case transportError(String)
    /// Wire framing, crypto, or payload decoding error.
    case wireError(ANAWireError)

    public var description: String {
        switch self {
        case .authenticationFailed(let msg):
            return msg.isEmpty ? "Authentication failed (incorrect credentials)." : "Authentication failed: \(msg)"
        case .remoteError(let code, let detail):
            return detail.isEmpty ? "Workstation error: \(code)" : "Workstation error (\(code)): \(detail)"
        case .sessionClosed:
            return "Apple Network Assistant session closed."
        case .unexpectedResponse(let op):
            return "Unexpected NetCommander response opcode 0x\(String(op, radix: 16, uppercase: true))."
        case .timeout(let op):
            return "Timed out waiting for \(op)."
        case .transportError(let msg):
            return "NetCommander transport error: \(msg)"
        case .wireError(let err):
            return err.description
        }
    }
}

#if !os(WASI)
extension ANAClientError: LocalizedError {
    public var errorDescription: String? { description }
}
#endif

// MARK: - Live Screen Frame Stream Item

/// Snapshot emitted by `ANASession.startObserving` each time one or more `0x03` packets
/// update the remote framebuffer.
public struct ANAScreenFrame: Sendable {
    /// Latest packet sequence number.
    public let sequence: UInt32
    /// Updated RGBA8888 framebuffer snapshot ready for display or thumbnailing.
    public let framebuffer: ANAFramebuffer
    /// Number of tiles/rects applied in this update.
    public let appliedTileCount: Int

    public init(sequence: UInt32, framebuffer: ANAFramebuffer, appliedTileCount: Int) {
        self.sequence = sequence
        self.framebuffer = framebuffer
        self.appliedTileCount = appliedTileCount
    }
}
