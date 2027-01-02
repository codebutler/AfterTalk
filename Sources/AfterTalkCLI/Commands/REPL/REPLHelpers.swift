// REPLHelpers.swift
// AfterTalkCLI
//
// CLI-specific utilities for REPL commands

import Foundation
import Utilities
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - CLI Helpers

/// What several commands of `aft afp connect` need.
enum REPLHelpers {
    /// Check if stdout is connected to an interactive terminal
    static func isInteractiveMode() -> Bool {
        isatty(STDOUT_FILENO) != 0
    }

    /// Construct path to macOS resource fork for a file (macOS only)
    static func resourceForkPath(for filePath: String) -> String {
        filePath + "/..namedfork/rsrc"
    }

    /// Get terminal width, defaulting to 80 if not available
    static func getTerminalWidth() -> Int {
        var ws = winsize()
        #if os(Linux)
        if ioctl(STDOUT_FILENO, UInt(TIOCGWINSZ), &ws) == 0 && ws.ws_col > 0 {
            return Int(ws.ws_col)
        }
        #else
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 {
            return Int(ws.ws_col)
        }
        #endif
        // Fallback to COLUMNS environment variable or default
        if let columns = ProcessInfo.processInfo.environment["COLUMNS"],
           let width = Int(columns), width > 0 {
            return width
        }
        return 80
    }

    // MARK: - Formatting (delegated to library)

    static func formatSize(_ bytes: Int64) -> String {
        SizeFormatter.format(bytes)
    }

    static func formatDate(_ date: Date) -> String {
        Utilities.DateFormatter.format(date)
    }

    static func formatDateCompact(_ date: Date) -> String {
        Utilities.DateFormatter.formatCompact(date)
    }
}

/// Password of an AFP volume. It is never a command-line option, which other local users can read.
enum AFPVolumePassword {
    /// `AFTERTALK_VOLUME_PASSWORD`, else a prompt when a terminal is attached. `nil` for a volume that
    /// the server does not mark as password protected.
    static func resolve(ifNeeded hasPassword: Bool) async throws -> String? {
        guard hasPassword else { return nil }
        if let password = ProcessInfo.processInfo.environment["AFTERTALK_VOLUME_PASSWORD"] { return password }
        guard isatty(STDIN_FILENO) != 0 else {
            throw CLIError.commandFailed("The volume needs a password. Set AFTERTALK_VOLUME_PASSWORD.")
        }
        FileHandle.standardOutput.write(Data("Volume password: ".utf8))
        guard let password = await TerminalHelpers.readPasswordAsync() else {
            throw CLIError.commandFailed("Cancelled.")
        }
        return password
    }
}
