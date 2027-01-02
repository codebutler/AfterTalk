// DSIHandler.swift
// AfterTalkHelper
//
// XPC handler for DSI I/O operations.
// Manages a single TCP connection to an AFP server and delivers
// complete DSI frames (16-byte header + payload) to the client.
// All DSI semantics (tickle, attention, request IDs) are handled client-side.

import Foundation
import AFPProtocol
import Shared
import Logging
import Utilities

/// Handles DSI I/O for a single XPC connection.
///
/// `NIODSIFrameTransport` does the work, so the Finder extension reads from the network exactly as
/// the desktop app and `aft` do. This class turns XPC calls into calls on it.
final class DSIHandler: NSObject, AfterTalkDSIProtocol, Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.dsi")

    private let onConnected: (@Sendable (String) -> Void)?
    private let onDisconnected: (@Sendable () -> Void)?

    private struct State {
        var transport: NIODSIFrameTransport?
        /// Counts `connect` and `disconnect` calls, so that an old connection can't change a newer one.
        var generation: UInt64 = 0
        var isLost = false
    }

    private let state = Locked(State())

    init(
        onConnected: (@Sendable (String) -> Void)? = nil,
        onDisconnected: (@Sendable () -> Void)? = nil
    ) {
        self.onConnected = onConnected
        self.onDisconnected = onDisconnected
        super.init()
    }

    // MARK: - AfterTalkDSIProtocol

    func connect(host: String, port: UInt16, reply: @escaping @Sendable ((any Error)?) -> Void) {
        logger.info("DSI connect: \(host):\(port)")

        let (gen, new, old) = state.withLock { state in
            state.generation &+= 1
            let gen = state.generation
            let old = state.transport
            let new = NIODSIFrameTransport(host: host, port: port) { [weak self] in
                self?.connectionLost(generation: gen)
            }
            state.transport = new
            state.isLost = false
            return (gen, new, old)
        }

        Task { [self] in
            await old?.disconnect()
            do {
                try await new.connect()
                // The server may have closed the connection already, or the client may have gone on.
                guard state.withLock({ $0.generation == gen && !$0.isLost }) else {
                    await new.disconnect()
                    throw DSIError.connectionClosed
                }
                onConnected?("\(host):\(port)")
                reply(nil)
            } catch {
                logger.error("DSI connect failed: \(error)")
                reply(Self.xpcError(error))
            }
        }
    }

    func sendFrame(_ frame: Data, reply: @escaping @Sendable ((any Error)?) -> Void) {
        guard let transport = state.withLock({ $0.transport }) else {
            reply(Self.xpcError(DSIError.notConnected))
            return
        }
        Task {
            do {
                try await transport.send(frame)
                reply(nil)
            } catch {
                reply(Self.xpcError(error))
            }
        }
    }

    func recvFrame(reply: @escaping @Sendable (Data?, (any Error)?) -> Void) {
        guard let transport = state.withLock({ $0.transport }) else {
            reply(nil, Self.xpcError(DSIError.notConnected))
            return
        }
        Task {
            do {
                reply(try await transport.recv(), nil)
            } catch {
                reply(nil, Self.xpcError(error))
            }
        }
    }

    func disconnect(reply: @escaping @Sendable ((any Error)?) -> Void) {
        logger.info("DSI disconnect")

        let old = state.withLock { state in
            state.generation &+= 1
            let old = state.transport
            state.transport = nil
            return old
        }

        Task {
            await old?.disconnect()
            onDisconnected?()
            reply(nil)
        }
    }

    // MARK: - Connection Loss

    private func connectionLost(generation gen: UInt64) {
        let isCurrent = state.withLock { state in
            guard state.generation == gen else { return false }
            state.isLost = true
            return true
        }
        if isCurrent { onDisconnected?() }
    }

    /// The error as the Finder extension can recognise it.
    ///
    /// A Swift error arrives over XPC as an `NSError` with only a type name and a number, and
    /// `AFPConnectionLoss` would not see a lost connection in it. A POSIX error arrives unchanged.
    static func xpcError(_ error: any Error) -> any Error {
        switch error as? DSIError {
        case .connectionClosed, .sessionClosed, .connectionCancelled, .incompleteRead: return POSIXError(.ECONNRESET)
        case .notConnected: return POSIXError(.ENOTCONN)
        case .timeout: return POSIXError(.ETIMEDOUT)
        case .alreadyConnected, .invalidHeader, .unknownCommand, nil: return error
        }
    }
}
