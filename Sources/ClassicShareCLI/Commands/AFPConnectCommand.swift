// AFPConnectCommand.swift
// ClassicShareCLI
//
// AFP client operations (connect to server, serve files)

import ArgumentParser
import Foundation
import LineNoise
import Logging
import AFPProtocol
import Shared
import AppleTalkCore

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

        @Option(name: .long, help: "Transport: tcp, ethertalk, or udp (auto-detected from host format)")
        var transport: String?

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

        @Flag(name: .long, help: "List available volumes and exit")
        var listVolumes: Bool = false

        @Flag(name: .long, help: "Read-only mode (no writes allowed)")
        var readOnly: Bool = false

        func validate() throws {
            if let t = transport?.lowercased(), t != "tcp" && t != "ethertalk" && t != "udp" {
                throw ValidationError("Invalid transport. Use 'tcp', 'ethertalk', or 'udp'.")
            }
            let mode = appleTalkMode.lowercased()
            if mode != "xpc" && mode != "local" {
                throw ValidationError("Invalid AppleTalk mode. Use 'xpc' or 'local'.")
            }
        }

        /// Detect transport from host format: valid AppleTalk address (net.node.socket) = ethertalk, otherwise TCP
        private func detectTransport(from host: String) -> String {
            let parts = host.components(separatedBy: CharacterSet(charactersIn: ".:"))
                .filter { !$0.isEmpty }
            // AppleTalk: 3 parts, network (UInt16), node (UInt8), socket (UInt8)
            if parts.count == 3,
               let _ = UInt16(parts[0]),
               let node = UInt16(parts[1]), node <= 255,
               let socket = UInt16(parts[2]), socket <= 255 {
                return "ethertalk"
            }
            return "tcp"
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let transportMode = transport?.lowercased() ?? detectTransport(from: host)

            let state: CLIState
            if transportMode == "ethertalk" {
                let interfaceName = interface ?? NetworkInterfaces.defaultEthernetInterface()
                let address = try AppleTalkAddressParser.parse(host)
                let mode = AppleTalkMode(rawValue: appleTalkMode.lowercased()) ?? .xpc
                let node = localNode ?? 1
                state = CLIState(appleTalkInterface: interfaceName, serverSLS: address, localNode: node, mode: mode, receiveInterface: appleTalkReceiveInterface, readOnly: readOnly)
            } else if transportMode == "udp" {
                let bindSpec = "\(udpBind):\(udpPort)"
                let address = try AppleTalkAddressParser.parse(host)
                let ioFactory: @Sendable () throws -> AppleTalkDatagramIO = {
                    AppleTalkUDPTunnelService(defaultPort: udpPort)
                }
                let node = localNode ?? 0xC8
                state = CLIState(appleTalkInterface: bindSpec, serverSLS: address, localNode: node, ioFactory: ioFactory, readOnly: readOnly)
            } else {
                state = CLIState(host: host, port: port, readOnly: readOnly)
            }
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
