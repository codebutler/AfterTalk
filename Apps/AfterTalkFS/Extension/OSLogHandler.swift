// OSLogHandler.swift
// AfterTalkFS
//
// Swift-log handler that outputs to Apple's unified logging (os_log) and forwards to XPC helper

import Foundation
import Logging
import os.log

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

/// A swift-log handler that outputs to OSLog
struct OSLogHandler: Logging.LogHandler {
    private let osLog: OSLog
    private let label: String
    var logLevel: Logging.Logger.Level
    var metadata: Logging.Logger.Metadata = [:]

    init(label: String, level: Logging.Logger.Level = .info) {
        self.label = label
        self.osLog = OSLog(subsystem: label, category: "default")
        self.logLevel = level
    }

    subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: Logging.LogEvent) {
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
    }
}
