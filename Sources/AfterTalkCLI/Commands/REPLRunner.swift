// REPLRunner.swift
// AfterTalkCLI
//
// REPL execution and terminal helpers for the AFP CLI

import ArgumentParser
import AppleTalkCore
import Dispatch
import Foundation
import Utilities
import Logging
import AFPProtocol
import AFPSession
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Terminal Helpers

/// Reads from the terminal without blocking Swift's thread pool.
enum TerminalHelpers {
    /// Dedicated serial GCD queue for blocking `STDIN_FILENO` reads (`read`, `readLine`, `LineNoise.getLine`)
    /// so interactive CLI input and Tab-completion callbacks never occupy Swift's cooperative thread pool.
    static let stdinQueue = DispatchQueue(label: "com.codebutler.aftertalk.cli.stdin", qos: .userInteractive)

    /// The next line of standard input, or `nil` at its end. Blocks.
    ///
    /// Swift's `readLine` holds C's lock on `stdin` while it waits, and both `fflush(nil)` and the end of
    /// the program wait for that lock. So this reads without C's buffer. It takes one byte at a time, to
    /// leave the lines after this one to whoever reads next.
    static func nextLine(strippingNewline: Bool = true) -> String? {
        var line: [UInt8] = []
        var byte: UInt8 = 0
        while line.last != UInt8(ascii: "\n") {
            let count = read(STDIN_FILENO, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { break }
            line.append(byte)
        }
        if line.isEmpty { return nil }
        if strippingNewline, line.last == UInt8(ascii: "\n") {
            line.removeLast()
            if line.last == UInt8(ascii: "\r") { line.removeLast() }
        }
        return String(decoding: line, as: UTF8.self)
    }

    /// Read a line from stdin off Swift's cooperative thread pool.
    static func readLineAsync(strippingNewline: Bool = true) async -> String? {
        await withCheckedContinuation { continuation in
            stdinQueue.async {
                continuation.resume(returning: nextLine(strippingNewline: strippingNewline))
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
            return nextLine()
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
        guard let line = nextLine() else {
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

/// Runs one line typed into `aft afp connect`, and completes names in it.
enum REPLRunner {
    /// Puts `--` in front of the first negative number. ArgumentParser would take it for options, and
    /// resource IDs are often negative (`resdump "Some App" icl8 -16455`).
    static func protectingNegativeNumbers(_ words: [String]) -> [String] {
        guard !words.contains("--"),
              let index = words.firstIndex(where: { $0.hasPrefix("-") && Int($0) != nil }) else { return words }
        return Array(words[..<index]) + ["--"] + Array(words[index...])
    }

    /// Execute a CLI command
    static func executeCommand(_ input: String, state: CLIState) async throws -> Bool {
        let parts = parseCommandLine(input)
        guard !parts.isEmpty else { return true }

        // Set state for commands to access
        REPLCommands.currentState.withLock { $0 = state }

        // Use ArgumentParser's built-in dispatch
        do {
            var cmd = try REPLCommands.Root.parseAsRoot(protectingNegativeNumbers(parts))
            // Before, for a command that changes the volume, and after, for one that lists a folder first.
            state.forgetCompletions()
            defer { if !(cmd is Ls) { state.forgetCompletions() } }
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
            // `--help` after a command arrives here too. It is an answer, not a failure.
            if REPLCommands.Root.exitCode(for: error) == .success {
                print(REPLCommands.Root.fullMessage(for: error))
                return true
            }
            // Always propagate errors so --command mode exits non-zero and interactive REPL handles them properly
            // Without the "Error: " that whoever reports the error puts in front.
            var message = REPLCommands.Root.fullMessage(for: error)
            if message.hasPrefix("Error: ") { message.removeFirst("Error: ".count) }
            if !message.isEmpty {
                throw REPLCommandError(message: message, cause: error)
            }
            throw error
        }

        return true
    }

    /// Parse command line respecting single/double quotes and backslash escapes.
    ///
    /// Outside single quotes `\u{d}` stands for the character with that hexadecimal number, a carriage
    /// return here, as in the name of every folder icon file (`Icon\u{d}`).
    static func parseCommandLine(_ input: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuote = false
        var quoteChar: Character = "\""
        var escaping = false

        var index = input.startIndex
        while index < input.endIndex {
            let char = input[index]
            defer { index = input.index(after: index) }
            if escaping {
                escaping = false
                if let (scalar, last) = escapedScalar(in: input, at: index) {
                    current.unicodeScalars.append(scalar)
                    index = last
                } else {
                    current.append(char)
                }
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

    /// Reads `u{1b}`, which begins at `start`, after a backslash.
    /// - Returns: The character, and the position of the closing brace.
    private static func escapedScalar(in text: String, at start: String.Index) -> (Unicode.Scalar, String.Index)? {
        guard text[start...].hasPrefix("u{"), let end = text[start...].firstIndex(of: "}"),
              let value = UInt32(text[text.index(start, offsetBy: 2)..<end], radix: 16),
              let scalar = Unicode.Scalar(value) else { return nil }
        return (scalar, end)
    }

    /// Tab completion callback
    /// LineNoise expects full line replacements, not partial completions
    static func completions(for buffer: String, state: CLIState) -> [String] {
        completions(for: buffer) { state.completeRemotePath($0, directoriesOnly: $1) }
    }

    /// - Parameter remotePaths: the paths on the server that begin with the given text, folders only or not.
    static func completions(
        for buffer: String, remotePaths: (_ partial: String, _ directoriesOnly: Bool) -> [String]
    ) -> [String] {
        // The line before the word at the cursor is kept as it was typed, with its quotes.
        let (typedPrefix, partial) = splitLastArgument(buffer)
        let precedingWords = parseCommandLine(typedPrefix)

        guard let command = precedingWords.first?.lowercased() else {
            // Complete command names - dynamically get from ArgumentParser config
            let commands = REPLCommands.Root.configuration.subcommands.compactMap {
                $0.configuration.commandName
            }
            return commands.filter { $0.hasPrefix(partial) }
        }

        let matches: [String]
        switch command {
        case "cd":
            // Complete directories only
            matches = remotePaths(partial, true)

        case "ls", "cat", "get", "rm", "mv", "settype", "size", "resdump", "stat", "detecttype":
            // Complete files and directories
            matches = remotePaths(partial, false)

        case "put", "ldetecttype":
            // Complete local files
            matches = completeLocalPath(partial)

        default:
            return []
        }

        // Return full lines by prepending the line prefix to each completion
        return matches.map { typedPrefix + quotedArgument($0) }
    }

    /// Splits `buffer` into the text before the word at the cursor, unchanged, and that word without its
    /// quotes and escapes. Follows the same rules as ``parseCommandLine(_:)``.
    static func splitLastArgument(_ buffer: String) -> (prefix: String, word: String) {
        var wordStart = buffer.endIndex
        var isInWord = false
        var quote: Character?
        var isEscaped = false
        for index in buffer.indices {
            let char = buffer[index]
            if isEscaped {
                isEscaped = false
                continue
            }
            if quote == nil, char == " " || char == "\t" {
                isInWord = false
                wordStart = buffer.endIndex
                continue
            }
            if !isInWord {
                isInWord = true
                wordStart = index
            }
            if let openQuote = quote {
                if char == openQuote {
                    quote = nil
                } else if char == "\\", openQuote == "\"" {
                    isEscaped = true
                }
            } else if char == "\\" {
                isEscaped = true
            } else if char == "\"" || char == "'" {
                quote = char
            }
        }
        let word = parseCommandLine(String(buffer[wordStart...])).first ?? ""
        return (String(buffer[..<wordStart]), word)
    }

    /// `argument` written so that ``parseCommandLine(_:)`` reads it back as one word.
    ///
    /// The terminal shows it, so characters that could drive the terminal are written as `\u{1b}`.
    static func quotedArgument(_ argument: String) -> String {
        var quoted = ""
        var needsQuotes = false
        for scalar in argument.unicodeScalars {
            let text = String(scalar)
            if text.sanitizedForDisplay() != text {
                quoted += "\\u{\(String(scalar.value, radix: 16))}"
                needsQuotes = true
            } else if scalar == "\\" || scalar == "\"" {
                quoted += "\\" + text
                needsQuotes = true
            } else {
                quoted += text
                if scalar == " " || scalar == "'" { needsQuotes = true }
            }
        }
        return needsQuotes ? "\"\(quoted)\"" : argument
    }

    /// Complete local file paths. The folder stays as it was typed.
    private static func completeLocalPath(_ partial: String) -> [String] {
        let fm = FileManager.default
        let nameStart = partial.lastIndex(of: "/").map { partial.index(after: $0) } ?? partial.startIndex
        let typedFolder = String(partial[..<nameStart])
        let namePrefix = String(partial[nameStart...])
        let folder = typedFolder.isEmpty
            ? fm.currentDirectoryPath : (typedFolder as NSString).expandingTildeInPath

        guard let contents = try? fm.contentsOfDirectory(atPath: folder) else {
            return []
        }

        return contents
            .filter { $0.hasPrefix(namePrefix) }
            .sorted()
            .map { name in
                var isDir: ObjCBool = false
                let fullPath = (folder as NSString).appendingPathComponent(name)
                _ = fm.fileExists(atPath: fullPath, isDirectory: &isDir)
                return typedFolder + (isDir.boolValue ? name + "/" : name)
            }
    }
}

// MARK: - Errors

/// A failed command: what to show, and the error that caused it.
struct REPLCommandError: LocalizedError {
    let message: String
    let cause: any Error

    var errorDescription: String? { message }
}
