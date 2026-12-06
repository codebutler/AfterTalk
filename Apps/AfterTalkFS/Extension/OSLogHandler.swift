// OSLogHandler.swift
// AfterTalkFS
//
// Swift-log handler that outputs to Apple's unified logging (os_log) and forwards to XPC helper

import Foundation
import Logging
import os.log
import Shared

// MARK: - Early Startup Logging

private let startupOSLog = OSLog(subsystem: "com.codebutler.aftertalk.fs", category: "startup")

func earlyLog(_ message: String) {
    os_log("%{public}@", log: startupOSLog, type: .info, message)
}

// MARK: - Configuration

private let bootstrapLock = NSLock()
private nonisolated(unsafe) var isLoggingBootstrapped = false

/// Configure swift-log to output to OSLog (idempotent — safe against double bootstrap)
func configureOSLogging(level: Logging.Logger.Level? = nil) {
    bootstrapLock.lock()
    defer { bootstrapLock.unlock() }
    guard !isLoggingBootstrapped else { return }
    isLoggingBootstrapped = true

    #if DEBUG
    let effectiveLevel = level ?? .debug
    #else
    let effectiveLevel = level ?? .info
    #endif

    LoggingSystem.bootstrap { label in
        OSLogHandler(label: label, level: effectiveLevel)
    }
}

/// Thread-safe holder for the weak XPC connection used for log forwarding
private final class XPCLogConnectionBox: @unchecked Sendable {
    static let shared = XPCLogConnectionBox()
    private let lock = NSLock()
    private weak var connection: NSXPCConnection?

    func get() -> NSXPCConnection? {
        lock.lock()
        defer { lock.unlock() }
        return connection
    }

    func set(_ newConnection: NSXPCConnection?) {
        lock.lock()
        connection = newConnection
        lock.unlock()
    }
}

/// A swift-log handler that outputs to OSLog and optionally forwards to XPC
struct OSLogHandler: Logging.LogHandler {
    private let osLog: OSLog
    private let label: String
    var logLevel: Logging.Logger.Level
    var metadata: Logging.Logger.Metadata = [:]

    /// Thread-safe shared XPC connection for forwarding logs to the helper daemon
    static var xpcConnection: NSXPCConnection? {
        get { XPCLogConnectionBox.shared.get() }
        set { XPCLogConnectionBox.shared.set(newValue) }
    }

    init(label: String, level: Logging.Logger.Level = .info) {
        self.label = label
        self.osLog = OSLog(subsystem: label, category: "default")
        self.logLevel = level
    }

    subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logging.Logger.Level,
        message: Logging.Logger.Message,
        metadata: Logging.Logger.Metadata?,
        source: String,
        file: String,
        function: String,
        line: UInt
    ) {
        let osLogType: OSLogType
        switch level {
        case .trace, .debug:
            osLogType = .debug
        case .info, .notice:
            osLogType = .default
        case .warning, .error:
            osLogType = .error
        case .critical:
            osLogType = .fault
        }
        let fullMessage = "[\(level)] \(message)"
        // Do not mark arbitrary log payloads as %{public}@ so sensitive data stays redacted by default
        os_log("%{private}@", log: osLog, type: osLogType, fullMessage)

        // Forward to XPC helper via least-privilege AfterTalkTransportProtocol
        if let connection = Self.xpcConnection,
           let proxy = connection.remoteObjectProxy as? AfterTalkTransportProtocol {
            let levelString = Self.levelToString(level)
            let category = label.components(separatedBy: ".").last ?? "FSKit"
            proxy.sendLog(level: levelString, category: category, message: "\(message)")
        }
    }

    private static func levelToString(_ level: Logging.Logger.Level) -> String {
        switch level {
        case .trace: return "trace"
        case .debug: return "debug"
        case .info: return "info"
        case .notice: return "notice"
        case .warning: return "warning"
        case .error: return "error"
        case .critical: return "fault"
        }
    }
}
