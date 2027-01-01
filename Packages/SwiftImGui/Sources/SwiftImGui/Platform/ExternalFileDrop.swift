// ExternalFileDrop.swift
// SwiftImGui
//
// Cross-platform OS-level external file drag-hover and drop-with-coordinates models
// shared across macOS (AppKit), Linux (SDL3 Wayland/X11), and WebAssembly (HTML5).

import CImGui
import Foundation

/// Live state of an external OS file drag hovering over an application window.
/// Safe to share: `ImVec2` is two numbers, but comes from C++ and is not marked `Sendable`.
public struct ExternalFileDragState: Equatable, @unchecked Sendable {
    public var isActive: Bool
    /// Native window key (e.g. `"###aftertalk_main"`) in multi-window mode, or `nil` in single-window / WASI mode.
    public var windowKey: String?
    /// Cursor location in the target window's ImGui coordinate space (top-left origin, logical points).
    public var position: ImVec2
    /// Optional filenames available during drag-hover (populated on macOS from `NSPasteboard`; empty on Wayland/HTML5 until drop).
    public var filenames: [String]
    /// Whether any dragged item is known to be a directory (when available during hover).
    public var hasDirectory: Bool

    public init(
        isActive: Bool = false,
        windowKey: String? = nil,
        position: ImVec2 = ImVec2(0, 0),
        filenames: [String] = [],
        hasDirectory: Bool = false
    ) {
        self.isActive = isActive
        self.windowKey = windowKey
        self.position = position
        self.filenames = filenames
        self.hasDirectory = hasDirectory
    }

    public static func == (lhs: ExternalFileDragState, rhs: ExternalFileDragState) -> Bool {
        lhs.isActive == rhs.isActive
            && lhs.windowKey == rhs.windowKey
            && lhs.position.x == rhs.position.x
            && lhs.position.y == rhs.position.y
            && lhs.filenames == rhs.filenames
            && lhs.hasDirectory == rhs.hasDirectory
    }

    public static let inactive = ExternalFileDragState()
}

/// Completed OS-level external file drop event carrying all dropped URLs and exact drop coordinates.
/// Safe to share: `ImVec2` is two numbers, but comes from C++ and is not marked `Sendable`.
public struct ExternalFileDropEvent: @unchecked Sendable {
    public let urls: [URL]
    /// Native window key where the drop occurred in multi-window mode, or `nil` in single-window / WASI mode.
    public let windowKey: String?
    /// Drop coordinates in the target window's ImGui coordinate space (top-left origin, logical points), if available.
    public let position: ImVec2?

    public init(urls: [URL], windowKey: String? = nil, position: ImVec2? = nil) {
        self.urls = urls
        self.windowKey = windowKey
        self.position = position
    }
}
