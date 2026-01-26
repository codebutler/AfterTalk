// OSLogHandler.swift
// ClassicShareFS
//
// Swift-log handler that outputs to Apple's unified logging (os_log)

import Foundation
import Logging
import os.log

/// Configure swift-log to output to OSLog
/// Call this before creating any Loggers
func configureOSLogging(level: Logging.Logger.Level = .debug) {
    LoggingSystem.bootstrap { label in
        OSLogHandler(label: label, level: level)
    }
}

/// A swift-log handler that outputs to OSLog
struct OSLogHandler: Logging.LogHandler {
    private let osLog: OSLog
    var logLevel: Logging.Logger.Level
    var metadata: Logging.Logger.Metadata = [:]

    init(label: String, level: Logging.Logger.Level = .debug) {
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
        let fullMessage = "[\(level)] \(message)"
        os_log("%{public}@", log: osLog, type: osLogType, fullMessage)
    }
}
