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
import ClassicMacArchives
import Shared
import AppleTalkCore
import Utilities
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - AFP Command (AFP server operations)

struct AFPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "afp",
        abstract: "AFP operations",
        subcommands: [Connect.self, Passwd.self, Serve.self, AFPUnpackCommand.self, AFPMountCommand.self, AFPBackupCommand.self]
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
            help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk/ltoudp/aurp)"
        )
        var host: String

        @Option(name: .shortAndLong, help: "Port number (default: 548)")
        var port: UInt16 = 548

        @Option(name: .long, help: "Transport: tcp, ethertalk, ltoudp, tashtalk, or aurp (auto-detected from host format)")
        var transport: String?

        @Flag(name: .long, help: "Shortcut for --transport ltoudp (LocalTalk over UDP 239.192.76.84:1954)")
        var ltoudp: Bool = false

        @Option(name: .long, help: "LToUDP multicast group (default: 239.192.76.84)")
        var ltoudpGroup: String = LToUDPConstants.defaultMulticastGroup

        @Option(name: .long, help: "LToUDP multicast port (default: 1954)")
        var ltoudpPort: UInt16 = LToUDPConstants.defaultPort

        @Option(name: .long, help: "TashTalk USB serial device path or 'auto' for v2 Self-ID discovery (implies --transport tashtalk)")
        var serialDevice: String?

        @Option(name: .long, help: "AURP tunnel peer host[:port] (implies --transport aurp, default port 387)")
        var aurp: String?

        @Option(name: .long, help: "Local UDP port for AURP peering (default: 387)")
        var aurpLocalPort: UInt16 = AURPConstants.defaultPort

        @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk (default: auto)")
        var interface: String?

        @Option(name: .long, help: "Local AppleTalk node ID for ethertalk/ltoudp (default: auto)")
        var localNode: UInt8?

        @Option(name: .shortAndLong, help: "Username for authentication")
        var user: String?

        @Flag(name: .long, help: "Read password from stdin (or set AFTERTALK_PASSWORD)")
        var passwordStdin: Bool = false

        @Flag(name: .shortAndLong, help: "Connect as guest")
        var guest: Bool = false

        @Option(name: .long, help: "Explicit UAM to use (guest, cleartext, randnum, 2way, dhcast128, dhx2). An unencrypted password is sent only with --uam cleartext")
        var uam: String?

        @Option(name: .shortAndLong, help: "Volume name to open")
        var volume: String?

        @Option(name: .shortAndLong, help: "Execute command and exit (non-interactive)")
        var command: String?

        @Flag(name: .long, help: "List available volumes and exit")
        var listVolumes: Bool = false

        @Flag(name: .long, help: "Read-only mode (no writes allowed)")
        var readOnly: Bool = false

        func validate() throws {
            if let t = transport?.lowercased(), t != "tcp" && t != "ethertalk" && t != "ltoudp" && t != "tashtalk" && t != "aurp" {
                throw ValidationError("Invalid transport. Use 'tcp', 'ethertalk', 'ltoudp', 'tashtalk', or 'aurp'.")
            }
            if transport?.lowercased() == "ethertalk" && interface == nil {
                throw ValidationError("--interface is required when using --transport ethertalk.")
            }
            if transport?.lowercased() == "aurp" && aurp == nil {
                throw ValidationError("--aurp <peer-host[:387]> is required when using --transport aurp.")
            }
            if let rawUAM = uam {
                guard let parsedUAM = Self.parseLoginMethod(rawUAM) else {
                    throw ValidationError(
                        "Invalid --uam '\(rawUAM)'. Use 'guest', 'cleartext', 'randnum', '2way', 'dhcast128', or 'dhx2'."
                    )
                }
                if parsedUAM != .guest && user == nil {
                    throw ValidationError("--user is required when specifying --uam '\(rawUAM)'.")
                }
            }
        }

        static func parseLoginMethod(_ raw: String) -> AFPLoginMethod? {
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch normalized {
            case "guest", "no user authent", "nouserauthent":
                return .guest
            case "cleartext", "cleartxt", "cleartxt passwrd", "cleartext password":
                return .cleartext
            case "randnum", "randnum exchange":
                return .randnum
            case "2way", "2-way", "twoway", "2-way randnum", "2-way randnum exchange":
                return .twoWayRandnum
            case "dhcast128", "dhx":
                return .dhcast128
            case "dhx2":
                return .dhx2
            default:
                return nil
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let transportMode: String
            if aurp != nil {
                transportMode = "aurp"
            } else if serialDevice != nil || (interface.map { TashTalkConstants.isTashTalkInterface($0) } ?? false) {
                transportMode = "tashtalk"
            } else if ltoudp {
                transportMode = "ltoudp"
            } else if transport == nil && (interface.map { UDPEthernetSpec.isUDPEthernetInterface($0) } ?? false) {
                transportMode = "ethertalk"
            } else {
                transportMode = transport?.lowercased() ?? NetworkInterfaces.detectTransport(from: host)
            }

            let factory = try parent.root.globalOptions.makeServiceFactory()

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

            case "ltoudp":
                let address = try AddressParser.parseAddress(host)
                networkTransport = .ltoUDP(group: ltoudpGroup, port: ltoudpPort)
                serverAddress = address
                node = localNode

            case "tashtalk":
                let rawDev = serialDevice ?? interface ?? TashTalkConstants.autoDeviceToken
                let trimmed = rawDev.trimmingCharacters(in: .whitespacesAndNewlines)
                let devPath = TashTalkConstants.isAutoSpec(trimmed)
                    ? TashTalkConstants.autoDeviceToken
                    : (TashTalkConstants.parseSpec(trimmed) ?? trimmed)
                let address = try AddressParser.parseAddress(host)
                networkTransport = .tashTalk(device: devPath)
                serverAddress = address
                node = localNode

            case "aurp":
                guard let aurpSpec = aurp, let parsed = AURPConstants.parseSpec(aurpSpec) else {
                    throw ValidationError("Invalid --aurp peer specification.")
                }
                let address = try AddressParser.parseAddress(host)
                networkTransport = .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: aurpLocalPort)
                serverAddress = address
                node = localNode ?? 1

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
            let connectedServerName = await state.serverName
            if !nonInteractive {
                print("Connected to \(connectedServerName.sanitizedForDisplay())")
                if readOnly {
                    print("(Read-only mode)")
                }
            }

            // Stream login greetings, live server messages, and shutdown warnings to stderr
            // so stdout remains clean and script-safe.
            let eventStream = await state.serverEvents()
            let serverEventTask = Task {
                for await notice in eventStream {
                    Self.emitServerNoticeToStderr(notice, serverName: connectedServerName)
                }
            }

            // The session is open from here: a failure before the volume is
            // open closes it with the server (CloseSess) before the error.
            do {
                let explicitMethod = uam.flatMap(Self.parseLoginMethod)

                // Authenticate
                if guest || explicitMethod == .guest {
                    if !nonInteractive { print("Logging in as guest...") }
                    try await state.loginGuest()
                } else if let username = user {
                    let password: String
                    if passwordStdin {
                        guard let stdinPass = await TerminalHelpers.readPasswordFromStdinAsync() else {
                            await state.disconnect()
                            serverEventTask.cancel()
                            throw ValidationError("Failed to read password from stdin")
                        }
                        password = stdinPass
                    } else if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] {
                        password = envPass
                    } else {
                        // Prompt for password
                        print("Password: ", terminator: "")
                        fflush(nil)
                        guard let prompted = await TerminalHelpers.readPasswordAsync() else {
                            await state.disconnect()
                            serverEventTask.cancel()
                            return
                        }
                        password = prompted
                    }
                    if let method = explicitMethod {
                        if !nonInteractive { print("Logging in as \(username.sanitizedForDisplay()) (\(method.uamName))...") }
                        try await state.login(method: method, username: username, password: password)
                    } else {
                        if !nonInteractive { print("Logging in as \(username.sanitizedForDisplay())...") }
                        try await explainingCleartextRefusal(repeatWith: "--uam cleartext") {
                            try await state.login(username: username, password: password)
                        }
                    }
                } else {
                    if !nonInteractive { print("Logging in as guest...") }
                    try await state.loginGuest()
                }
                if !nonInteractive { print("Logged in.") }

                // List and select volume
                let volumes = try await state.getVolumes()
                if volumes.isEmpty {
                    print("No volumes available.")
                    if !listVolumes { throw ExitCode(1) }
                    await state.disconnect()
                    await serverEventTask.value
                    return
                }

                // List volumes and exit if requested
                if listVolumes {
                    for vol in volumes {
                        let passwordIndicator = vol.hasPassword ? " (password protected)" : ""
                        print("\(vol.name.sanitizedForDisplay())\(passwordIndicator)")
                    }
                    await state.disconnect()
                    await serverEventTask.value
                    return
                }

                // Select volume
                let selectedVolumeName: String
                if let vol = volume {
                    // Use specified volume
                    guard volumes.contains(where: { $0.name == vol }) else {
                        print("Volume not found: \(vol)")
                        print("Available volumes: \(volumes.map { $0.name.sanitizedForDisplay() }.joined(separator: ", "))")
                        throw ExitCode(1)
                    }
                    selectedVolumeName = vol
                } else if volumes.count == 1 {
                    // Auto-select single volume
                    selectedVolumeName = volumes[0].name
                    if !nonInteractive { print("\nAuto-selecting: \(selectedVolumeName.sanitizedForDisplay())") }
                } else if nonInteractive {
                    // Non-interactive mode requires volume selection
                    print("Multiple volumes available. Use -v to specify:")
                    for vol in volumes {
                        print("  \(vol.name.sanitizedForDisplay())")
                    }
                    throw ExitCode(1)
                } else {
                    // Interactive volume selection
                    print("\nAvailable volumes:")
                    for (index, vol) in volumes.enumerated() {
                        let passwordIndicator = vol.hasPassword ? " (password protected)" : ""
                        print("  \(index + 1). \(vol.name.sanitizedForDisplay())\(passwordIndicator)")
                    }
                    print("\nSelect volume (1-\(volumes.count)): ", terminator: "")
                    fflush(nil)
                    if let input = await TerminalHelpers.readLineAsync(), let idx = Int(input), idx >= 1, idx <= volumes.count {
                        selectedVolumeName = volumes[idx - 1].name
                    } else {
                        selectedVolumeName = volumes[0].name
                    }
                }

                if !nonInteractive { print("Opening volume: \(selectedVolumeName.sanitizedForDisplay())") }
                let needsVolumePassword = volumes.first { $0.name == selectedVolumeName }?.hasPassword ?? false
                try await state.openVolume(
                    selectedVolumeName,
                    password: try await AFPVolumePassword.resolve(ifNeeded: needsVolumePassword)
                )
                if !nonInteractive { print("Volume opened.\n") }
            } catch {
                await state.disconnect()
                await serverEventTask.value
                throw error
            }

            // Non-interactive: execute single command and exit
            if let cmd = command {
                do {
                    _ = try await REPLRunner.executeCommand(cmd, state: state)
                } catch {
                    print("Error: \(error.localizedDescription)")
                    await state.disconnect()
                    await serverEventTask.value
                    // In command mode, any error is fatal
                    Self.exit(withError: ExitCode(1))
                }
                await state.disconnect()
                await serverEventTask.value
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

                // Wrap `LineNoise` for exclusive access on `TerminalHelpers.stdinQueue` so both
                // blocking `STDIN_FILENO` reads and Tab-completion callbacks (`CLIState.getValueSync`)
                // run strictly off Swift's cooperative thread pool.
                final class LineNoiseBox: @unchecked Sendable {
                    let ln: LineNoise
                    init(_ ln: LineNoise) { self.ln = ln }
                }
                let lnBox = LineNoiseBox(ln)

                while true {
                    let prompt = "afp:\(await state.currentPath)> "
                    let line: String? = await withCheckedContinuation { continuation in
                        TerminalHelpers.stdinQueue.async {
                            continuation.resume(returning: try? lnBox.ln.getLine(prompt: prompt))
                        }
                    }
                    guard let line else {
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
                while let line = await TerminalHelpers.readLineAsync() {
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
            await serverEventTask.value
            print("Goodbye.")
        }

        private static func emitServerNoticeToStderr(_ notice: AFPServerNotice, serverName: String) {
            let safeServer = serverName.sanitizedForDisplay()
            let sanitizedLines = notice.summaryText
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0).sanitizedForDisplay() }
                .joined(separator: "\n")
            let line = "[AFP \(notice.categoryLabel) — \(safeServer)] \(sanitizedLines)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
    }

    // MARK: - Passwd Subcommand (`aft afp passwd`)

    /// Change an AFP user's password via `FPChangePassword` (`0x24`, closes #91).
    ///
    /// Supports both normal password changes and forced password-change logins
    /// (`kFPPwdExpiredErr -5042`, `kFPPwdNeedsChangeErr -5045`, `kFPPwdTooShortErr -5041`)
    /// across DHCAST128 (2-round-trip `0x24`), Randnum Exchange (with automatic 2-Way fallback),
    /// and Cleartext Password.
    struct Passwd: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "passwd",
            abstract: "Change an AFP user's password (FPChangePassword)"
        )

        @OptionGroup var parent: AFPCommand

        @Option(
            name: [.customShort("H"), .long],
            help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk/ltoudp/aurp)"
        )
        var host: String

        @Option(name: .shortAndLong, help: "Port number (default: 548)")
        var port: UInt16 = 548

        @Option(name: .long, help: "Transport: tcp, ethertalk, ltoudp, tashtalk, or aurp (auto-detected from host format)")
        var transport: String?

        @Flag(name: .long, help: "Shortcut for --transport ltoudp (LocalTalk over UDP 239.192.76.84:1954)")
        var ltoudp: Bool = false

        @Option(name: .long, help: "LToUDP multicast group (default: 239.192.76.84)")
        var ltoudpGroup: String = LToUDPConstants.defaultMulticastGroup

        @Option(name: .long, help: "LToUDP multicast port (default: 1954)")
        var ltoudpPort: UInt16 = LToUDPConstants.defaultPort

        @Option(name: .long, help: "TashTalk USB serial device path (implies --transport tashtalk)")
        var serialDevice: String?

        @Option(name: .long, help: "AURP tunnel peer host[:port] (implies --transport aurp, default port 387)")
        var aurp: String?

        @Option(name: .long, help: "Local UDP port for AURP peering (default: 387)")
        var aurpLocalPort: UInt16 = AURPConstants.defaultPort

        @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk (default: auto)")
        var interface: String?

        @Option(name: .long, help: "Local AppleTalk node ID for ethertalk/ltoudp (default: auto)")
        var localNode: UInt8?

        @Option(name: .shortAndLong, help: "Username whose password to change. The passwords come from AFTERTALK_PASSWORD (current) and AFTERTALK_NEW_PASSWORD, or a prompt")
        var user: String

        @Option(name: .long, help: "Specific UAM to use (DHCAST128, Randnum Exchange, Cleartxt Passwrd)")
        var uam: String?

        @Flag(name: .long, help: "Send the current password unencrypted if the server accepts nothing else. Anyone on the network could read it")
        var allowCleartextPassword: Bool = false

        func validate() throws {
            if let t = transport?.lowercased(), t != "tcp" && t != "ethertalk" && t != "ltoudp" && t != "tashtalk" && t != "aurp" {
                throw ValidationError("Invalid transport. Use 'tcp', 'ethertalk', 'ltoudp', 'tashtalk', or 'aurp'.")
            }
            if transport?.lowercased() == "ethertalk" && interface == nil {
                throw ValidationError("--interface is required when using --transport ethertalk.")
            }
            if transport?.lowercased() == "aurp" && aurp == nil {
                throw ValidationError("--aurp <peer-host[:387]> is required when using --transport aurp.")
            }
            if user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError("--user must not be empty.")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let currentPwd: String
            if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] {
                currentPwd = envPass
            } else {
                FileHandle.standardOutput.write(Data("Current password for \(user.sanitizedForDisplay()): ".utf8))
                guard let prompted = await TerminalHelpers.readPasswordAsync() else {
                    throw ValidationError("Cancelled.")
                }
                currentPwd = prompted
            }

            let updatedPwd: String
            if let envNew = ProcessInfo.processInfo.environment["AFTERTALK_NEW_PASSWORD"] {
                updatedPwd = envNew
            } else {
                FileHandle.standardOutput.write(Data("New password: ".utf8))
                guard let first = await TerminalHelpers.readPasswordAsync() else {
                    throw ValidationError("Cancelled.")
                }
                FileHandle.standardOutput.write(Data("Verify new password: ".utf8))
                guard let second = await TerminalHelpers.readPasswordAsync() else {
                    throw ValidationError("Cancelled.")
                }
                guard first == second else {
                    throw ValidationError("New passwords do not match.")
                }
                updatedPwd = first
            }

            let transportMode: String
            if aurp != nil {
                transportMode = "aurp"
            } else if serialDevice != nil || (interface.map { TashTalkConstants.isTashTalkInterface($0) } ?? false) {
                transportMode = "tashtalk"
            } else if ltoudp {
                transportMode = "ltoudp"
            } else if transport == nil && (interface.map { UDPEthernetSpec.isUDPEthernetInterface($0) } ?? false) {
                transportMode = "ethertalk"
            } else {
                transportMode = transport?.lowercased() ?? NetworkInterfaces.detectTransport(from: host)
            }

            let factory = try parent.root.globalOptions.makeServiceFactory()
            let networkTransport: NetworkTransport
            let serverAddress: AppleTalkAddress?
            let node: UInt8?

            switch transportMode {
            case "ethertalk":
                let interfaceName = interface ?? NetworkInterfaces.defaultEthernetInterface()
                networkTransport = .etherTalk(interface: interfaceName)
                serverAddress = try AddressParser.parseAddress(host)
                node = localNode ?? 1
            case "ltoudp":
                networkTransport = .ltoUDP(group: ltoudpGroup, port: ltoudpPort)
                serverAddress = try AddressParser.parseAddress(host)
                node = localNode
            case "tashtalk":
                let rawDev = serialDevice ?? interface ?? TashTalkConstants.autoDeviceToken
                let trimmed = rawDev.trimmingCharacters(in: .whitespacesAndNewlines)
                let devPath = TashTalkConstants.isAutoSpec(trimmed)
                    ? TashTalkConstants.autoDeviceToken
                    : (TashTalkConstants.parseSpec(trimmed) ?? trimmed)
                networkTransport = .tashTalk(device: devPath)
                serverAddress = try AddressParser.parseAddress(host)
                node = localNode
            case "aurp":
                guard let aurpSpec = aurp, let parsed = AURPConstants.parseSpec(aurpSpec) else {
                    throw ValidationError("Invalid --aurp peer specification.")
                }
                networkTransport = .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: aurpLocalPort)
                serverAddress = try AddressParser.parseAddress(host)
                node = localNode ?? 1
            default:
                networkTransport = .tcp(host: host, port: port)
                serverAddress = nil
                node = nil
            }

            let afpTransport = factory.createTransport(
                transport: networkTransport,
                serverAddress: serverAddress,
                localNode: node
            )
            let client = AFPClient(transport: afpTransport)
            try await client.connect()
            do {
                let serverDisplayName = await client.serverName
                do {
                    let allowCleartext = allowCleartextPassword
                        || uam.flatMap(Connect.parseLoginMethod) == .cleartext
                    try await explainingCleartextRefusal(repeatWith: "--allow-cleartext-password") {
                        try await client.login(username: user, password: currentPwd, allowCleartext: allowCleartext)
                    }
                } catch let error as AFPError {
                    // AFP 2.1 p. 9: -5041/-5042/-5045 establish a restricted session allowing FPChangePassword
                    guard await client.requiresPasswordChange else {
                        throw error
                    }
                }
                try await client.changePassword(
                    username: user,
                    oldPassword: currentPwd,
                    newPassword: updatedPwd,
                    uam: uam
                )
                print("Password changed for \(user.sanitizedForDisplay()) on \(serverDisplayName.sanitizedForDisplay()).")
                await client.disconnect()
            } catch {
                await client.disconnect()
                throw error
            }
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
        var name: String = AFPServerConfig.Defaults.serverName

        @Option(name: [.short, .long], parsing: .upToNextOption, help: "Volume spec: local_path:VolumeName (can specify multiple)")
        var volume: [String] = []

        @Option(name: .long, parsing: .upToNextOption, help: "Classic disk image to serve as a live read-only AFP volume (.dsk, .img, .iso, .toast, .hda, .smi; optional :VolumeName suffix; repeatable)")
        var image: [String] = []

        @Option(name: .long, parsing: .upToNextOption, help: "Upstream AFP-over-TCP volume to bridge with zero host mounting: afp://[user@]host[:port]/VolumeName[?name=DisplayName&ro=1] (repeatable). Set its password in AFTERTALK_PROXY_PASSWORD, or AFTERTALK_PROXY_PASSWORD_2 for the second --proxy-volume, and so on")
        var proxyVolume: [String] = []

        @Option(name: .long, help: "AppleTalk transport (ethertalk, ltoudp, tashtalk, or tcp)")
        var transport: String = "ethertalk"

        @Flag(name: .long, help: "Serve over zero-privilege LocalTalk over UDP (239.192.76.84:1954)")
        var ltoudp: Bool = false

        @Option(name: .long, help: "LToUDP multicast group (default: 239.192.76.84)")
        var ltoudpGroup: String = LToUDPConstants.defaultMulticastGroup

        @Option(name: .long, help: "LToUDP multicast port (default: 1954)")
        var ltoudpPort: UInt16 = LToUDPConstants.defaultPort

        @Option(name: .long, help: "TashTalk USB serial device path or 'auto' for v2 Self-ID discovery (e.g. /dev/cu.usbserial-... or auto)")
        var serialDevice: String?

        @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk or serial path for TashTalk (default: auto)")
        var interface: String?

        @Flag(name: .long, help: "Enable AFP over TCP/IP (DSI)")
        var tcp: Bool = false

        @Flag(name: .long, help: "Serve over TCP/IP (DSI) only (disable AppleTalk)")
        var tcpOnly: Bool = false

        @Option(name: .long, help: "TCP/DSI bind host (default: 0.0.0.0)")
        var tcpHost: String = AFPServerConfig.Defaults.tcpHost

        @Option(name: .long, help: "TCP/DSI port")
        var tcpPort: UInt16 = AFPServerConfig.Defaults.tcpPort

        @Flag(name: .long, help: "Disable Bonjour (_afpovertcp._tcp) advertisement when TCP/IP is enabled")
        var noBonjour: Bool = false

        @Flag(name: .long, help: "Disable SLP (UDP 427) advertisement when TCP/IP is enabled")
        var noSLP: Bool = false

        @Option(name: .long, help: "Local AppleTalk node ID for EtherTalk (default: auto-acquire via AARP)")
        var localNode: UInt8?

        @Option(name: .long, help: "AppleTalk network number (default: 65280/0xFF00)")
        var network: UInt16 = AFPServerConfig.Defaults.network

        @Flag(name: .long, help: "Read-only mode (no writes allowed)")
        var readOnly: Bool = false

        @Flag(name: .long, help: "Advertise shared volume(s) as native Time Machine AFP target(s) via Bonjour (_adisk._tcp)")
        var timeMachine: Bool = false

        @Option(name: .long, help: "Optional maximum size cap per volume in megabytes (enforced on writes and reported in FPGetVolParms)")
        var quotaMB: UInt64?

        @Option(name: .long, help: "Optional username for authenticated AFP login (enables password UAMs and FPChangePassword). Set its password in AFTERTALK_SERVER_PASSWORD")
        var authUser: String?

        private var authPassword: String {
            ProcessInfo.processInfo.environment["AFTERTALK_SERVER_PASSWORD"] ?? ""
        }

        @Flag(name: .long, help: "Disable guest login (requires --auth-user)")
        var noGuest: Bool = false

        @Flag(name: .long, help: "Let guests change files on every share that is not read-only (default: guests can only read)")
        var guestWrite: Bool = false

        @Flag(inversion: .prefixedNo, help: "Allow authenticated users to change passwords via FPChangePassword (default: --allow-change-password)")
        var allowChangePassword: Bool = AFPServerConfig.Defaults.allowChangePassword

        @Option(name: .long, help: "Optional login greeting returned via FPGetSrvrMsg")
        var loginMessage: String?

        @Option(name: .long, help: "Minimum password length in bytes enforced on FPChangePassword (0 = no minimum)")
        var minPasswordLength: Int = AFPServerConfig.Defaults.minimumPasswordLength

        @Flag(name: .long, help: "Reject changing to the identical password via FPChangePassword (-5040)")
        var disallowSamePassword: Bool = AFPServerConfig.Defaults.disallowSamePassword

        @Option(name: .long, help: "Per-volume legacy free-space cap for System 7 / Mac OS 8–9: none, 2gb, or 4gb (default: none)")
        var legacyVolumeCap: String = AFPLegacyVolumeSizeCap.none.rawValue

        @Option(name: .long, help: "Per-transport UAM security policy preset: uniform (all, but no unencrypted passwords on TCP), all, strict-tcp (DHX2 only on TCP), or modern-tcp (DHX2 and DHCAST128 on TCP) (default: uniform)")
        var uamPolicy: String = "uniform"

        @Option(
            name: .customLong("appletalk-uams"),
            help: "Comma-separated UAMs allowed on AppleTalk (LocalTalk/EtherTalk), e.g. guest,cleartext,2way,dhcast128,dhx2"
        )
        var appletalkUAMs: String?

        @Option(
            name: .customLong("tcp-uams"),
            help: "Comma-separated UAMs allowed on AFP-over-TCP (DSI), e.g. dhx2 or dhx2,dhcast128"
        )
        var tcpUAMs: String?

        @Option(name: .long, help: "Classic Mac filename script encoding for AFP 1.1–2.x: macroman or shift-jis (default: macroman)")
        var macEncoding: String = MacScriptEncoding.macRoman.rawValue

        @Option(name: .long, help: "Host filename Unicode normalization: nfc, nfd, or preserve (default: nfc)")
        var unicodeNormalization: String = AFPUnicodeNormalization.nfc.rawValue

        @Flag(name: .long, help: "Enable Fix-a-Fork automatic HFS Type/Creator restoration for files lacking persisted FinderInfo")
        var fixAFork: Bool = false

        /// Access for every one of `volumes`. It is always explicit, because `AFPVolumeAccess` by itself
        /// lets guests change files.
        private static func volumeAccess(
            for volumes: [any AFPServerVolume],
            guestWrite: Bool
        ) -> [UInt16: AFPVolumeAccess] {
            var access: [UInt16: AFPVolumeAccess] = [:]
            for volume in volumes {
                access[volume.volumeID] = AFPVolumeAccess(guestReadOnly: !guestWrite || volume.isReadOnly)
            }
            return access
        }

        private func resolveLegacyVolumeCap() throws -> AFPLegacyVolumeSizeCap {
            guard let parsed = AFPLegacyVolumeSizeCap.parse(legacyVolumeCap) else {
                throw ValidationError("Invalid --legacy-volume-cap '\(legacyVolumeCap)'. Expected 'none', '2gb', or '4gb'.")
            }
            return parsed
        }

        private func resolveMacEncoding() throws -> MacScriptEncoding {
            guard let parsed = MacScriptEncoding.parse(macEncoding) else {
                throw ValidationError("Invalid --mac-encoding '\(macEncoding)'. Expected 'macroman' or 'shift-jis'.")
            }
            return parsed
        }

        private func resolveUnicodeNormalization() throws -> AFPUnicodeNormalization {
            guard let parsed = AFPUnicodeNormalization.parse(unicodeNormalization) else {
                throw ValidationError("Invalid --unicode-normalization '\(unicodeNormalization)'. Expected 'nfc', 'nfd', or 'preserve'.")
            }
            return parsed
        }

        private func resolveTransportUAMPolicy() throws -> AFPTransportUAMPolicy {
            guard var policy = AFPTransportUAMPolicy.preset(named: uamPolicy) else {
                throw ValidationError("Invalid --uam-policy '\(uamPolicy)'. Expected 'uniform', 'all', 'strict-tcp', or 'modern-tcp'.")
            }
            if let rawAT = appletalkUAMs {
                let tokens = rawAT.split(separator: ",").map(String.init)
                guard let parsed = AFPTransportUAMPolicy.parseUAMList(tokens) else {
                    throw ValidationError("Invalid --appletalk-uams '\(rawAT)'. Use guest, cleartext, randnum, 2way, dhcast128, dhx2.")
                }
                policy.localTalkUAMs = parsed
                policy.etherTalkUAMs = parsed
            }
            if let rawTCP = tcpUAMs {
                let tokens = rawTCP.split(separator: ",").map(String.init)
                guard let parsed = AFPTransportUAMPolicy.parseUAMList(tokens) else {
                    throw ValidationError("Invalid --tcp-uams '\(rawTCP)'. Use guest, cleartext, randnum, 2way, dhcast128, dhx2.")
                }
                policy.tcpUAMs = parsed
            }
            return policy
        }

        /// The `--proxy-volume` settings with passwords from the environment.
        ///
        /// A URL that contains a password is refused, because every local user can read it in the
        /// process list. The error does not repeat the URL for the same reason.
        private func proxyConfigs() throws -> [RemoteAFPProxyConfig] {
            let environment = ProcessInfo.processInfo.environment
            return try proxyVolume.enumerated().map { index, rawProxy in
                let number = index + 1
                var config: RemoteAFPProxyConfig
                do {
                    config = try RemoteAFPProxyConfig.parse(rawProxy)
                } catch {
                    throw ValidationError("Invalid --proxy-volume number \(number): \(error.localizedDescription)")
                }
                guard config.password == nil, config.volumePassword == nil else {
                    throw ValidationError(
                        "--proxy-volume number \(number) contains a password. Set AFTERTALK_PROXY_PASSWORD or AFTERTALK_PROXY_VOLUME_PASSWORD instead."
                    )
                }
                /// The first volume uses the plain name, later ones add their number.
                func secret(_ name: String) -> String? {
                    environment[number == 1 ? name : "\(name)_\(number)"]
                }
                if !config.isGuest { config.password = secret("AFTERTALK_PROXY_PASSWORD") }
                config.volumePassword = secret("AFTERTALK_PROXY_VOLUME_PASSWORD")
                return config
            }
        }

        func validate() throws {
            if volume.isEmpty && image.isEmpty && proxyVolume.isEmpty {
                throw ValidationError("At least one --volume, --image, or --proxy-volume is required")
            }
            _ = try proxyConfigs()

            let transportMode: String
            if serialDevice != nil || (interface.map { TashTalkConstants.isTashTalkInterface($0) } ?? false) {
                transportMode = "tashtalk"
            } else if ltoudp {
                transportMode = "ltoudp"
            } else {
                transportMode = transport.lowercased()
            }
            if transportMode != "ethertalk" && transportMode != "ltoudp" && transportMode != "tashtalk" && transportMode != "tcp" {
                throw ValidationError("Invalid transport. Use 'ethertalk', 'ltoudp', 'tashtalk', or 'tcp'.")
            }
            if transportMode == "ltoudp", !LToUDPConstants.isMulticastGroup(ltoudpGroup) {
                throw ValidationError(
                    "--ltoudp-group '\(ltoudpGroup)' is not a multicast address (224.0.0.0 to 239.255.255.255). The standard group is \(LToUDPConstants.defaultMulticastGroup)."
                )
            }
            if let authUser, !authUser.isEmpty, authPassword.isEmpty {
                throw ValidationError("--auth-user '\(authUser)' needs a non-empty password in AFTERTALK_SERVER_PASSWORD.")
            }
            if guestWrite && (noGuest || readOnly) {
                throw ValidationError("--guest-write cannot be combined with --no-guest or --read-only.")
            }
            if noGuest && authUser == nil {
                throw ValidationError("--no-guest requires --auth-user to be set.")
            }
            if timeMachine && (readOnly || volume.isEmpty) {
                throw ValidationError("--time-machine requires at least one writable --volume and cannot be combined with --read-only.")
            }
            if let quotaMB, quotaMB == 0 {
                throw ValidationError("--quota-mb must be a positive integer.")
            }
            _ = try resolveLegacyVolumeCap()
            _ = try resolveMacEncoding()
            _ = try resolveUnicodeNormalization()
            _ = try resolveTransportUAMPolicy()
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let logger = Logger(label: "com.codebutler.aftertalk.serve")

            let resolvedCap = try resolveLegacyVolumeCap()
            let resolvedMacEncoding = try resolveMacEncoding()
            let resolvedNormalization = try resolveUnicodeNormalization()
            let resolvedUAMPolicy = try resolveTransportUAMPolicy()

            // Parse volume specs
            var volumes: [any AFPServerVolume] = []
            var volumeID: UInt16 = 1

            for spec in volume {
                let parts = spec.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else {
                    throw ValidationError("Invalid --volume '\(spec)'. Expected local_path:VolumeName.")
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
                    throw ValidationError("The --volume folder does not exist or is not a folder: \(localPath)")
                }

                let vol = LocalFilesystemVolume(
                    name: volumeName,
                    volumeID: volumeID,
                    rootPath: url,
                    readOnly: readOnly,
                    isTimeMachineTarget: timeMachine,
                    quotaMegabytes: quotaMB,
                    legacyVolumeSizeCap: resolvedCap,
                    macEncoding: resolvedMacEncoding,
                    unicodeNormalization: resolvedNormalization,
                    autoRestoreTypeCreator: fixAFork
                )
                volumes.append(vol)
                volumeID += 1

                let quotaDesc = quotaMB.map { ", quota=\($0) MB" } ?? ""
                let tmDesc = timeMachine ? ", Time Machine" : ""
                let capDesc = resolvedCap != .none ? ", cap=\(resolvedCap.rawValue)" : ""
                let fixDesc = fixAFork ? ", Fix-a-Fork" : ""
                logger.info("Volume: \(volumeName) -> \(url.path)\(tmDesc)\(quotaDesc)\(capDesc)\(fixDesc)")
            }

            for rawImageSpec in image {
                let (imagePath, explicitName) = AFPVolumeFactory.parseImageSpec(rawImageSpec)
                do {
                    let diskVol = try AFPVolumeFactory.makeDiskImageVolume(
                        at: imagePath,
                        volumeID: volumeID,
                        name: explicitName
                    )
                    volumes.append(diskVol)
                    volumeID += 1
                    logger.info("Disk Image Volume (Read-Only): \(diskVol.name) -> \(imagePath) [\(diskVol.containerFormat.rawValue)]")
                } catch {
                    throw ValidationError("Could not open the disk image '\(rawImageSpec)': \(error.localizedDescription)")
                }
            }

            for config in try proxyConfigs() {
                var proxyCfg = config
                if readOnly {
                    proxyCfg.isReadOnly = true
                }
                let proxyVol = RemoteAFPProxyVolume(
                    config: proxyCfg,
                    volumeID: volumeID,
                    forceReadOnly: readOnly || proxyCfg.isReadOnly,
                    legacyVolumeSizeCap: resolvedCap,
                    macEncoding: resolvedMacEncoding,
                    unicodeNormalization: resolvedNormalization
                )
                volumes.append(proxyVol)
                volumeID += 1
                let roDesc = proxyVol.isReadOnly ? " (Read-Only)" : ""
                let capDesc = resolvedCap != .none ? ", cap=\(resolvedCap.rawValue)" : ""
                logger.info("Bridged Remote AFP Volume\(roDesc): \(proxyVol.name) -> \(proxyCfg.formattedURL(includeCredentials: false))\(capDesc)")
            }

            let users = AFPServerConfig.makeUsers(
                username: authUser,
                password: authPassword,
                canChangePassword: allowChangePassword
            )

            let isTCPOnly = tcpOnly || transport.lowercased() == "tcp"
            // Time Machine over AFP requires AFP-over-TCP (DSI) + Bonjour (_adisk._tcp).
            let enableTCP = tcp || isTCPOnly || timeMachine
            let enableAppleTalk = !isTCPOnly
            let effectiveTCPPort = tcpPort
            if timeMachine && noBonjour {
                logger.warning("--time-machine set with --no-bonjour: _adisk._tcp Bonjour discovery is disabled.")
            }

            let useTashTalk = enableAppleTalk && (
                serialDevice != nil
                || transport.lowercased() == "tashtalk"
                || (interface.map { TashTalkConstants.isTashTalkInterface($0) } ?? false)
            )
            let useLToUDP = enableAppleTalk && !useTashTalk && (ltoudp || transport.lowercased() == "ltoudp")
            let tashTalkDevice: String
            if useTashTalk {
                let rawDev = serialDevice ?? interface ?? TashTalkConstants.autoDeviceToken
                let trimmed = rawDev.trimmingCharacters(in: .whitespacesAndNewlines)
                tashTalkDevice = TashTalkConstants.isAutoSpec(trimmed)
                    ? TashTalkConstants.autoDeviceToken
                    : (TashTalkConstants.parseSpec(trimmed) ?? trimmed)
            } else {
                tashTalkDevice = ""
            }

            let interfaceName: String
            if !enableAppleTalk {
                interfaceName = ""
            } else if useTashTalk {
                interfaceName = TashTalkConstants.interfaceString(device: tashTalkDevice)
            } else if useLToUDP {
                interfaceName = LToUDPConstants.interfaceString(group: ltoudpGroup, port: ltoudpPort)
            } else {
                interfaceName = interface ?? NetworkInterfaces.defaultEthernetInterface()
            }

            if enableAppleTalk && enableTCP {
                logger.info("Starting AFP server '\(name)' on \(interfaceName) + TCP \(tcpHost):\(effectiveTCPPort)...")
            } else if enableTCP {
                logger.info("Starting AFP server '\(name)' on TCP \(tcpHost):\(effectiveTCPPort)...")
            } else {
                logger.info("Starting AFP server '\(name)' on \(interfaceName)...")
            }

            do {
                let config = AFPServerConfig.build(
                    serverName: name,
                    interface: interfaceName,
                    localNode: localNode ?? AFPServerConfig.Defaults.localNode,
                    network: network,
                    enableAppleTalk: enableAppleTalk,
                    enableTCP: enableTCP,
                    tcpHost: tcpHost,
                    tcpPort: effectiveTCPPort,
                    enableBonjour: !noBonjour,
                    enableSLP: !noSLP,
                    transportUAMPolicy: resolvedUAMPolicy,
                    macEncoding: resolvedMacEncoding,
                    unicodeNormalization: resolvedNormalization,
                    allowGuest: !noGuest,
                    users: users,
                    allowChangePassword: allowChangePassword,
                    minimumPasswordLength: minPasswordLength,
                    disallowSamePassword: disallowSamePassword,
                    loginMessage: loginMessage ?? AFPServerConfig.Defaults.loginMessage,
                    volumeAccess: Self.volumeAccess(for: volumes, guestWrite: guestWrite),
                    volumeStateDirectory: AFPVolumeStateStore.defaultDirectory
                )

                let ioFactory: (@Sendable () throws -> any AppleTalkDatagramIO)?
                if useTashTalk {
                    let dev = tashTalkDevice
                    let preferred = localNode
                    ioFactory = { TashTalkService(devicePath: dev, isServerNode: true, preferredNode: preferred) }
                } else if useLToUDP {
                    let group = ltoudpGroup
                    let port = ltoudpPort
                    let preferred = localNode
                    ioFactory = { LToUDPService(group: group, port: port, isServerNode: true, preferredNode: preferred) }
                } else {
                    ioFactory = nil
                }

                let server = try await AFPServerCore(
                    config: config,
                    volumes: volumes,
                    ioFactory: ioFactory
                )

                logger.info("Server started. Press Ctrl+C to stop.")
                if enableAppleTalk {
                    logger.info("Server should appear in Chooser as '\(name)'")
                }
                if enableTCP {
                    let ips = DSINetworkAddressHelper.localIPv4Addresses()
                    let hostHint = ips.first ?? "127.0.0.1"
                    logger.info("AFP-over-TCP (DSI) listening on \(hostHint):\(effectiveTCPPort)")
                }

                // Graceful SIGINT/SIGTERM shutdown via DispatchSource
                let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
                let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                signal(SIGINT, SIG_IGN)
                signal(SIGTERM, SIG_IGN)

                let stopLock = NSLock()
                nonisolated(unsafe) var stopping = false
                let stopHandler: @Sendable () -> Void = {
                    let shouldStop = stopLock.withLock {
                        if stopping { return false }
                        stopping = true
                        return true
                    }
                    guard shouldStop else { return }
                    Task {
                        await server.stop()
                    }
                }
                sigInt.setEventHandler(handler: stopHandler)
                sigTerm.setEventHandler(handler: stopHandler)
                sigInt.resume()
                sigTerm.resume()

                try await CLIServerTelemetry.withHeartbeat {
                    try await server.start()
                }

                sigInt.cancel()
                sigTerm.cancel()
                signal(SIGINT, SIG_DFL)
                signal(SIGTERM, SIG_DFL)
            } catch {
                // Printed to standard error: log messages only appear with --log-level.
                Self.exit(withError: error)
            }
        }
    }
}
