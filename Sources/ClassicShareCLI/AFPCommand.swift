// main.swift
// ClassicShareCLI
//
// AFP command-line client for Classic Mac OS file servers

import ArgumentParser
import Foundation
import Logging

// MARK: - Global Options

/// Shared options available to all commands
struct GlobalOptions: ParsableArguments {
    @Option(name: [.customShort("l"), .customLong("log-level")],
            help: "Log level: none, trace, debug, info, notice, warning, error, critical")
    var logLevel: String = "none"

    func configureLogging() {
        if logLevel.lowercased() == "none" {
            // Use a no-op handler that discards all log messages
            LoggingSystem.bootstrap { _ in SwiftLogNoOpLogHandler() }
        } else {
            let level = parseLogLevel(logLevel)
            LoggingSystem.bootstrap { label in
                var handler = StreamLogHandler.standardError(label: label)
                handler.logLevel = level
                return handler
            }
        }
    }

    private func parseLogLevel(_ string: String) -> Logger.Level {
        switch string.lowercased() {
        case "trace": return .trace
        case "debug": return .debug
        case "info": return .info
        case "notice": return .notice
        case "warning": return .warning
        case "error": return .error
        case "critical": return .critical
        default: return .info
        }
    }
}

// MARK: - Root Command

@main
struct CSAFPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "csafp",
        abstract: "AFP client for Classic Mac OS file servers",
        subcommands: [TalkCommand.self, AFPCommand.self, WebDAVCommand.self, SMBCommand.self]
    )

    @OptionGroup var globalOptions: GlobalOptions
}
