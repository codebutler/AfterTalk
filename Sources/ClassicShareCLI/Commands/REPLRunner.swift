// REPLRunner.swift
// ClassicShareCLI
//
// REPL execution and terminal helpers for the AFP CLI

import ArgumentParser
import AppleTalkCore
import Foundation
import Logging
import AFPProtocol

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
        PlatformFactory.disableTerminalEcho(&newSettings)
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

enum REPLRunner {
    /// Execute a CLI command
    static func executeCommand(_ input: String, state: CLIState) async throws -> Bool {
        let parts = parseCommandLine(input)
        guard let command = parts.first?.lowercased() else { return true }
        let args = Array(parts.dropFirst())

        // Handle built-in commands that don't go through ArgumentParser
        switch command {
        case "help", "?":
            if let subcommand = args.first {
                // Show help for specific command
                do {
                    _ = try REPLCommands.Root.parseAsRoot([subcommand, "--help"])
                } catch {
                    print(REPLCommands.Root.fullMessage(for: error))
                }
            } else {
                print(REPLCommands.Root.helpMessage())
            }
            return true

        case "quit", "exit":
            return false

        default:
            break
        }

        // Set state for commands to access
        REPLCommands.currentState = state

        // Use ArgumentParser's built-in dispatch
        do {
            var cmd = try REPLCommands.Root.parseAsRoot(parts)
            if var asyncCmd = cmd as? any AsyncParsableCommand {
                try await asyncCmd.run()
            } else {
                try cmd.run()
            }
        } catch is CleanExit {
            // Help was requested and already printed by ArgumentParser
        } catch {
            // ArgumentParser error or command error
            let message = REPLCommands.Root.fullMessage(for: error)
            if !message.isEmpty {
                print(message)
            } else {
                throw error
            }
        }

        return true
    }

    private static func printHelp(for commandName: String? = nil) {
        if let commandName = commandName {
            // Find the specific command and show its help
            if let subcommand = REPLCommands.Root.configuration.subcommands.first(where: {
                $0.configuration.commandName == commandName
            }) {
                print(subcommand.helpMessage())
            } else {
                print("Unknown command: \(commandName)")
            }
        } else {
            // Show all commands
            print("Commands:")
            for subcommand in REPLCommands.Root.configuration.subcommands {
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

            case .readOnlyMode:
                // User tried a write operation in read-only mode - recoverable
                return true
            }
        }

        // Any other error type is considered unrecoverable
        return false
    }
}
