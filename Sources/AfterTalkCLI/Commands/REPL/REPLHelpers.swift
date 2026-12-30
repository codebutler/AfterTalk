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

/// Volume password from the environment, which unlike a command-line option other users cannot see.
enum AFPVolumePasswordEnvironment {
    /// `AFTERTALK_VOLUME_PASSWORD`, only for volumes that the server marks as password protected.
    static func value(ifNeeded hasPassword: Bool) -> String? {
        hasPassword ? ProcessInfo.processInfo.environment["AFTERTALK_VOLUME_PASSWORD"] : nil
    }
}
