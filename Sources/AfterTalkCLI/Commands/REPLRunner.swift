// REPLRunner.swift
// AfterTalkCLI
//
// REPL execution and terminal helpers for the AFP CLI

import ArgumentParser
import AppleTalkCore
import Dispatch
import Foundation
import Logging
import AFPProtocol
import AFPSession
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Terminal Helpers

enum TerminalHelpers {
    /// Dedicated serial GCD queue for blocking `STDIN_FILENO` reads (`read`, `readLine`, `LineNoise.getLine`)
    /// so interactive CLI input and Tab-completion callbacks never occupy Swift's cooperative thread pool.
    static let stdinQueue = DispatchQueue(label: "com.codebutler.aftertalk.cli.stdin", qos: .userInteractive)

    /// Read a line from stdin off Swift's cooperative thread pool.
    static func readLineAsync(strippingNewline: Bool = true) async -> String? {
        await withCheckedContinuation { continuation in
            stdinQueue.async {
                continuation.resume(returning: readLine(strippingNewline: strippingNewline))
            }
        }
    }

    /// Read a password without echo off Swift's cooperative thread pool.
    static func readPasswordAsync() async -> String? {
        await withCheckedContinuation { continuation in
            stdinQueue.async {
                continuation.resume(returning: readPassword())
            }
        }
    }

    /// Read a single password line from stdin (`--password-stdin`) off Swift's cooperative thread pool.
    static func readPasswordFromStdinAsync() async -> String? {
        await withCheckedContinuation { continuation in
            stdinQueue.async {
                continuation.resume(returning: readPasswordFromStdin())
            }
        }
    }

    /// Read password without echo (supports UTF-8 and restores terminal on Ctrl+C / EOF)
    static func readPassword() -> String? {
        guard isatty(STDIN_FILENO) != 0 else {
            return readLine()
        }

        let oldSettings = enableRawMode()
        defer { restoreTerminal(oldSettings) }

        var bytes: [UInt8] = []
        while true {
            guard let byte = readByte() else { break }
            if byte == 3 {  // Ctrl+C (ETX)
                restoreTerminal(oldSettings)
                print("")
                return nil
            } else if byte == 4 && bytes.isEmpty {  // Ctrl+D (EOT)
                print("")
                return nil
            } else if byte == 10 || byte == 13 {  // Enter
                print("")
                break
            } else if byte == 127 || byte == 8 {  // Backspace
                // Drop last UTF-8 scalar cleanly
                while let last = bytes.popLast(), (last & 0xC0) == 0x80 {}
            } else if byte >= 32 {
                bytes.append(byte)
            }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// Read a single password line from stdin (for --password-stdin)
    static func readPasswordFromStdin() -> String? {
        guard let line = readLine(strippingNewline: true) else {
            return nil
        }
        return line.hasSuffix("\r") ? String(line.dropLast()) : line
    }

    private static func enableRawMode() -> termios {
        var oldSettings = termios()
        tcgetattr(STDIN_FILENO, &oldSettings)
        var newSettings = oldSettings
        PlatformFactory.disableTerminalEcho(&newSettings)
        #if os(Linux)
        newSettings.c_lflag &= ~UInt32(ICANON | ISIG)
        #else
        newSettings.c_lflag &= ~UInt(ICANON | ISIG)
        #endif
        tcsetattr(STDIN_FILENO, TCSANOW, &newSettings)
        return oldSettings
    }

    private static func restoreTerminal(_ settings: termios) {
        var settings = settings
        tcsetattr(STDIN_FILENO, TCSANOW, &settings)
    }

    private static func readByte() -> UInt8? {
        var char: UInt8 = 0
        let result = read(STDIN_FILENO, &char, 1)
        return result == 1 ? char : nil
    }
}

// MARK: - Command Helpers

enum REPLRunner {
    /// Execute a CLI command
    static func executeCommand(_ input: String, state: CLIState) async throws -> Bool {
        let parts = parseCommandLine(input)
        guard !parts.isEmpty else { return true }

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
        } catch is REPLExit {
            return false
        } catch is CleanExit {
            // Help was requested and already printed by ArgumentParser
        } catch {
            // Always propagate errors so --command mode exits non-zero and interactive REPL handles them properly
            // Without the "Error: " that whoever reports the error puts in front.
            var message = REPLCommands.Root.fullMessage(for: error)
            if message.hasPrefix("Error: ") { message.removeFirst("Error: ".count) }
            if !message.isEmpty {
                throw CLIError.commandFailed(message)
            }
            throw error
        }

        return true
    }

    /// Parse command line respecting single/double quotes and backslash escapes
    static func parseCommandLine(_ input: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuote = false
        var quoteChar: Character = "\""
        var escaping = false

        for char in input {
            if escaping {
                current.append(char)
                escaping = false
                continue
            }
            if inQuote {
                if quoteChar == "\"" && char == "\\" {
                    escaping = true
                } else if char == quoteChar {
                    inQuote = false
                } else {
                    current.append(char)
                }
            } else {
                if char == "\\" {
                    escaping = true
                } else if char == "\"" || char == "'" {
                    inQuote = true
                    quoteChar = char
                } else if char == " " || char == "\t" {
                    if !current.isEmpty {
                        parts.append(current)
                        current = ""
                    }
                } else {
                    current.append(char)
                }
            }
        }

        if escaping {
            current.append("\\")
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
            // Complete command names - dynamically get from ArgumentParser config
            let commands = REPLCommands.Root.configuration.subcommands.compactMap {
                $0.configuration.commandName
            }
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

        case "ls", "cat", "get", "rm", "mv", "settype", "size", "resdump", "stat":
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
                _ = fm.fileExists(atPath: fullPath, isDirectory: &isDir)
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
    static func isRecoverableError(_ error: any Error) -> Bool {
        // CLIError and AFPSessionError are recoverable (user errors)
        if error is CLIError || error is AFPSessionError {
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
                    AFPResultCode.callNotSupported.rawValue,    // -5024: Call not supported (e.g. read-only user store)
                    AFPResultCode.cantMove.rawValue,            // -5005: Can't move
                    AFPResultCode.cantRename.rawValue,          // -5028: Can't rename
                    AFPResultCode.pwdSameErr.rawValue,          // -5040: New password same as old
                    AFPResultCode.pwdTooShortErr.rawValue,      // -5041: New password too short
                    AFPResultCode.pwdExpiredErr.rawValue,       // -5042: Password expired
                    AFPResultCode.pwdNeedsChangeErr.rawValue,   // -5045: Password needs change
                ]
                return recoverableCodes.contains(code)

            case .notConnected, .connectionFailed, .protocolError, .unsupportedVersion, .unsupportedUAM, .authenticationFailed, .cleartextPasswordRequired:
                // These are unrecoverable - session is broken
                return false

            case .nameNotSupported, .readOnlyMode:
                // A name that the server can't have, or a write in read-only mode - recoverable
                return true
            }
        }

        // Any other error type is considered unrecoverable
        return false
    }
}
