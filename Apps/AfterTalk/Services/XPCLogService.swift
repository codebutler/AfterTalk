// XPCLogService.swift
// AfterTalk
//
// Service that connects to AfterTalkHelper and receives log entries

import Foundation
import Shared
import Combine
import Logging

private let logger = Logger(label: "com.codebutler.aftertalk.XPCLogService")

/// Observable service that connects to AfterTalkHelper and receives log entries
@MainActor
final class XPCLogService: ObservableObject {
    static let shared = XPCLogService()

    /// Log entries from the helper
    @Published private(set) var logEntries: [XPCLogEntry] = []

    /// Whether the XPC connection is active
    @Published private(set) var isConnected = false

    /// Number of active connections in the helper
    @Published var connectionCount = 0

    /// Active AFP connections
    @Published private(set) var activeConnections: [AFPConnectionEntry] = []

    /// Error message if connection failed
    @Published private(set) var errorMessage: String?

    private static let maxLogEntries = 2000
    private var connection: XPCLogConnection?

    private init() {}

    /// Connect to the helper and subscribe to log updates
    func connect() {
        guard connection == nil else { return }

        let conn = XPCLogConnection()
        conn.onLogEntry = { [weak self] entry in
            self?.appendLogEntries([entry])
        }
        conn.onError = { [weak self] message in
            self?.errorMessage = message
            self?.isConnected = false
        }
        conn.onDisconnect = { [weak self] in
            self?.isConnected = false
        }
        conn.onSubscribed = { [weak self] entries in
            self?.isConnected = true
            self?.errorMessage = nil
            // Replace snapshot on fresh subscribe/reconnect to avoid duplicating history
            self?.logEntries = Array(entries.suffix(Self.maxLogEntries))
        }
        conn.onConnectionCount = { [weak self] count in
            self?.connectionCount = count
        }
        conn.onActiveConnections = { [weak self] connections in
            self?.activeConnections = connections
        }

        connection = conn
        errorMessage = nil
        conn.start()
    }

    private func appendLogEntries(_ entries: [XPCLogEntry]) {
        logEntries.append(contentsOf: entries)
        if logEntries.count > Self.maxLogEntries {
            logEntries.removeFirst(logEntries.count - Self.maxLogEntries)
        }
    }

    /// Disconnect from the helper
    func disconnect() {
        connection?.stop()
        connection = nil
        isConnected = false
    }

    /// Clear all log entries
    func clearLog() {
        logEntries.removeAll()
    }

    /// Refresh connection count
    func refreshConnectionCount() {
        connection?.refreshConnectionCount()
    }

    /// Refresh active connections list
    func refreshConnections() {
        connection?.refreshActiveConnections()
    }
}

// MARK: - XPC Connection (non-isolated)

/// Handles XPC connection on a background queue, calls back to main queue
private final class XPCLogConnection: NSObject, @unchecked Sendable {
    private let lock = NSLock()
    private var xpcConnection: NSXPCConnection?
    private var isSubscribed = false
    private var isStopped = false
    private var reconnectWorkItem: DispatchWorkItem?

    // Callbacks - all called on main queue
    nonisolated(unsafe) var onLogEntry: ((XPCLogEntry) -> Void)?
    nonisolated(unsafe) var onError: ((String) -> Void)?
    nonisolated(unsafe) var onDisconnect: (() -> Void)?
    nonisolated(unsafe) var onSubscribed: (([XPCLogEntry]) -> Void)?
    nonisolated(unsafe) var onConnectionCount: ((Int) -> Void)?
    nonisolated(unsafe) var onActiveConnections: (([AFPConnectionEntry]) -> Void)?

    func start() {
        lock.lock()
        if isStopped {
            lock.unlock()
            return
        }
        lock.unlock()

        logger.info("XPCLogConnection: Starting privileged connection to \(AfterTalkHelperServiceName)")
        // Must use .privileged to connect to the system launchd daemon in /Library/LaunchDaemons
        let connection = NSXPCConnection(machServiceName: AfterTalkHelperServiceName, options: .privileged)

        // Set up the helper protocol interface
        let interface = NSXPCInterface(with: AfterTalkMonitorProtocol.self)
        interface.setClasses(
            NSSet(array: [NSArray.self, XPCLogMessage.self]) as! Set<AnyHashable>,
            for: #selector(AfterTalkMonitorProtocol.subscribeToLogs(reply:)),
            argumentIndex: 0,
            ofReply: true
        )
        interface.setClasses(
            NSSet(array: [NSArray.self, XPCConnectionInfo.self]) as! Set<AnyHashable>,
            for: #selector(AfterTalkMonitorProtocol.getActiveConnections(reply:)),
            argumentIndex: 0,
            ofReply: true
        )
        connection.remoteObjectInterface = interface

        // Set up the client protocol for callbacks
        let clientInterface = NSXPCInterface(with: AfterTalkMonitorClientProtocol.self)
        clientInterface.setClasses(
            NSSet(array: [XPCLogMessage.self]) as! Set<AnyHashable>,
            for: #selector(AfterTalkMonitorClientProtocol.didReceiveLogMessage(_:)),
            argumentIndex: 0,
            ofReply: false
        )
        clientInterface.setClasses(
            NSSet(array: [NSArray.self, XPCConnectionInfo.self]) as! Set<AnyHashable>,
            for: #selector(AfterTalkMonitorClientProtocol.didReceiveConnectionUpdate(_:)),
            argumentIndex: 0,
            ofReply: false
        )
        connection.exportedInterface = clientInterface
        connection.exportedObject = self

        connection.invalidationHandler = { [weak self] in
            logger.error("XPCLogConnection: Connection INVALIDATED - will reconnect")
            self?.handleDisconnectAndReconnect()
        }

        connection.interruptionHandler = { [weak self] in
            logger.error("XPCLogConnection: Connection INTERRUPTED - will reconnect")
            self?.handleDisconnectAndReconnect()
        }

        connection.resume()
        xpcConnection = connection

        subscribeToLogs()
    }

    func stop() {
        lock.lock()
        isStopped = true
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        let conn = xpcConnection
        let wasSubscribed = isSubscribed
        xpcConnection = nil
        isSubscribed = false
        lock.unlock()

        if wasSubscribed, let proxy = conn?.remoteObjectProxy as? AfterTalkMonitorProtocol {
            proxy.unsubscribeFromLogs { }
        }
        conn?.invalidate()
    }

    func refreshConnectionCount() {
        guard let proxy = xpcConnection?.remoteObjectProxy as? AfterTalkMonitorProtocol else {
            return
        }

        proxy.getConnectionCount { [weak self] count in
            guard let self = self else { return }
            let callback = self.onConnectionCount
            DispatchQueue.main.async {
                callback?(count)
            }
        }
    }

    func refreshActiveConnections() {
        guard let proxy = xpcConnection?.remoteObjectProxy as? AfterTalkMonitorProtocol else {
            return
        }

        proxy.getActiveConnections { [weak self] connections in
            guard let self = self else { return }
            // Convert XPCConnectionInfo to AFPConnectionEntry on current queue
            let entries = connections.map { info in
                AFPConnectionEntry(
                    id: info.connectionID,
                    transportType: info.transportType,
                    serverAddress: info.serverAddress,
                    username: info.username,
                    connectedAt: info.connectedAt,
                    isSessionOpen: info.isSessionOpen
                )
            }
            let callback = self.onActiveConnections
            DispatchQueue.main.async {
                callback?(entries)
            }
        }
    }

    private func subscribeToLogs() {
        guard let connection = xpcConnection else { return }

        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] error in
            logger.error("XPCLogConnection: ERROR from proxy: \(error.localizedDescription)")
            guard let self = self else { return }
            let errorDesc = error.localizedDescription
            let callback = self.onError
            DispatchQueue.main.async {
                callback?(errorDesc)
            }
        } as? AfterTalkMonitorProtocol

        proxy?.subscribeToLogs { [weak self] existingLogs in
            logger.info("XPCLogConnection: Got \(existingLogs.count) existing logs")
            guard let self = self else { return }
            self.isSubscribed = true

            // Convert messages on current queue before switching to main
            let entries = existingLogs.map { Self.convertMessage($0) }
            let callback = self.onSubscribed
            DispatchQueue.main.async {
                callback?(entries)
            }
        }
    }

    private func handleDisconnect() {
        isSubscribed = false
        xpcConnection = nil
        let callback = onDisconnect
        DispatchQueue.main.async {
            callback?()
        }
    }

    private func handleDisconnectAndReconnect() {
        lock.lock()
        let stopped = isStopped
        isSubscribed = false
        xpcConnection = nil
        reconnectWorkItem?.cancel()
        if stopped {
            lock.unlock()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.start()
        }
        reconnectWorkItem = work
        lock.unlock()

        let callback = onDisconnect
        DispatchQueue.main.async {
            callback?()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private static func convertMessage(_ message: XPCLogMessage) -> XPCLogEntry {
        XPCLogEntry(
            timestamp: message.timestamp,
            level: message.level,
            category: message.category,
            message: message.message
        )
    }
}

// MARK: - AfterTalkMonitorClientProtocol

extension XPCLogConnection: AfterTalkMonitorClientProtocol {
    func didReceiveLogMessage(_ message: XPCLogMessage) {
        let entry = Self.convertMessage(message)
        let callback = onLogEntry
        DispatchQueue.main.async {
            callback?(entry)
        }
    }

    func didReceiveConnectionUpdate(_ connections: [XPCConnectionInfo]) {
        let entries = connections.map { info in
            AFPConnectionEntry(
                id: info.connectionID,
                transportType: info.transportType,
                serverAddress: info.serverAddress,
                username: info.username,
                connectedAt: info.connectedAt,
                isSessionOpen: info.isSessionOpen
            )
        }
        let callback = onActiveConnections
        DispatchQueue.main.async {
            callback?(entries)
        }
    }
}
