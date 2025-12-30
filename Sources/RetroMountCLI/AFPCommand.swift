// main.swift
// RetroMountCLI
//
// AFP command-line client for Classic Mac OS file servers

import ArgumentParser
import Foundation
import LineNoise
import AFPProtocol
import Utilities

@main
struct AFPCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "afp",
        abstract: "AFP client for Classic Mac OS file servers"
    )

    @Option(name: [.customShort("H"), .long], help: "AFP server hostname or IP")
    var host: String

    @Option(name: .shortAndLong, help: "Port number (default: 548)")
    var port: UInt16 = 548

    @Option(name: .shortAndLong, help: "Username for authentication")
    var user: String?

    @Option(name: [.customShort("P"), .long], help: "Password")
    var pass: String?

    @Flag(name: .shortAndLong, help: "Connect as guest")
    var guest: Bool = false

    func run() async throws {
        let state = CLIState(host: host, port: port)

        // Connect
        print("Connecting to \(host):\(port)...")
        try await state.connect()
        print("Connected to \(await state.serverName)")

        // Authenticate
        if guest {
            print("Logging in as guest...")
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
            print("Logging in as \(username)...")
            try await state.login(username: username, password: password)
        } else {
            print("Logging in as guest...")
            try await state.loginGuest()
        }
        print("Logged in.")

        // List and select volume
        let volumes = try await state.getVolumes()
        if volumes.isEmpty {
            print("No volumes available.")
            await state.disconnect()
            return
        }

        print("\nAvailable volumes:")
        for (index, vol) in volumes.enumerated() {
            let passwordIndicator = vol.hasPassword ? " (password protected)" : ""
            print("  \(index + 1). \(vol.name)\(passwordIndicator)")
        }

        // Select volume
        let volumeIndex: Int
        if volumes.count == 1 {
            volumeIndex = 0
            print("\nAuto-selecting: \(volumes[0].name)")
        } else {
            print("\nSelect volume (1-\(volumes.count)): ", terminator: "")
            if let input = readLine(), let idx = Int(input), idx >= 1, idx <= volumes.count {
                volumeIndex = idx - 1
            } else {
                volumeIndex = 0
            }
        }

        let selectedVolume = volumes[volumeIndex]
        print("Opening volume: \(selectedVolume.name)")
        // Don't pass volume password - user authentication should be sufficient
        try await state.openVolume(selectedVolume.name, password: nil)
        print("Volume opened.\n")

        // Start REPL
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

        print("Type 'help' for available commands.\n")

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
            }
        }

        // Save history
        try? ln.saveHistory(toFile: historyPath)

        // Disconnect
        print("\nDisconnecting...")
        await state.disconnect()
        print("Goodbye.")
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

        switch command {
        case "help", "?":
            printHelp()

        case "quit", "exit":
            return false

        case "ls":
            let path = args.first
            try await CLICommands.ls(state: state, path: path)

        case "cd":
            guard let path = args.first else {
                print("Usage: cd <path>")
                return true
            }
            try await CLICommands.cd(state: state, path: path)

        case "get":
            guard let remotePath = args.first else {
                print("Usage: get <remote_file> [local_file]")
                return true
            }
            let localPath = args.count > 1 ? args[1] : nil
            try await CLICommands.get(state: state, remotePath: remotePath, localPath: localPath)

        case "put":
            guard let localPath = args.first else {
                print("Usage: put <local_file> [remote_file]")
                return true
            }
            let remotePath = args.count > 1 ? args[1] : nil
            try await CLICommands.put(state: state, localPath: localPath, remotePath: remotePath)

        default:
            print("Unknown command: \(command). Type 'help' for available commands.")
        }

        return true
    }

    private static func printHelp() {
        print("""
        Available commands:
          ls [path]              List directory contents
          cd <path>              Change directory
          get <remote> [local]   Download file
          put <local> [remote]   Upload file
          help                   Show this help
          quit                   Disconnect and exit
        """)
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
    static func completions(for buffer: String, state: CLIState) -> [String] {
        let parts = parseCommandLine(buffer)

        if parts.isEmpty || (parts.count == 1 && !buffer.hasSuffix(" ")) {
            // Complete command names
            let commands = ["ls", "cd", "get", "put", "help", "quit"]
            let prefix = parts.first ?? ""
            return commands.filter { $0.hasPrefix(prefix) }
        }

        guard let command = parts.first?.lowercased() else {
            return []
        }

        let partial = parts.count > 1 && !buffer.hasSuffix(" ") ? parts.last! : ""

        switch command {
        case "cd":
            // Complete directories only
            return state.completeRemotePath(partial, directoriesOnly: true)

        case "ls", "get":
            // Complete files and directories
            return state.completeRemotePath(partial, directoriesOnly: false)

        case "put":
            // Complete local files
            return completeLocalPath(partial)

        default:
            return []
        }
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
