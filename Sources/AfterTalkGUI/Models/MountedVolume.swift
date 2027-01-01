// MountedVolume.swift
// AfterTalkGUI
//
// What the desktop app and the browser demo both show about mounted volumes and the
// system parts that mount them.

import Foundation

/// A volume that the operating system has mounted through AfterTalk.
struct MountedVolumeEntry: Identifiable, Sendable {
    let id: String
    let name: String
    let sourceURL: String
    let serverHost: String
    let mountPoint: URL
    let isReadOnly: Bool
    let totalBytes: UInt64
    let freeBytes: UInt64
}

/// Whether the Finder extension can be used.
enum ExtensionStatusKind: Equatable {
    case checking
    case enabled
    case disabled
    case notInstalled
    case unavailable
    case error(String)

    var label: String {
        switch self {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .disabled: return "Disabled"
        case .notInstalled: return "Not Installed"
        case .unavailable: return "Requires macOS 15.4+"
        case .error(let msg): return "Unavailable (\(msg))"
        }
    }

    var isWorking: Bool { self == .enabled }
}

/// Whether AfterTalk Helper can be used.
enum HelperDaemonStatusKind: Equatable {
    case checking
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
    case error(String)

    var label: String {
        switch self {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .requiresApproval: return "Approval Required"
        case .notRegistered: return "Disabled"
        case .notFound: return "Not Installed"
        case .error(let msg): return "Unavailable (\(msg))"
        }
    }

    var isWorking: Bool { self == .enabled }
}
