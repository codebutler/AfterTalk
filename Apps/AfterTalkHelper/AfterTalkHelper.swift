// AfterTalkHelper.swift
// AfterTalkHelper
//
// XPC service entry point, log infrastructure, and listener delegate.
// Per-connection handlers are in CombinedHandler.swift.

import Foundation
import Shared
import os.log
import Logging

// MARK: - Broadcast Log Handler

/// A swift-log handler that outputs to OSLog AND broadcasts to XPC subscribers
public struct BroadcastLogHandler: Logging.LogHandler {
    private let osLog: OSLog
    private let label: String
    public var logLevel: Logging.Logger.Level
    public var metadata: Logging.Logger.Metadata = [:]

    public init(label: String, level: Logging.Logger.Level = .debug) {
        self.label = label
        self.osLog = OSLog(subsystem: label, category: "default")
        self.logLevel = level
    }

    public subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    public func log(
        level: Logging.Logger.Level,
        message: Logging.Logger.Message,
        metadata: Logging.Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        let messageString = "\(message)"

        // Map swift-log levels to os_log types
        // Using .default for info so it shows in log stream without --level flags
        // To see debug logs, use: log stream --level debug --predicate 'subsystem == "..."'
        let osLogType: OSLogType
        switch level {
        case .trace, .debug:
            osLogType = .debug
        case .info, .notice:
            osLogType = .default  // .default is always visible, .info is filtered
        case .warning, .error:
            osLogType = .error
        case .critical:
            osLogType = .fault
        }
        let fullMessage = "[\(level)] \(messageString)"
        os_log("%{public}@", log: osLog, type: osLogType, fullMessage)

        // Broadcast to XPC subscribers
        let levelString: String
        switch level {
        case .trace, .debug: levelString = "debug"
        case .info, .notice: levelString = "info"
        case .warning, .error: levelString = "error"
        case .critical: levelString = "fault"
        }

        // Extract category from source or use label
        let category = source.components(separatedBy: ".").last ?? "default"
        let msg = XPCLogMessage(level: levelString, category: category, message: messageString)
        LogStore.shared.log(msg)
    }
}

/// Configure logging to broadcast to XPC subscribers
public func configureBroadcastLogging(level: Logging.Logger.Level = .debug) {
    LoggingSystem.bootstrap { label in
        BroadcastLogHandler(label: label, level: level)
    }
}

// MARK: - Global Log Store

/// Shared log store for all connections - keeps history and broadcasts to subscribers
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()

    private let lock = NSLock()
    private var logs: [XPCLogMessage] = []
    private var subscribers: [ObjectIdentifier: NSXPCConnection] = [:]
    private(set) var connectionCount: Int = 0

    private init() {}

    /// Execute a closure while holding the lock
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Add a log entry to the store
    func log(_ message: XPCLogMessage) {
        withLock {
            logs.append(message)
            // Keep last 1000 entries
            if logs.count > 1000 {
                logs.removeFirst(logs.count - 1000)
            }
        }
    }

    /// Get all existing logs
    func getAllLogs() -> [XPCLogMessage] {
        withLock { logs }
    }

    /// Subscribe a connection to receive log updates
    func subscribe(_ connection: NSXPCConnection) {
        withLock { subscribers[ObjectIdentifier(connection)] = connection }
    }

    /// Unsubscribe a connection
    func unsubscribe(_ connection: NSXPCConnection) {
        withLock { subscribers.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    /// Track connection count
    func incrementConnectionCount() {
        withLock { connectionCount += 1 }
    }

    func decrementConnectionCount() {
        withLock { connectionCount = max(0, connectionCount - 1) }
    }

    /// Clear all logs
    func clear() {
        withLock { logs.removeAll() }
    }

    /// Get info for all active connections (placeholder - connection tracking not yet implemented for new XPC protocol)
    func getActiveConnectionInfos() -> [XPCConnectionInfo] {
        []
    }
}

// MARK: - XPC Listener Delegate

/// Main XPC service class that creates per-connection handlers
final class AfterTalkHelper: NSObject, NSXPCListenerDelegate {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.service")

    nonisolated func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        logger.info("Helper v\(helperVersion) accepting new XPC connection")

        // Create a per-connection handler (handles DSI, DDP, and Monitor)
        let handler = CombinedHandler()
        let connectionID = String(format: "%08X", ObjectIdentifier(handler).hashValue & 0xFFFFFFFF)

        // Configure with combined protocol (DSI + DDP + Monitor)
        let interface = AfterTalkCombinedXPC.interface()
        newConnection.exportedInterface = interface
        newConnection.exportedObject = handler

        newConnection.invalidationHandler = { [weak handler, weak self] in
            handler?.handleConnectionInvalidated()
            LogStore.shared.unsubscribe(newConnection)
            LogStore.shared.decrementConnectionCount()
            self?.logger.info("XPC disconnected: \(connectionID)")
        }

        newConnection.resume()
        handler.xpcConnection = newConnection
        handler.connectionID = connectionID

        LogStore.shared.incrementConnectionCount()
        logger.info("XPC connected: \(connectionID)")

        return true
    }
}

