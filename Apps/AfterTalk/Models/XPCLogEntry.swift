// XPCLogEntry.swift
// AfterTalk
//
// Model for log entries displayed in the logging window

import Foundation

/// Represents a single log entry
struct XPCLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let level: String      // debug, info, error, fault
    let category: String   // e.g. "handler", "service"
    let message: String

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    /// Formatted timestamp for display
    var formattedTime: String {
        Self.timeFormatter.string(from: timestamp)
    }

    /// Short level indicator
    var levelShort: String {
        switch level {
        case "debug": return "DBG"
        case "info": return "INF"
        case "error": return "ERR"
        case "fault": return "FLT"
        default: return level.prefix(3).uppercased()
        }
    }
}
