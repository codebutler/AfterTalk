// CombinedHandler.swift
// AfterTalkHelper
//
// Combined XPC handler that multiplexes DSI, DDP, and Monitor protocols.
// Each XPC connection gets its own CombinedHandler instance.
// DSI and DDP are lazily created on first use and are mutually exclusive.

import Foundation
import Shared
import Logging

/// Combined handler for all XPC protocols - one per connection
final class CombinedHandler: NSObject, AfterTalkCombinedProtocol, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.combined")

    private let lock = NSLock()

    /// Lazily created DSI handler
    private var dsiHandler: DSIHandler?

    /// Lazily created DDP handler
    private var ddpHandler: DDPHandler?

    /// Reference to the XPC connection for monitor callbacks
    weak var xpcConnection: NSXPCConnection?

    /// Connection ID for tracking
    var connectionID: String = "unknown"

    // MARK: - DSI Protocol

    private func getDSIHandler() -> DSIHandler {
        lock.withLock {
            if let handler = dsiHandler {
                return handler
            }
            let connID = connectionID
            let handler = DSIHandler(
                onConnected: { endpoint in
                    LogStore.shared.registerConnection(
                        XPCConnectionInfo(
                            connectionID: connID,
                            transportType: "tcp",
                            serverAddress: endpoint,
                            username: "",
                            connectedAt: Date(),
                            isSessionOpen: true
                        )
                    )
                },
                onDisconnected: {
                    LogStore.shared.unregisterConnection(id: connID)
                }
            )
            dsiHandler = handler
            return handler
        }
    }

    func connect(host: String, port: UInt16, reply: @escaping @Sendable ((any Error)?) -> Void) {
        getDSIHandler().connect(host: host, port: port, reply: reply)
    }

    func sendFrame(_ frame: Data, reply: @escaping @Sendable ((any Error)?) -> Void) {
        getDSIHandler().sendFrame(frame, reply: reply)
    }

    func recvFrame(reply: @escaping @Sendable (Data?, (any Error)?) -> Void) {
        getDSIHandler().recvFrame(reply: reply)
    }

    func disconnect(reply: @escaping @Sendable ((any Error)?) -> Void) {
        getDSIHandler().disconnect(reply: reply)
    }

    // MARK: - DDP Protocol

    private func getDDPHandler() -> DDPHandler {
        lock.withLock {
            if let handler = ddpHandler {
                return handler
            }
            let connID = connectionID
            let handler = DDPHandler(
                onBound: { transportType, endpoint in
                    LogStore.shared.registerConnection(
                        XPCConnectionInfo(
                            connectionID: connID,
                            transportType: transportType,
                            serverAddress: endpoint,
                            username: "",
                            connectedAt: Date(),
                            isSessionOpen: true
                        )
                    )
                },
                onUnbound: {
                    LogStore.shared.unregisterConnection(id: connID)
                }
            )
            ddpHandler = handler
            return handler
        }
    }

    func bind(interface: String, socket: UInt8, reply: @escaping @Sendable (XPCDDPBindResult?, (any Error)?) -> Void) {
        getDDPHandler().bind(interface: interface, socket: socket, reply: reply)
    }

    func sendPacket(dest: XPCDDPAddress, ddpType: UInt8, data: Data, reply: @escaping @Sendable ((any Error)?) -> Void) {
        getDDPHandler().sendPacket(dest: dest, ddpType: ddpType, data: data, reply: reply)
    }

    func sendPackets(dest: XPCDDPAddress, ddpType: UInt8, payloads: [Data], reply: @escaping @Sendable ((any Error)?) -> Void) {
        getDDPHandler().sendPackets(dest: dest, ddpType: ddpType, payloads: payloads, reply: reply)
    }

    func recvPacket(reply: @escaping @Sendable (XPCDDPPacket?, (any Error)?) -> Void) {
        getDDPHandler().recvPacket(reply: reply)
    }

    func unbind(reply: @escaping @Sendable ((any Error)?) -> Void) {
        getDDPHandler().unbind(reply: reply)
    }

    // MARK: - Monitor Protocol

    func subscribeToLogs(reply: @escaping @Sendable ([XPCLogMessage]) -> Void) {
        guard let connection = xpcConnection else {
            reply([])
            return
        }
        LogStore.shared.subscribe(connection)
        reply(LogStore.shared.getAllLogs())
    }

    func unsubscribeFromLogs(reply: @escaping @Sendable () -> Void) {
        if let connection = xpcConnection {
            LogStore.shared.unsubscribe(connection)
        }
        reply()
    }

    func getConnectionCount(reply: @escaping @Sendable (Int) -> Void) {
        reply(LogStore.shared.connectionCount)
    }

    func getActiveConnections(reply: @escaping @Sendable ([XPCConnectionInfo]) -> Void) {
        reply(LogStore.shared.getActiveConnectionInfos())
    }

    // MARK: - Cleanup

    func handleConnectionInvalidated() {
        logger.info("XPC connection invalidated: \(connectionID)")

        // Clean up any active handlers
        let (dsi, ddp) = lock.withLock { (dsiHandler, ddpHandler) }
        if let dsi {
            dsi.disconnect { _ in }
        }
        if let ddp {
            ddp.unbind { _ in }
        }
    }
}
