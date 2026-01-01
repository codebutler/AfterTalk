// Logger+Extensions.swift
// Shared
//
// Logging extensions for ClassicShare

import Foundation
import os.log

// MARK: - Debug Network Traffic

/// Global flag to enable network traffic hex dumps to stdout
/// Using nonisolated(unsafe) since this is set once at startup before any concurrent access
public nonisolated(unsafe) var debugNetworkTraffic = false

/// Print hex dump to stdout if debug mode is enabled
public func debugHexDump(_ label: String, _ data: Data) {
    guard debugNetworkTraffic else { return }
    print("[\(label)] \(data.count) bytes:")
    print(data.hexDump(bytesPerLine: 16, maxLines: 50))
}

/// Logging subsystems
public enum LogSubsystem {
    public static let app = "com.classicshare.app"
    public static let fs = "com.classicshare.fs"
    public static let protocol_ = "com.classicshare.protocol"
}

/// Logging categories
public enum LogCategory {
    public static let general = "General"
    public static let connection = "Connection"
    public static let authentication = "Authentication"
    public static let volume = "Volume"
    public static let file = "File"
    public static let dsi = "DSI"
    public static let afp = "AFP"
}

/// Create a logger for a specific subsystem and category
public func makeLogger(subsystem: String = LogSubsystem.fs, category: String) -> Logger {
    return Logger(subsystem: subsystem, category: category)
}

// MARK: - Data Logging Extension

extension Data {
    /// Format data as a hex dump for logging
    public func hexDump(bytesPerLine: Int = 16, maxLines: Int = 10) -> String {
        var result = ""
        var offset = 0

        while offset < count && result.components(separatedBy: "\n").count <= maxLines {
            let lineStart = offset
            let lineEnd = Swift.min(offset + bytesPerLine, count)
            let lineData = self[lineStart..<lineEnd]

            // Offset
            result += String(format: "%04x: ", offset)

            // Hex bytes
            for byte in lineData {
                result += String(format: "%02x ", byte)
            }

            // Padding if short line
            if lineData.count < bytesPerLine {
                result += String(repeating: "   ", count: bytesPerLine - lineData.count)
            }

            // ASCII representation
            result += " |"
            for byte in lineData {
                if byte >= 32 && byte < 127 {
                    result += String(UnicodeScalar(byte))
                } else {
                    result += "."
                }
            }
            result += "|\n"

            offset += bytesPerLine
        }

        if offset < count {
            result += "... (\(count - offset) more bytes)\n"
        }

        return result
    }
}
