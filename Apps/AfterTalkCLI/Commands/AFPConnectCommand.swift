// AFPConnectCommand.swift
// AfterTalkCLI
//
// AFP client operations (connect to server, serve files)

import ArgumentParser
import Foundation
import LineNoise
import Logging
import AFPProtocol
import AFPServer
import AFPSession
import Shared
import AppleTalkCore

// MARK: - AFP Command (AFP server operations)

struct AFPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "afp",
        abstract: "AFP operations",
        subcommands: [Connect.self, Serve.self]
    )

    @OptionGroup var root: AFTCommand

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

        @Option(name: .long, help: "Transport: tcp, ethertalk, or udp (auto-detected from host format)")
        var transport: String?

        @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk (default: auto)")
        var interface: String?

        @Option(name: .long, help: "UDP bind address for AppleTalk tunnel (default: 0.0.0.0)")
        var udpBind: String = "0.0.0.0"

        @Option(name: .long, help: "UDP port for AppleTalk tunnel (default: 1029)")
        var udpPort: UInt16 = 1029

        @Option(name: .long, help: "Local AppleTalk node ID for ethertalk/udp (default: 1)")
        var localNode: UInt8?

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

        @Flag(name: .long, help: "List available volumes and exit")
        var listVolumes: Bool = false

        @Flag(name: .long, help: "Read-only mode (no writes allowed)")
        var readOnly: Bool = false

        func validate() throws {
            if let t = transport?.lowercased(), t != "tcp" && t != "ethertalk" && t != "udp" {
                throw ValidationError("Invalid transport. Use 'tcp', 'ethertalk', or 'udp'.")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let transportMode = transport?.lowercased() ?? NetworkInterfaces.detectTransport(from: host)

            let factory = parent.root.globalOptions.serviceFactory

            // Build NetworkTransport based on mode
            let networkTransport: NetworkTransport
            let serverAddress: AppleTalkAddress?
            let node: UInt8?

            switch transportMode {
            case "ethertalk":
                let interfaceName = interface ?? NetworkInterfaces.defaultEthernetInterface()
                let address = try AddressParser.parseAddress(host)
                networkTransport = .etherTalk(interface: interfaceName)
                serverAddress = address
                node = localNode ?? 1

            case "udp":
                let address = try AddressParser.parseAddress(host)
                networkTransport = .udp(bindAddress: udpBind, port: udpPort)
                serverAddress = address
                node = localNode ?? 0xC8

            default:  // tcp
                networkTransport = .tcp(host: host, port: port)
                serverAddress = nil
                node = nil
            }

            // Create transport via ServiceFactory (unified path for all transports)
            let afpTransport = factory.createTransport(
                transport: networkTransport,
                serverAddress: serverAddress,
                localNode: node
            )
            let state = CLIState(transport: afpTransport, readOnly: readOnly)
            let nonInteractive = command != nil || listVolumes

            // Connect
            if !nonInteractive { print("Connecting to \(host):\(port)...") }
            try await state.connect()
            if !nonInteractive {
                print("Connected to \(await state.serverName)")
                if readOnly {
                    print("(Read-only mode)")
                }
            }

            // The session is open from here: a failure before the volume is
            // open closes it with the server (CloseSess) before the error.
            do {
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
            } catch {
                await state.disconnect()
                throw error
            }

            // Non-interactive: execute single command and exit
            if let cmd = command {
                do {
                    _ = try await REPLRunner.executeCommand(cmd, state: state)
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
                    REPLRunner.completions(for: buffer, state: state)
                }

                while true {
                    let prompt = "afp:\(await state.currentPath)> "
                    guard let line = try? ln.getLine(prompt: prompt) else {
                        break
                    }
                    print("")  // Newline after input

                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty { continue }

                    ln.addHistory(trimmed)

                    do {
                        let shouldContinue = try await REPLRunner.executeCommand(trimmed, state: state)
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
                        let shouldContinue = try await REPLRunner.executeCommand(trimmed, state: state)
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
        var name: String = "AfterTalk"

        @Option(name: [.short, .long], parsing: .upToNextOption, help: "Volume spec: local_path:VolumeName (can specify multiple)")
        var volume: [String] = []

        @Option(name: .long, help: "Transport (ethertalk or tcp)")
        var transport: String = "ethertalk"

        @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk (default: auto)")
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
            // Interface is auto-detected if not specified for ethertalk
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let logger = Logger(label: "com.codebutler.aftertalk.serve")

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
                // Auto-detect interface if not specified
                let interfaceName = interface ?? NetworkInterfaces.defaultEthernetInterface()

                logger.info("Starting AFP server '\(name)' on \(interfaceName) (\(network).\(localNode))...")

                do {
                    // Create server configuration
                    let config = AFPServerConfig(
                        serverName: name,
                        interface: interfaceName,
                        localNode: localNode,
                        network: network
                    )

                    let server = try await AFPServerCore(
                        config: config,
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
