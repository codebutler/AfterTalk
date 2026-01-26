// Logger+Extensions.swift
// Shared
//
// Logging extensions for AfterTalk

import Foundation
import Logging

// MARK: - Debug Network Traffic

private let hexDumpLogger = Logging.Logger(label: "com.codebutler.aftertalk.hexdump")

/// Print hex dump to stdout if debug mode is enabled
public func debugHexDump(_ label: String, _ data: Data) {
    hexDumpLogger.trace("[\(label)] \(data.count) bytes:\n\(data.hexDump(bytesPerLine: 16, maxLines: 50))")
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
