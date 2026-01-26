// AFPConnectionEntry.swift
// ClassicShare
//
// SwiftUI view model for displaying active AFP connections

import Foundation

/// Represents an active AFP connection for display in the UI
struct AFPConnectionEntry: Identifiable {
    let id: String  // connectionID
    let transportType: String
    let serverAddress: String
    let username: String
    let connectedAt: Date
    let isSessionOpen: Bool

    /// Human-readable transport name
    var transportName: String {
        switch transportType {
        case "tcp": return "TCP/IP"
        case "ethertalk": return "EtherTalk"
        default: return transportType
        }
    }

    /// SF Symbol name for transport type
    var transportIcon: String {
        switch transportType {
        case "tcp": return "network"
        case "ethertalk": return "antenna.radiowaves.left.and.right"
        default: return "questionmark.circle"
        }
    }

    /// Display name (username or "Not authenticated")
    var displayName: String {
        username.isEmpty ? "Not authenticated" : username
    }

    /// Connection duration formatted as relative time
    var durationString: String {
        let elapsed = Date().timeIntervalSince(connectedAt)
        if elapsed < 60 {
            return "Just now"
        } else if elapsed < 3600 {
            let minutes = Int(elapsed / 60)
            return "\(minutes) min ago"
        } else {
            let hours = Int(elapsed / 3600)
            return "\(hours) hr ago"
        }
    }

    /// Status description
    var statusString: String {
        isSessionOpen ? "Session open" : "Connected"
    }
}
