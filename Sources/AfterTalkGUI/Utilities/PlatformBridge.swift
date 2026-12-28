// PlatformBridge.swift
// AfterTalkGUI
//
// Shared platform-abstraction facade, capability flags, and window placement roles.
// Platform-specific implementations live in `PlatformBridge+Native.swift` (macOS/Linux)
// and `WASI/PlatformBridge+WASI.swift` (WebAssembly browser host) so shared screens,
// dialogs, models, and AppState contain zero `#if os(WASI)` guards.

import Foundation
import CImGui
import SwiftImGui

/// Cross-platform state for the "Launch automatically at login" toggle.
enum LoginItemState: Equatable {
    case disabled
    case enabled
    case requiresApproval
    case unavailable(String)

    var isEnabled: Bool {
        self == .enabled || self == .requiresApproval
    }
}

/// Logical desktop window role used by single-canvas hosts (such as WebAssembly) to choose
/// non-overlapping initial window placement, while native multi-window hosts return `nil`.
enum DesktopWindowRole {
    case mainChooser
    case fileBrowser(openIndex: Int)
    case textViewer
    case resourceViewer
}

/// Static runtime capability flags describing host platform features.
/// Implemented in `PlatformBridge+Native.swift` and `WASI/PlatformBridge+WASI.swift`.
enum PlatformCapabilities {
    static var isBrowserHosted: Bool { PlatformBridge.isBrowserHosted }
    static var supportsLocalNetworkDiscovery: Bool { PlatformBridge.supportsLocalNetworkDiscovery }
    static var supportsMCP: Bool { PlatformBridge.supportsMCP }
    static var skipsSetupWizardByDefault: Bool { PlatformBridge.skipsSetupWizardByDefault }
    static var supportsDesktopServices: Bool { PlatformBridge.supportsDesktopServices }
    static var supportsSNTP: Bool { PlatformBridge.supportsSNTP }
    static var supportsPrivilegedHelper: Bool { PlatformBridge.supportsPrivilegedHelper }
    static var supportsSoftwareUpdates: Bool { PlatformBridge.supportsSoftwareUpdates }
}

/// Shared facade for OS/host integration (clipboard, file pickers/downloads, URL opening,
/// PNG encoding/decoding, resource loading, appearance, and transport factories).
@MainActor
enum PlatformBridge {
    /// Save an exported binary payload either via the OS Save panel (native) or a browser
    /// download (WASI). Returns `true` if the export was written/triggered.
    @discardableResult
    static func exportFile(title: String, defaultName: String, data: Data) -> Bool {
        if PlatformCapabilities.isBrowserHosted {
            do {
                try writeExportFile(data: data, to: URL(fileURLWithPath: "/\(defaultName)"))
                return true
            } catch {
                return false
            }
        }
        guard let url = chooseSaveURL(title: title, defaultName: defaultName) else {
            return false
        }
        do {
            try writeExportFile(data: data, to: url)
            return true
        } catch {
            return false
        }
    }
}
