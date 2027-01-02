// AfterTalkHelper.swift
// AfterTalkHelper
//
// XPC service entry point, log infrastructure, and listener delegate.
// Per-connection handlers are in CombinedHandler.swift.

import Foundation
import Security
import Shared
import Utilities
import os.log
public import Logging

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

    // Package.resolved pins swift-log 1.8, which has no `LogEvent`. The Xcode project uses a newer one.
    #if !SWIFT_LOG_WITHOUT_EVENTS
    public func log(event: Logging.LogEvent) {
        self.log(
            level: event.level,
            message: event.message,
            metadata: event.metadata,
            source: event.source,
            file: event.file,
            function: event.function,
            line: event.line
        )
    }
    #endif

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

private let isBroadcastLoggingBootstrapped = Locked(false)

/// Configure logging to broadcast to XPC subscribers (strictly idempotent).
public func configureBroadcastLogging(level: Logging.Logger.Level = .debug) {
    isBroadcastLoggingBootstrapped.withLock { isBootstrapped in
        guard !isBootstrapped else { return }
        isBootstrapped = true
        LoggingSystem.bootstrap { label in
            BroadcastLogHandler(label: label, level: level)
        }
    }
}

// MARK: - Global Log Store

/// Keeps the last log messages of the helper, and which connections it has.
///
/// Unchecked because it holds `NSXPCConnection`s. Everything is used only inside ``withLock(_:)``.
final class LogStore: @unchecked Sendable {
    static let shared = LogStore()

    private let lock = NSLock()
    private var logs: [XPCLogMessage] = []
    private var subscribers: [ObjectIdentifier: NSXPCConnection] = [:]
    private var activeConnections: [String: XPCConnectionInfo] = [:]
    private var _connectionCount: Int = 0

    var connectionCount: Int {
        withLock { _connectionCount }
    }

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
        withLock { _ = subscribers.removeValue(forKey: ObjectIdentifier(connection)) }
    }

    /// Track connection count
    func incrementConnectionCount() {
        withLock { _connectionCount += 1 }
    }

    func decrementConnectionCount() {
        withLock { _connectionCount = max(0, _connectionCount - 1) }
    }

    /// Clear all logs
    func clear() {
        withLock { logs.removeAll() }
    }

    /// Register or update an active DSI/DDP connection
    func registerConnection(_ info: XPCConnectionInfo) {
        withLock {
            activeConnections[info.connectionID] = info
        }
    }

    /// Unregister an active connection when it disconnects or invalidates
    func unregisterConnection(id: String) {
        withLock {
            _ = activeConnections.removeValue(forKey: id)
        }
    }

    /// Get info for all active connections, newest first
    func getActiveConnectionInfos() -> [XPCConnectionInfo] {
        withLock {
            activeConnections.values.sorted { $0.connectedAt > $1.connectedAt }
        }
    }
}

// MARK: - XPC Peer Code-Signing Policy

/// Decides which programs may connect to the helper, by their code signature.
enum XPCPeerPolicy {
    /// Signing identifiers permitted to connect to AfterTalkHelper
    static let allowedClientIdentifiers: [String] = [
        "com.codebutler.aftertalk",
        "com.codebutler.aftertalk.fs",
        "com.codebutler.aftertalk.gui",
        "aft"
    ]

    /// Resolve this helper binary's own Apple Developer Team Identifier from its code signature.
    static func resolveOwnTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let selfCode = code else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess,
              let selfStaticCode = staticCode else {
            return nil
        }
        var infoCF: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(selfStaticCode, flags, &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamID.isEmpty else {
            return nil
        }
        return teamID
    }

    /// Build a macOS code-signing requirement string restricting XPC callers to
    /// Apple-signed binaries belonging to the same Team ID and allowed identifiers.
    static func codeSigningRequirement(teamID: String) -> String {
        let idClause = allowedClientIdentifiers
            .map { "identifier \"\($0)\"" }
            .joined(separator: " or ")
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\" and (\(idClause))"
    }
}

// MARK: - XPC Listener Delegate

/// The helper's XPC service: accepts connections from AfterTalk and gives each a handler.
final class AfterTalkHelper: NSObject, NSXPCListenerDelegate {
    private let logger = Logger(label: "com.codebutler.aftertalk.helper.service")
    private let peerRequirement: String?

    override init() {
        if let teamID = XPCPeerPolicy.resolveOwnTeamIdentifier() {
            self.peerRequirement = XPCPeerPolicy.codeSigningRequirement(teamID: teamID)
            super.init()
            logger.info("XPC peer code-signing requirement enabled for team \(teamID)")
        } else {
            self.peerRequirement = nil
            super.init()
            logger.error("AfterTalkHelper has no Team Identifier — rejecting all XPC connections (fail closed)")
        }
    }

    nonisolated func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        guard let requirement = peerRequirement else {
            logger.error("Rejecting XPC connection from pid \(newConnection.processIdentifier): helper has no Team ID")
            return false
        }

        // Enforce macOS peer code-signing verification on every incoming XPC message
        newConnection.setCodeSigningRequirement(requirement)
        logger.info("Helper v\(helperVersion) accepting XPC connection from pid \(newConnection.processIdentifier)")

        // Create a per-connection handler (handles DSI, DDP, and Monitor)
        let handler = CombinedHandler()
        let connectionID = String(format: "%08X", ObjectIdentifier(handler).hashValue & 0xFFFFFFFF)

        // Configure with combined protocol (DSI + DDP + Monitor)
        let interface = AfterTalkCombinedXPC.interface()
        newConnection.exportedInterface = interface
        newConnection.exportedObject = handler

        newConnection.invalidationHandler = { [weak handler, weak self] in
            handler?.handleConnectionInvalidated()
            LogStore.shared.unregisterConnection(id: connectionID)
            LogStore.shared.unsubscribe(newConnection)
            LogStore.shared.decrementConnectionCount()
            self?.logger.info("XPC disconnected: \(connectionID)")
        }

        handler.xpcConnection = newConnection
        handler.connectionID = connectionID
        newConnection.resume()

        LogStore.shared.incrementConnectionCount()
        logger.info("XPC connected: \(connectionID)")

        return true
    }
}

