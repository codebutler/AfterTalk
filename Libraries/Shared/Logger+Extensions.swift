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
    /// Format data as a hex dump for logging (slice-safe, O(N))
    public func hexDump(bytesPerLine: Int = 16, maxLines: Int = 10) -> String {
        guard bytesPerLine > 0, maxLines > 0, !isEmpty else { return "" }

        var result = ""
        var offset = 0
        var lineCount = 0

        while offset < count && lineCount < maxLines {
            let lineStart = startIndex + offset
            let lineLen = Swift.min(bytesPerLine, count - offset)
            let lineEnd = lineStart + lineLen
            let lineData = self[lineStart..<lineEnd]

            // Offset
            result += String(format: "%04x: ", offset)

            // Hex bytes
            for byte in lineData {
                result += String(format: "%02x ", byte)
            }

            // Padding if short line
            if lineLen < bytesPerLine {
                result += String(repeating: "   ", count: bytesPerLine - lineLen)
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

            offset += lineLen
            lineCount += 1
        }

        if offset < count {
            result += "... (\(count - offset) more bytes)\n"
        }

        return result
    }
}
