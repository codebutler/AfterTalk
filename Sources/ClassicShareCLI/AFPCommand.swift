// main.swift
// ClassicShareCLI
//
// AFP command-line client for Classic Mac OS file servers

import ArgumentParser
import Foundation
import LineNoise
import Logging
import AFPProtocol
import Shared
import Utilities
import AppleTalkCore

// MARK: - Global Options

/// Shared options available to all commands
struct GlobalOptions: ParsableArguments {
    @Option(name: [.customShort("l"), .customLong("log-level")],
            help: "Log level: trace, debug, info, notice, warning, error, critical")
    var logLevel: String = "info"

    func configureLogging() {
        let level = parseLogLevel(logLevel)
        LoggingSystem.bootstrap { label in
            var handler = StreamLogHandler.standardError(label: label)
            handler.logLevel = level
            return handler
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
        subcommands: [TalkCommand.self, AFPCommand.self]
    )

    @OptionGroup var globalOptions: GlobalOptions
}

// MARK: - Talk Command (AppleTalk operations)

struct TalkCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "talk",
        abstract: "AppleTalk network operations",
        subcommands: [Discover.self, Resolve.self]
    )

    @OptionGroup var root: CSAFPCommand

    @Option(name: [.short, .long], help: "Ethernet interface (e.g., en0, vmenet1)")
    var interface: String

    // MARK: - Discover Subcommand

    struct Discover: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "discover",
            abstract: "Discover AppleTalk servers via NBP"
        )

        @OptionGroup var parent: TalkCommand

        @Option(name: .long, help: "NBP zone for server discovery (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "NBP object name filter (default: '=')")
        var name: String = "="

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let servers = try await AppleTalkDiscovery.listServers(
                interface: parent.interface,
                objectName: name == "=" ? nil : name,
                zone: zone == "*" ? nil : zone,
                mode: .local,
                receiveInterface: nil,
                localNode: nil
            )

            if servers.isEmpty {
                print("No AppleTalk servers found.")
            } else {
                for server in servers {
                    print(server.displayName)
                }
            }
        }
    }

    // MARK: - Resolve Subcommand

    struct Resolve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resolve",
            abstract: "Resolve AppleTalk address to MAC via AARP"
        )

        @OptionGroup var parent: TalkCommand

        @Argument(help: "AppleTalk address (e.g., 65280.128.250)")
        var address: String

        @Option(name: .long, help: "Local AppleTalk node ID (default: 1)")
        var localNode: UInt8 = 1

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let parsedAddress = try AppleTalkAddressParser.parse(address)

            let io = LocalAppleTalkService()
            try await io.open(interface: parent.interface, promiscuous: false)
            defer { Task { await io.close() } }

            // Set local address (use same network as target)
            try await io.setLocalAddress(network: parsedAddress.network, node: localNode)

            // Try to resolve with 2 second timeout
            if let mac = try await io.resolveMACAddress(for: parsedAddress, timeoutSeconds: 2.0) {
                print("\(address) -> \(mac)")
            } else {
                print("\(address) -> (timeout)")
            }
        }
    }
}

// MARK: - AFP Command (AFP server operations)

struct AFPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "afp",
        abstract: "AFP operations",
        subcommands: [Connect.self, Serve.self]
    )

    @OptionGroup var root: CSAFPCommand

    // MARK: - Connect Subcommand

    struct Connect: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "connect",
            abstract: "Connect to an AFP server"
        )

        @OptionGroup var parent: AFPCommand

        @Option(
            name: [.customShort("H"), .long],
            help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk/udp)"
        )
        var host: String

        @Option(name: .shortAndLong, help: "Port number (default: 548)")
        var port: UInt16 = 548

        @Option(name: .long, help: "Transport (tcp, ethertalk, or udp)")
        var transport: String = "tcp"

        @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk (default: auto)")
        var interface: String?

        @Option(name: .long, help: "UDP bind address for AppleTalk tunnel (default: 0.0.0.0)")
        var udpBind: String = "0.0.0.0"

        @Option(name: .long, help: "UDP port for AppleTalk tunnel (default: 1029)")
        var udpPort: UInt16 = 1029

        @Option(name: [.customLong("appletalk-recv-interface"), .customLong("apple-talk-recv-interface")], help: "Interface for AppleTalk receive path in local mode (e.g. pktap)")
        var appleTalkReceiveInterface: String?

        @Option(name: .long, help: "Local AppleTalk node ID for ethertalk/udp (default: 1)")
        var localNode: UInt8?

        @Option(name: [.customLong("apple-talk-mode"), .customLong("appletalk-mode")], help: "AppleTalk mode (xpc or local)")
        var appleTalkMode: String = "local"

        @Option(name: .shortAndLong, help: "Username for authentication")
        var user: String?

        @Option(name: [.customShort("P"), .long], help: "Password")
        var pass: String?

        @Flag(name: .shortAndLong, help: "Connect as guest")
        var guest: Bool = false

        @Option(name: .shortAndLong, help: "Volume name to open")
        var volume: String?

        @Option(name: .shortAndLong, help: "Execute command and exit (non-interactive)")
        var command: String?

        @Flag(name: .shortAndLong, help: "List available volumes and exit")
        var listVolumes: Bool = false

        func validate() throws {
            let transportMode = transport.lowercased()
            if transportMode != "tcp" && transportMode != "ethertalk" && transportMode != "udp" {
                throw ValidationError("Invalid transport. Use 'tcp', 'ethertalk', or 'udp'.")
            }
            let mode = appleTalkMode.lowercased()
            if mode != "xpc" && mode != "local" {
                throw ValidationError("Invalid AppleTalk mode. Use 'xpc' or 'local'.")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let transportMode = transport.lowercased()

            let state: CLIState
            if transportMode == "ethertalk" {
                let interfaceName = interface ?? NetworkInterfaces.defaultEthernetInterface()
                let address = try AppleTalkAddressParser.parse(host)
                let mode = AppleTalkMode(rawValue: appleTalkMode.lowercased()) ?? .xpc
                let node = localNode ?? 1
                state = CLIState(appleTalkInterface: interfaceName, serverSLS: address, localNode: node, mode: mode, receiveInterface: appleTalkReceiveInterface)
            } else if transportMode == "udp" {
                let bindSpec = "\(udpBind):\(udpPort)"
                let address = try AppleTalkAddressParser.parse(host)
                let ioFactory: @Sendable () throws -> AppleTalkDatagramIO = {
                    AppleTalkUDPTunnelService(defaultPort: udpPort)
                }
                let node = localNode ?? 0xC8
                state = CLIState(appleTalkInterface: bindSpec, serverSLS: address, localNode: node, ioFactory: ioFactory)
            } else {
                state = CLIState(host: host, port: port)
            }
            let nonInteractive = command != nil || listVolumes

            // Connect
            if !nonInteractive { print("Connecting to \(host):\(port)...") }
            try await state.connect()
            if !nonInteractive { print("Connected to \(await state.serverName)") }

            // Authenticate
            if guest {
                if !nonInteractive { print("Logging in as guest...") }
                try await state.loginGuest()
            } else if let username = user {
                let password: String
                if let p = pass {
                    password = p
                } else {
                    // Prompt for password
                    print("Password: ", terminator: "")
                    password = TerminalHelpers.readPassword() ?? ""
                }
                if !nonInteractive { print("Logging in as \(username)...") }
                try await state.login(username: username, password: password)
            } else {
                if !nonInteractive { print("Logging in as guest...") }
                try await state.loginGuest()
            }
            if !nonInteractive { print("Logged in.") }

            // List and select volume
            let volumes = try await state.getVolumes()
            if volumes.isEmpty {
                print("No volumes available.")
                await state.disconnect()
                return
            }

            // List volumes and exit if requested
            if listVolumes {
                for vol in volumes {
                    let passwordIndicator = vol.hasPassword ? " (password protected)" : ""
                    print("\(vol.name)\(passwordIndicator)")
                }
                await state.disconnect()
                return
            }

            // Select volume
            let selectedVolumeName: String
            if let vol = volume {
                // Use specified volume
                guard volumes.contains(where: { $0.name == vol }) else {
                    print("Volume not found: \(vol)")
                    print("Available volumes: \(volumes.map { $0.name }.joined(separator: ", "))")
                    await state.disconnect()
                    return
                }
                selectedVolumeName = vol
            } else if volumes.count == 1 {
                // Auto-select single volume
                selectedVolumeName = volumes[0].name
                if !nonInteractive { print("\nAuto-selecting: \(selectedVolumeName)") }
            } else if nonInteractive {
                // Non-interactive mode requires volume selection
                print("Multiple volumes available. Use -v to specify:")
                for vol in volumes {
                    print("  \(vol.name)")
                }
                await state.disconnect()
                return
            } else {
                // Interactive volume selection
                print("\nAvailable volumes:")
                for (index, vol) in volumes.enumerated() {
                    let passwordIndicator = vol.hasPassword ? " (password protected)" : ""
                    print("  \(index + 1). \(vol.name)\(passwordIndicator)")
                }
                print("\nSelect volume (1-\(volumes.count)): ", terminator: "")
                if let input = readLine(), let idx = Int(input), idx >= 1, idx <= volumes.count {
                    selectedVolumeName = volumes[idx - 1].name
                } else {
                    selectedVolumeName = volumes[0].name
                }
            }

            if !nonInteractive { print("Opening volume: \(selectedVolumeName)") }
            try await state.openVolume(selectedVolumeName, password: nil)
            if !nonInteractive { print("Volume opened.\n") }

            // Non-interactive: execute single command and exit
            if let cmd = command {
                do {
                    _ = try await CommandHelpers.executeCommand(cmd, state: state)
                } catch {
                    print("Error: \(error.localizedDescription)")
                    await state.disconnect()
                    // In command mode, any error is fatal
                    Self.exit(withError: ExitCode(1))
                }
                await state.disconnect()
                return
            }

            // Interactive mode
            print("Type 'help' for available commands.\n")

            // Check if we have a real TTY for interactive mode
            let isInteractive = isatty(STDIN_FILENO) != 0

            if isInteractive {
                // Use LineNoise for interactive mode with history and completion
                let ln = LineNoise()
                ln.setHistoryMaxLength(100)

                // Load history
                let historyPath = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".afp_cli_history").path
                try? ln.loadHistory(fromFile: historyPath)

                // Set up tab completion
                ln.setCompletionCallback { buffer in
                    CommandHelpers.completions(for: buffer, state: state)
                }

                while true {
                    let prompt = "afp:\(state.currentPath)> "
                    guard let line = try? ln.getLine(prompt: prompt) else {
                        break
                    }
                    print("")  // Newline after input

                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty { continue }

                    ln.addHistory(trimmed)

                    do {
                        let shouldContinue = try await CommandHelpers.executeCommand(trimmed, state: state)
                        if !shouldContinue { break }
                    } catch {
                        print("Error: \(error.localizedDescription)")
                        // Exit on unexpected errors - they usually indicate unrecoverable state
                        if !ErrorHelpers.isRecoverableError(error) {
                            try? ln.saveHistory(toFile: historyPath)
                            await state.disconnect()
                            Self.exit(withError: ExitCode(1))
                        }
                    }
                }

                // Save history
                try? ln.saveHistory(toFile: historyPath)
            } else {
                // Simple mode for piped input (no TTY)
                while let line = readLine() {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty { continue }

                    do {
                        let shouldContinue = try await CommandHelpers.executeCommand(trimmed, state: state)
                        if !shouldContinue { break }
                    } catch {
                        print("Error: \(error.localizedDescription)")
                        // Exit on unexpected errors - they usually indicate unrecoverable state
                        if !ErrorHelpers.isRecoverableError(error) {
                            await state.disconnect()
                            Self.exit(withError: ExitCode(1))
                        }
                    }
                }
            }

            // Disconnect
            print("\nDisconnecting...")
            await state.disconnect()
            print("Goodbye.")
        }
    }

    // MARK: - Serve Subcommand

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Start an AFP server"
        )

        @OptionGroup var parent: AFPCommand

        @Option(name: .long, help: "Server name for NBP registration")
        var name: String = "ClassicShare"

        @Option(name: [.short, .long], parsing: .upToNextOption, help: "Volume spec: local_path:VolumeName (can specify multiple)")
        var volume: [String] = []

        @Option(name: .long, help: "Transport (ethertalk or tcp)")
        var transport: String = "ethertalk"

        @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk")
        var interface: String?

        @Option(name: .long, help: "TCP port (default: 548)")
        var port: UInt16 = 548

        @Option(name: .long, help: "Local AppleTalk node ID for EtherTalk")
        var localNode: UInt8 = 128

        @Option(name: .long, help: "AppleTalk network number (default: 65280/0xFF00)")
        var network: UInt16 = 0xFF00

        @Flag(name: .long, help: "Read-only mode (no writes allowed)")
        var readOnly: Bool = false

        func validate() throws {
            if volume.isEmpty {
                throw ValidationError("At least one --volume is required")
            }

            let transportMode = transport.lowercased()
            if transportMode != "ethertalk" && transportMode != "tcp" {
                throw ValidationError("Invalid transport. Use 'ethertalk' or 'tcp'.")
            }

            if transportMode == "ethertalk" && interface == nil {
                throw ValidationError("--interface is required for EtherTalk transport")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let logger = Logger(label: "com.classicshare.serve")

            // Parse volume specs
            var volumes: [AFPServerVolume] = []
            var volumeID: UInt16 = 1

            for spec in volume {
                let parts = spec.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else {
                    logger.error("Invalid volume spec: \(spec)")
                    logger.error("Expected format: local_path:VolumeName")
                    Self.exit(withError: ExitCode(1))
                }

                let localPath = String(parts[0])
                let volumeName = String(parts[1])

                // Expand ~ in path
                let expandedPath = NSString(string: localPath).expandingTildeInPath
                let url = URL(fileURLWithPath: expandedPath)

                // Verify path exists
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                      isDir.boolValue else {
                    logger.error("Volume path does not exist or is not a directory: \(localPath)")
                    Self.exit(withError: ExitCode(1))
                }

                let vol = LocalFilesystemVolume(
                    name: volumeName,
                    volumeID: volumeID,
                    rootPath: url,
                    readOnly: readOnly
                )
                volumes.append(vol)
                volumeID += 1

                logger.info("Volume: \(volumeName) -> \(url.path)")
            }

            let transportMode = transport.lowercased()

            if transportMode == "ethertalk" {
                guard let interfaceName = interface else {
                    logger.error("--interface is required for EtherTalk")
                    Self.exit(withError: ExitCode(1))
                }

                logger.info("Starting AFP server '\(name)' on \(interfaceName) (\(network).\(localNode))...")

                do {
                    let server = try await AFPServerCore(
                        name: name,
                        interface: interfaceName,
                        localNode: localNode,
                        network: network,
                        volumes: volumes
                    )

                    logger.info("Server started. Press Ctrl+C to stop.")
                    logger.info("Server should appear in Chooser as '\(name)'")

                    // Run until interrupted
                    try await server.start()

                } catch {
                    logger.error("Server error: \(error)")
                    Self.exit(withError: ExitCode(1))
                }

            } else {
                logger.error("TCP transport not yet implemented")
                Self.exit(withError: ExitCode(1))
            }
        }
    }
}

// MARK: - Terminal Helpers

enum TerminalHelpers {
    /// Read password without echo
    static func readPassword() -> String? {
        let oldSettings = enableRawMode()
        defer { restoreTerminal(oldSettings) }

        var password = ""
        while true {
            guard let char = getchar() else { break }
            if char == 10 || char == 13 { // Enter
                print("")
                break
            } else if char == 127 || char == 8 { // Backspace
                if !password.isEmpty {
                    password.removeLast()
                }
            } else if char >= 32 && char < 127 {
                password.append(Character(UnicodeScalar(UInt8(char))))
            }
        }
        return password
    }

    private static func enableRawMode() -> termios {
        var oldSettings = termios()
        tcgetattr(STDIN_FILENO, &oldSettings)
        var newSettings = oldSettings
        newSettings.c_lflag &= ~UInt(ECHO | ICANON)
        tcsetattr(STDIN_FILENO, TCSANOW, &newSettings)
        return oldSettings
    }

    private static func restoreTerminal(_ settings: termios) {
        var settings = settings
        tcsetattr(STDIN_FILENO, TCSANOW, &settings)
    }

    private static func getchar() -> Int32? {
        var char: UInt8 = 0
        let result = read(STDIN_FILENO, &char, 1)
        return result == 1 ? Int32(char) : nil
    }
}

// MARK: - Command Helpers

enum CommandHelpers {
    /// Execute a CLI command
    static func executeCommand(_ input: String, state: CLIState) async throws -> Bool {
        let parts = parseCommandLine(input)
        guard let command = parts.first?.lowercased() else { return true }
        let args = Array(parts.dropFirst())

        do {
            switch command {
            case "help", "?":
                printHelp(for: args.first)

            case "quit", "exit":
                return false

            case "ls":
                let cmd = try InternalCommands.Ls.parse(args)
                try await CLICommands.ls(state: state, path: cmd.path)

            case "cd":
                let cmd = try InternalCommands.Cd.parse(args)
                try await CLICommands.cd(state: state, path: cmd.path)

            case "cat":
                let cmd = try InternalCommands.Cat.parse(args)
                try await CLICommands.cat(state: state, path: cmd.path)

            case "get":
                let cmd = try InternalCommands.Get.parse(args)
                try await CLICommands.get(state: state, remotePath: cmd.remotePath, localPath: cmd.localPath)

            case "put":
                let cmd = try InternalCommands.Put.parse(args)
                try await CLICommands.put(state: state, localPath: cmd.localPath, remotePath: cmd.remotePath)

            case "rm":
                let cmd = try InternalCommands.Rm.parse(args)
                try await CLICommands.rm(state: state, path: cmd.path)

            case "mkdir":
                let cmd = try InternalCommands.Mkdir.parse(args)
                try await CLICommands.mkdir(state: state, name: cmd.name)

            case "mv":
                let cmd = try InternalCommands.Mv.parse(args)
                try await CLICommands.mv(state: state, oldName: cmd.oldName, newName: cmd.newName)

            case "size":
                let cmd = try InternalCommands.Size.parse(args)
                try await CLICommands.size(state: state, path: cmd.path)

            case "stat":
                if args.contains("--help") || args.contains("-h") {
                    print(InternalCommands.Stat.helpMessage())
                } else {
                    try await CLICommands.stat(state: state)
                }

            case "settype":
                let cmd = try InternalCommands.Settype.parse(args)
                try await CLICommands.settype(state: state, path: cmd.path, type: cmd.type, creator: cmd.creator)

            case "detecttype":
                let cmd = try InternalCommands.Detecttype.parse(args)
                try await CLICommands.detecttype(state: state, path: cmd.path, apply: cmd.apply)

            case "ldetecttype":
                let cmd = try InternalCommands.Ldetecttype.parse(args)
                try CLICommands.ldetecttype(path: cmd.path, apply: cmd.apply)

            default:
                print("Unknown command: \(command). Type 'help' for available commands.")
            }
        } catch is CleanExit {
            // --help was requested - print the help message for this command
            if let cmdType = commandType(for: command) {
                print(cmdType.helpMessage())
            }
            return true
        } catch {
            // All other errors - re-throw to be handled by caller
            throw error
        }

        return true
    }

    private static func commandType(for name: String) -> ParsableCommand.Type? {
        InternalCommands.Root.configuration.subcommands.first { $0.configuration.commandName == name }
    }

    private static func printHelp(for commandName: String? = nil) {
        if let commandName = commandName {
            // Find the specific command and show its help
            if let cmd = commandType(for: commandName) {
                print(cmd.helpMessage())
            } else {
                print("Unknown command: \(commandName)")
            }
        } else {
            // Show all commands
            print("Commands:")
            for subcommand in InternalCommands.Root.configuration.subcommands {
                let name = subcommand.configuration.commandName ?? String(describing: subcommand).lowercased()
                let abstract = subcommand.configuration.abstract
                let padded = name.padding(toLength: 14, withPad: " ", startingAt: 0)
                print("  \(padded) \(abstract)")
            }
        }
    }

    /// Parse command line respecting quotes
    static func parseCommandLine(_ input: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuote = false
        var quoteChar: Character = "\""

        for char in input {
            if inQuote {
                if char == quoteChar {
                    inQuote = false
                } else {
                    current.append(char)
                }
            } else {
                if char == "\"" || char == "'" {
                    inQuote = true
                    quoteChar = char
                } else if char == " " {
                    if !current.isEmpty {
                        parts.append(current)
                        current = ""
                    }
                } else {
                    current.append(char)
                }
            }
        }

        if !current.isEmpty {
            parts.append(current)
        }

        return parts
    }

    /// Tab completion callback
    /// LineNoise expects full line replacements, not partial completions
    static func completions(for buffer: String, state: CLIState) -> [String] {
        let parts = parseCommandLine(buffer)

        if parts.isEmpty || (parts.count == 1 && !buffer.hasSuffix(" ")) {
            // Complete command names
            let commands = ["ls", "cd", "cat", "get", "put", "rm", "mkdir", "mv", "size", "stat", "settype", "detecttype", "ldetecttype", "help", "quit"]
            let prefix = parts.first ?? ""
            return commands.filter { $0.hasPrefix(prefix) }
        }

        guard let command = parts.first?.lowercased() else {
            return []
        }

        let partial = parts.count > 1 && !buffer.hasSuffix(" ") ? parts.last! : ""

        // Build the prefix that stays constant (command + any complete args)
        let linePrefix: String
        if buffer.hasSuffix(" ") {
            // Completing a new argument
            linePrefix = buffer
        } else if parts.count > 1 {
            // Completing partial argument - rebuild line without the partial part
            let completeArgs = parts.dropFirst().dropLast()
            if completeArgs.isEmpty {
                linePrefix = command + " "
            } else {
                linePrefix = command + " " + completeArgs.joined(separator: " ") + " "
            }
        } else {
            linePrefix = command + " "
        }

        let completions: [String]
        switch command {
        case "cd":
            // Complete directories only
            completions = state.completeRemotePath(partial, directoriesOnly: true)

        case "ls", "cat", "get", "rm", "mv", "settype", "size":
            // Complete files and directories
            completions = state.completeRemotePath(partial, directoriesOnly: false)

        case "put", "ldetecttype":
            // Complete local files
            completions = completeLocalPath(partial)

        case "detecttype":
            // Complete remote files
            completions = state.completeRemotePath(partial, directoriesOnly: false)

        default:
            return []
        }

        // Return full lines by prepending the line prefix to each completion
        return completions.map { linePrefix + $0 }
    }

    /// Complete local file paths
    private static func completeLocalPath(_ partial: String) -> [String] {
        let fm = FileManager.default

        let path: String
        let prefix: String

        if partial.contains("/") {
            let url = URL(fileURLWithPath: partial)
            path = url.deletingLastPathComponent().path
            prefix = url.lastPathComponent
        } else {
            path = fm.currentDirectoryPath
            prefix = partial
        }

        guard let contents = try? fm.contentsOfDirectory(atPath: path) else {
            return []
        }

        return contents
            .filter { $0.hasPrefix(prefix) }
            .map { name in
                var isDir: ObjCBool = false
                let fullPath = (path as NSString).appendingPathComponent(name)
                fm.fileExists(atPath: fullPath, isDirectory: &isDir)
                return isDir.boolValue ? name + "/" : name
            }
    }
}

// MARK: - Error Classification

enum ErrorHelpers {
    /// Check if an error is recoverable (expected operational errors vs unexpected protocol/connection errors)
    ///
    /// Recoverable errors are normal operational errors like "file not found" or "access denied".
    /// Unrecoverable errors are protocol errors, connection errors, etc. that indicate the AFP
    /// session is likely in a bad state and we should exit.
    static func isRecoverableError(_ error: Error) -> Bool {
        // CLIError cases are all recoverable (user errors)
        if error is CLIError {
            return true
        }

        // AFPError - check the specific type
        if let afpError = error as? AFPError {
            switch afpError {
            case .afpError(let code, _):
                // These AFP result codes are expected operational errors
                let recoverableCodes: Set<Int32> = [
                    AFPResultCode.objectNotFound.rawValue,      // -5018: File/dir not found
                    AFPResultCode.itemNotFound.rawValue,        // -5012: Item not found
                    AFPResultCode.dirNotFound.rawValue,         // -5029: Directory not found
                    AFPResultCode.accessDenied.rawValue,        // -5000: Permission denied
                    AFPResultCode.objectExists.rawValue,        // -5017: Already exists
                    AFPResultCode.dirNotEmpty.rawValue,         // -5007: Directory not empty
                    AFPResultCode.objectLocked.rawValue,        // -5032: File is locked
                    AFPResultCode.lockErr.rawValue,             // -5013: Lock error
                    AFPResultCode.volLocked.rawValue,           // -5031: Volume is read-only
                    AFPResultCode.diskFull.rawValue,            // -5008: No space left
                    AFPResultCode.fileBusy.rawValue,            // -5010: File in use
                    AFPResultCode.denyConflict.rawValue,        // -5006: Sharing violation
                    AFPResultCode.badUAM.rawValue,              // -5002: Auth method error
                    AFPResultCode.userNotAuth.rawValue,         // -5023: Not authenticated
                    AFPResultCode.cantMove.rawValue,            // -5005: Can't move
                    AFPResultCode.cantRename.rawValue,          // -5028: Can't rename
                ]
                return recoverableCodes.contains(code)

            case .notConnected, .connectionFailed, .protocolError, .unsupportedVersion, .unsupportedUAM, .authenticationFailed:
                // These are unrecoverable - session is broken
                return false
            }
        }

        // Any other error type is considered unrecoverable
        return false
    }
}
