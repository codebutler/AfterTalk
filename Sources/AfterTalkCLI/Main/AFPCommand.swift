// AFPCommand.swift
// AfterTalkCLI
//
// AFP command-line client for Classic Mac OS file servers

// `stdout` is a variable, which is only read here. These come before Foundation, which would bring it in
// without `@preconcurrency`.
#if canImport(Darwin)
@preconcurrency import Darwin
#elseif canImport(Glibc)
@preconcurrency import Glibc
#elseif canImport(Musl)
@preconcurrency import Musl
#endif
public import ArgumentParser
import Foundation
import Logging
import AFPSession
import AfterTalkClient
import CrashReporting
import PAPProtocol
import Utilities

/// Logging can be set up only once in a process.
private let isCLILoggingBootstrapped = Locked(false)

// MARK: - ArgumentParser Conformance for Library Types

extension RuntimeMode: ExpressibleByArgument {}

// MARK: - Global Options

/// Shared options available to all commands
struct GlobalOptions: ParsableArguments {
    @Option(name: [.customShort("l"), .customLong("log-level")],
            help: "Log level: none, trace, debug, info, notice, warning, error, critical")
    var logLevel: String = "none"

    @Option(name: [.customShort("m"), .customLong("mode")],
            help: "Runtime mode: standalone (direct network), xpc (via helper)")
    var mode: RuntimeMode = .standalone

    @Option(name: .customLong("recv-interface"),
            help: "Separate receive interface for standalone mode (e.g., pktap)")
    var receiveInterface: String?

    /// Create the service factory for this session (throws on unsupported platform modes)
    func serviceFactory() throws -> any ServiceFactory {
        try makeServiceFactory(mode: mode, receiveInterface: receiveInterface)
    }

    func validate() throws {
        #if !os(macOS)
        if mode == .xpc {
            throw ValidationError("--mode xpc is only supported on macOS; use --mode standalone on Linux.")
        }
        #endif
    }

    func configureLogging() {
        let shouldBootstrap = isCLILoggingBootstrapped.withLock { isBootstrapped in
            defer { isBootstrapped = true }
            return !isBootstrapped
        }

        if shouldBootstrap {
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

        // Start privacy-preserving crash reporting once (strictly idempotent,
        // complete no-op when unconfigured, in DEBUG/CI, or opted out).
        CrashReportSanitizer.addNBPTypes(ClassicPrinterType.allKnownNBPTypes)
        CrashReportingService.shared.startIfAllowed(
            config: .forComponent(.cli, appVersion: AfterTalkVersionResolver.resolve(probe: .current()).versionString)
        )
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

/// Runs the `aft` command line. The `aft` program calls only this: see `Sources/AftProgram/main.swift`.
package func runAftCommandLine() async {
    await AFTCommand.main()
}

struct AFTCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "aft",
        abstract: "AFP & AppleTalk client for Classic Mac OS servers and printers",
        version: AfterTalkVersionResolver.resolve(probe: .current()).displayString,
        subcommands: [TalkCommand.self, AFPCommand.self, PrintCommand.self, PPCCommand.self, MacIPCommand.self, TimeCommand.self, ChatCommand.self, NetBootCommand.self, RouterCommand.self, P2PCommand.self, ProxyCommand.self, ANACommand.self, TimbuktuCommand.self, MacCommand.self, DaemonCommand.self, MCPCommand.self, UpdateCommand.self]
    )

    @OptionGroup var globalOptions: GlobalOptions

    /// Runs `aft`.
    ///
    /// Each line of output is written as soon as it is complete, as on a terminal. Otherwise C holds back
    /// what goes to a file, a pipe or a service's log until some kilobytes have gathered, and a command
    /// that runs for days seems to do nothing.
    static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        if let group = groupWhoseHelpIsWanted(by: CommandLine.arguments.dropFirst()) {
            print(helpMessage(for: group))
            return
        }
        do {
            var command = try parseAsRoot()
            if var asyncCommand = command as? any AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch {
            exitShowing(error)
        }
    }

    /// The command group that arguments such as `daemon config --help` name, if it has a default command.
    ///
    /// ArgumentParser shows the help of the default command there, which doesn't tell that there are others.
    static func groupWhoseHelpIsWanted(by arguments: some BidirectionalCollection<String>) -> (any ParsableCommand.Type)? {
        guard let last = arguments.last, ["--help", "-h"].contains(last) else { return nil }
        var group: any ParsableCommand.Type = AFTCommand.self
        for name in arguments.dropLast() {
            guard let next = group.configuration.subcommands.first(where: { $0.configuration.commandName == name }) else { return nil }
            group = next
        }
        return group.configuration.defaultSubcommand == nil ? nil : group
    }

    /// Like `exit(withError:)`, but safe on a terminal: an error can quote text from another computer.
    private static func exitShowing(_ error: any Error) -> Never {
        let code = exitCode(for: error), message = fullMessage(for: error)
        guard !code.isSuccess, !message.isEmpty, isatty(STDERR_FILENO) != 0 else { exit(withError: error) }
        FileHandle.standardError.write(Data((terminalText(message) + "\n").utf8))
        exit(withError: code)
    }
}
