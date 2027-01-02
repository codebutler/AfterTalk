// AdminConnectionTracker.swift
// AfterTalkDaemon

#if !os(WASI)

import Foundation
import NIOCore
import NIOPosix
import Utilities
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// TCP keep-alive (RFC 1122 §4.2.3.6) for admin connections, which may be silent for hours. A peer
/// that vanished without closing, such as a sleeping laptop, is noticed after about two minutes. Its
/// session would otherwise keep one of the few places for good.
private let keepAliveOptions: [(option: ChannelOptions.Types.SocketOption, value: SocketOptionValue)] = {
    #if canImport(Darwin)
    let idle = TCP_KEEPALIVE
    #else
    let idle = TCP_KEEPIDLE
    #endif
    return [
        (.init(level: .socket, name: .so_keepalive), 1),
        (.init(level: .tcp, name: .init(rawValue: idle)), 60),
        (.init(level: .tcp, name: .init(rawValue: TCP_KEEPINTVL)), 15),
        (.init(level: .tcp, name: .init(rawValue: TCP_KEEPCNT)), 4),
    ]
}()

extension ServerBootstrap {
    /// Closes accepted connections whose peer is gone.
    func detectingLostPeers() -> ServerBootstrap {
        keepAliveOptions.reduce(self) { $0.childChannelOption($1.option, value: $1.value) }
    }
}

extension ClientBootstrap {
    /// Closes the connection when the peer is gone.
    func detectingLostPeers() -> ClientBootstrap {
        keepAliveOptions.reduce(self) { $0.channelOption($1.option, value: $1.value) }
    }
}

/// Open connections of one admin listener and the tasks that serve them.
///
/// A listener must end them before it shuts its event loops down. A task that uses a channel
/// afterwards waits forever, because its call never reaches the event loop, and SwiftNIO reports
/// the lost promise as a fatal error in debug builds.
final class AdminConnectionTracker: Sendable {
    /// Longest wait for tasks in ``shutDown(_:)``. A request that itself stops the listener cannot
    /// finish before it.
    private static let shutdownTimeout: Duration = .seconds(5)

    /// Most connections at once. Anyone who can reach the port can open some, and each holds a
    /// socket and buffers.
    static let maximumConnections = 256

    private struct State {
        var channels: [ObjectIdentifier: any Channel] = [:]
        /// Connections whose peer has not authenticated, oldest first, with the peer's address
        /// (``AdminFrameTransport/remoteAddress``).
        var unauthenticated: [(id: ObjectIdentifier, address: String?)] = []
        var runningTasks = 0
        var isShutDown = false
    }

    private let state = Locked(State())

    /// Remembers an accepted connection until it closes. After ``shutDown(_:)`` it is closed at once.
    ///
    /// When there are already ``maximumConnections``, the oldest unauthenticated connection of the address
    /// that has the most is closed, so that one computer cannot keep the others out. Without the address
    /// of the peer, as behind a reverse proxy, that is the oldest of all.
    func add(_ channel: any Channel) {
        let id = ObjectIdentifier(channel), address = channel.remoteAddress?.adminClientAddress
        let surplus: (any Channel)? = state.withLock { state in
            state.channels[id] = channel
            state.unauthenticated.append((id, address))
            if state.isShutDown { return channel }
            guard state.channels.count > Self.maximumConnections else { return nil }
            let counts = Dictionary(grouping: state.unauthenticated, by: \.address).mapValues(\.count)
            let most = counts.values.max()
            guard let index = state.unauthenticated.firstIndex(where: { counts[$0.address] == most }) else { return channel }
            // Its place is free now, although it takes a moment to close.
            return state.channels.removeValue(forKey: state.unauthenticated.remove(at: index).id)
        }
        surplus?.close(promise: nil)
        channel.closeFuture.whenComplete { [self] _ in
            state.withLock { state in
                _ = state.channels.removeValue(forKey: id)
                state.unauthenticated.removeAll { $0.id == id }
            }
        }
    }

    /// Keeps the connection when others need its place, because its peer has authenticated.
    func authenticated(_ channel: any Channel) {
        let id = ObjectIdentifier(channel)
        state.withLock { state in state.unauthenticated.removeAll { $0.id == id } }
    }

    /// Runs `work` in a task that ``shutDown(_:)`` waits for.
    func run(_ work: @escaping @Sendable () async -> Void) {
        state.withLock { $0.runningTasks += 1 }
        Task {
            await work()
            state.withLock { $0.runningTasks -= 1 }
        }
    }

    /// Closes all connections and waits until their tasks have ended. Call it after the listening
    /// channel has closed and before the event loops of `group` shut down.
    func shutDown(_ group: any EventLoopGroup) async {
        // A connection accepted just before is still on its way to `add(_:)`, on the event loops'
        // queues. One left there would stay open for good, and its client would wait forever.
        for loop in group.makeIterator() {
            try? await loop.submit {}.get()
        }
        let open = state.withLock { state in
            state.isShutDown = true
            return Array(state.channels.values)
        }
        for channel in open {
            try? await channel.close().get()
        }
        let deadline = ContinuousClock.now + Self.shutdownTimeout
        while state.withLock({ $0.runningTasks > 0 }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

#endif
