// Formatting.swift
// Utilities
//
// Common formatting utilities for sizes, dates, and strings

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif

// MARK: - Size Formatting

public enum SizeFormatter {
    /// Format bytes as human-readable string (e.g., "1.5M", "2.3G")
    public static func format(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes)"
        } else if bytes < 1024 * 1024 {
            return "\((Double(bytes) / 1024).fixed(1))K"
        } else if bytes < 1024 * 1024 * 1024 {
            return "\((Double(bytes) / (1024 * 1024)).fixed(1))M"
        } else {
            return "\((Double(bytes) / (1024 * 1024 * 1024)).fixed(1))G"
        }
    }

    /// Format bytes with full unit names (e.g., "1.5 MB", "2.3 GB")
    public static func formatLong(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes) bytes"
        } else if bytes < 1024 * 1024 {
            return "\((Double(bytes) / 1024).fixed(1)) KB"
        } else if bytes < 1024 * 1024 * 1024 {
            return "\((Double(bytes) / (1024 * 1024)).fixed(1)) MB"
        } else {
            return "\((Double(bytes) / (1024 * 1024 * 1024)).fixed(1)) GB"
        }
    }

    /// Format transfer speed (bytes per second)
    public static func formatSpeed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond < 1024 {
            return "\(bytesPerSecond.fixed(0)) B/s"
        } else if bytesPerSecond < 1024 * 1024 {
            return "\((bytesPerSecond / 1024).fixed(1)) KB/s"
        } else {
            return "\((bytesPerSecond / (1024 * 1024)).fixed(1)) MB/s"
        }
    }
}

// MARK: - Date Formatting

#if !os(WASI) // Foundation.DateFormatter needs ICU (FoundationInternationalization)
public enum DateFormatter {
    private static let mediumFormatter: Foundation.DateFormatter = {
        let formatter = Foundation.DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let compactFormatter: Foundation.DateFormatter = {
        let formatter = Foundation.DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    private static let isoFormatter: Foundation.DateFormatter = {
        let formatter = Foundation.DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return formatter
    }()

    /// Format date with medium date and short time
    public static func format(_ date: Date) -> String {
        mediumFormatter.string(from: date)
    }

    /// Format date in compact format (yyyy-MM-dd HH:mm)
    public static func formatCompact(_ date: Date) -> String {
        compactFormatter.string(from: date)
    }

    /// Format date in ISO 8601 format
    public static func formatISO(_ date: Date) -> String {
        isoFormatter.string(from: date)
    }
}
#endif // !os(WASI)

// MARK: - Time Interval Formatting

public enum DurationFormatter {
    /// Format a time interval as human-readable duration
    public static func format(_ interval: TimeInterval) -> String {
        if interval < 1 {
            return "\((interval * 1000).fixed(0)) ms"
        } else if interval < 60 {
            return "\(interval.fixed(1)) sec"
        } else if interval < 3600 {
            let minutes = Int(interval) / 60
            let seconds = Int(interval) % 60
            return "\(minutes)m \(seconds)s"
        } else {
            let hours = Int(interval) / 3600
            let minutes = (Int(interval) % 3600) / 60
            return "\(hours)h \(minutes)m"
        }
    }

    /// Format remaining time (for progress indicators)
    public static func formatRemaining(_ interval: TimeInterval) -> String {
        if interval < 60 {
            return "\(interval.fixed(0))s remaining"
        } else if interval < 3600 {
            let minutes = Int(interval / 60)
            return "\(minutes)m remaining"
        } else {
            let hours = Int(interval / 3600)
            let minutes = (Int(interval) % 3600) / 60
            return "\(hours)h \(minutes)m remaining"
        }
    }
}

// MARK: - String Extensions

extension String {
    /// Pad string on the left to reach specified length
    public func leftPadding(toLength length: Int, withPad pad: String = " ") -> String {
        let toPad = length - self.count
        if toPad <= 0 {
            return self
        }
        return String(repeating: pad, count: toPad) + self
    }

    /// Pad string on the right to reach specified length
    public func rightPadding(toLength length: Int, withPad pad: String = " ") -> String {
        let toPad = length - self.count
        if toPad <= 0 {
            return self
        }
        return self + String(repeating: pad, count: toPad)
    }

    /// Sanitize a filename for terminal display by escaping control characters.
    /// Classic Mac filenames can contain CR (Icon^M), which wreaks havoc on column alignment.
    public func sanitizedForDisplay() -> String {
        var result = ""
        for scalar in self.unicodeScalars {
            let value = scalar.value
            if value < 0x20 || value == 0x7F {
                // Control character: show as ^X (e.g., ^M for CR, ^@ for NUL)
                let letter = value < 0x20 ? Character(UnicodeScalar(value + 0x40)!) : "?"
                result.append("^")
                result.append(letter)
            } else {
                result.append(Character(scalar))
            }
        }
        return result
    }

    /// Truncate string to specified length, adding ellipsis if needed
    public func truncated(to length: Int, trailing: String = "...") -> String {
        if self.count <= length {
            return self
        }
        let endIndex = self.index(self.startIndex, offsetBy: length - trailing.count)
        return String(self[..<endIndex]) + trailing
    }
}
