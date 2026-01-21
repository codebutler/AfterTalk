import Foundation
import Logging

/// Global logger for AppleTalk protocol stack
/// Use .trace for packet dumps, .debug for protocol flow, .info for connection events
public let atalkLogger = Logger(label: "com.classicshare.appletalk")

/// Configure the logging system for AppleTalk debugging
/// Call this early in app startup before any logging occurs
public func configureAppleTalkLogging(level: Logger.Level = .info) {
    LoggingSystem.bootstrap { label in
        var handler = StreamLogHandler.standardError(label: label)
        handler.logLevel = level
        return handler
    }
}
