import Foundation
import ArgumentParser

/// Runtime mode for network operations
enum RuntimeMode: String, CaseIterable, ExpressibleByArgument, Sendable {
    case standalone  // Direct BPF/raw socket access (was "local")
    case xpc         // Via ClassicShareHelper daemon (macOS only)
    // TODO: case dbus  // Via D-Bus service (Linux, future)
}

// MARK: - Backwards Compatibility

/// Deprecated: Use RuntimeMode instead
@available(*, deprecated, renamed: "RuntimeMode")
typealias AppleTalkMode = RuntimeMode

extension RuntimeMode {
    /// Backwards compatibility: map old "local" to "standalone"
    init?(legacyRawValue: String) {
        switch legacyRawValue.lowercased() {
        case "local", "standalone":
            self = .standalone
        case "xpc":
            self = .xpc
        default:
            return nil
        }
    }
}
