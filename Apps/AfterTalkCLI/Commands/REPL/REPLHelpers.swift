// REPLHelpers.swift
// AfterTalkCLI
//
// Shared formatting utilities for REPL commands

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Formatting Helpers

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

    static func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes)"
        } else if bytes < 1024 * 1024 {
            return String(format: "%.1fK", Double(bytes) / 1024)
        } else if bytes < 1024 * 1024 * 1024 {
            return String(format: "%.1fM", Double(bytes) / (1024 * 1024))
        } else {
            return String(format: "%.1fG", Double(bytes) / (1024 * 1024 * 1024))
        }
    }

    static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func formatDateCompact(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}

// MARK: - String Extension

extension String {
    func leftPadding(toLength length: Int, withPad pad: String) -> String {
        let toPad = length - self.count
        if toPad <= 0 {
            return self
        }
        return String(repeating: pad, count: toPad) + self
    }

    /// Sanitize untrusted remote strings for terminal display by escaping C0/C1 control characters
    /// (including ESC and 8-bit CSI 0x9B) and Unicode bidirectional override/isolate controls.
    func sanitizedForDisplay() -> String {
        var result = ""
        result.reserveCapacity(self.count)
        for scalar in self.unicodeScalars {
            let value = scalar.value
            if value < 0x20 {
                // C0 control character: show as ^X (e.g., ^M for CR, ^[ for ESC)
                let letter = Character(UnicodeScalar(value + 0x40)!)
                result.append("^")
                result.append(letter)
            } else if value == 0x7F {
                result.append("^?")
            } else if (0x80...0x9F).contains(value) {
                // C1 control characters (including 0x9B 8-bit CSI)
                result.append(String(format: "\\x%02X", value))
            } else if (0x202A...0x202E).contains(value) ||
                      (0x2066...0x2069).contains(value) ||
                      value == 0x200E || value == 0x200F || value == 0x061C {
                // Unicode bidi control / spoofing characters
                result.append(String(format: "\\u{%04X}", value))
            } else {
                result.append(Character(scalar))
            }
        }
        return result
    }
}

