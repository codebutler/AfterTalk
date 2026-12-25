// PlatinumForm.swift
// AfterTalkGUI
//
// Shared Classic Mac OS 9 Platinum layout, typography, formatting, and error helpers:
// - `Caption`: black small-system-font (Geneva) captions instead of dimmed gray
// - `GenevaScope` / `ListFontScope` / `MonospaceScope`: consistent Classic Mac typography
// - `PlatinumKeyValueRow`: right-aligned Geneva label + value pair with accurate local coordinates
// - `PlatinumForm`: dynamic label column width, table styling, durations, and friendly errors

import Foundation
import SwiftImGui
import CImGui
import AppleTalkCore
import AfterTalkClient

/// Classic Mac OS 9 informational caption rendered in black small system font (Geneva),
/// reserving dimmed gray strictly for disabled controls and empty-list placeholders.
@MainActor
struct Caption: Screen {
    let text: String
    let wrapped: Bool
    var alignToFrame: Bool = false

    init(_ text: String, wrapped: Bool = false) {
        self.text = text
        self.wrapped = wrapped
    }

    func alignTextToFramePadding() -> Caption {
        var copy = self
        copy.alignToFrame = true
        return copy
    }

    @UIBuilder var body: Void {
        let base = wrapped ? Text(text).wrapped() : Text(text)
        if let geneva = AppFonts.geneva {
            if alignToFrame {
                base.font(geneva).alignTextToFramePadding()
            } else {
                base.font(geneva)
            }
        } else if alignToFrame {
            base.alignTextToFramePadding()
        } else {
            base
        }
    }
}

/// Renders child UI in Classic Mac OS 9 Geneva (used for captions and metadata grids
/// while reserving Charcoal for titles, group headers, and push buttons).
@MainActor
struct GenevaScope: Screen {
    private let content: () -> Void

    init(@UIBuilder content: @escaping () -> Void) {
        self.content = content
    }

    @UIBuilder var body: Void {
        if let geneva = AppFonts.geneva {
            Group {
                content()
            }
            .font(geneva)
        } else {
            content()
        }
    }
}

/// External link target opened in the system default browser.
struct ExternalLinkItem {
    let label: String
    let url: String
}

/// Compact Classic Mac Geneva caption row with clickable blue hyperlinks (e.g. Macintosh Garden downloads).
@MainActor
struct ClassicSoftwareLinks: Screen {
    let prefix: String
    let links: [ExternalLinkItem]

    @UIBuilder var body: Void {
        GenevaScope {
            Text(prefix)
            ForEachIndex(links.indices) { i in
                if i > 0 {
                    SameLine(spacing: 4)
                    Text("·")
                    SameLine(spacing: 4)
                } else {
                    SameLine(spacing: 4)
                }
                let item = links[i]
                TextLink(item.label) {
                    if let url = URL(string: item.url) {
                        PlatformBridge.openURL(url)
                    }
                }
                .tooltip("Open on Macintosh Garden (\(item.url))")
            }
        }
    }
}

/// Renders child UI in Geneva 13px for consistent lists and data-browser tables
/// across Finder List View, Chooser, Volume Select, and Control Panels.
@MainActor
struct ListFontScope: Screen {
    private let content: () -> Void

    init(@UIBuilder content: @escaping () -> Void) {
        self.content = content
    }

    @UIBuilder var body: Void {
        if let font = AppFonts.genevaList ?? AppFonts.geneva {
            Group {
                content()
            }
            .font(font)
        } else {
            content()
        }
    }
}

/// Renders child UI in a fixed-width monospace font (Monaco/Menlo) for hex dumps,
/// logs, and plain-text viewers.
@MainActor
struct MonospaceScope: Screen {
    private let content: () -> Void

    init(@UIBuilder content: @escaping () -> Void) {
        self.content = content
    }

    @UIBuilder var body: Void {
        if let mono = AppFonts.monospace ?? AppFonts.geneva {
            Group {
                content()
            }
            .font(mono)
        } else {
            content()
        }
    }
}

/// Right-aligned Geneva label + left-aligned value row (AppleShare IP Server Info style).
/// Uses consistent window-local coordinates so nesting inside `PlatinumTabView` / `Group`
/// never introduces extra offset drift.
@MainActor
struct PlatinumKeyValueRow: Screen {
    let label: String
    let value: String
    let labelRightX: Float
    let gap: Float

    init(label: String, value: String, labelRightX: Float, gap: Float = 8) {
        self.label = label
        self.value = value
        self.labelRightX = labelRightX
        self.gap = gap
    }

    @UIBuilder var body: Void {
        let originX = UI.cursorPos.x
        let labelW = UI.calcTextSize(label).x
        SetCursorPosX(originX + max(0, labelRightX - labelW))
        Text(label)
        SameLine(spacing: 0)
        SetCursorPosX(originX + labelRightX + gap)
        Text(value)
    }
}

@MainActor
enum PlatinumForm {
    /// Window-local content left inset (`WindowPadding.x = 8` in Application.swift).
    static let windowPadX: Float = 8

    /// Bottom grow-box gutter height reserved by resizable Platinum WDEF windows.
    static let resizableBottomGutter: Float = Window.resizableBottomGutter

    /// Standard multi-column Platinum data-browser table flags.
    static let tableFlags: Int32 = Int32(
        ImGuiTableFlags_BordersInnerH.rawValue |
        ImGuiTableFlags_BordersInnerV.rawValue |
        ImGuiTableFlags_BordersOuter.rawValue |
        ImGuiTableFlags_RowBg.rawValue |
        ImGuiTableFlags_ScrollY.rawValue |
        ImGuiTableFlags_Resizable.rawValue
    )

    /// Compute a window-local `SameLine(offsetFromStartX:)` value from the widest label
    /// plus a comfortable gap so labels never collide with adjacent inputs or popups.
    static func labelColumnX(labels: [String], startX: Float = windowPadX, gap: Float = 10) -> Float {
        FormGrid.labelColumnX(labels: labels, startX: startX, gap: gap)
    }

    /// Standard pluralization helper ("1 client" / "2 clients").
    static func plural(_ count: Int, _ singular: String, _ plural: String? = nil) -> String {
        let word = count == 1 ? singular : (plural ?? "\(singular)s")
        return "\(count) \(word)"
    }

    /// Human-readable elapsed duration ("< 1m", "21m", "1h 22m", "2d 3h").
    static func formatDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(0, Int(seconds) / 60)
        if totalMinutes < 1 { return "< 1m" }
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let mins = totalMinutes % 60
        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return mins > 0 ? "\(hours)h \(mins)m" : "\(hours)h"
        }
        return "\(mins)m"
    }

    /// Unified display label for a saved server across Chooser, menus, and toolbar.
    static func formatSavedServer(_ saved: SavedServer) -> String {
        switch saved.transportType {
        case "tcp":
            let addr = saved.port == 548 ? saved.host : "\(saved.host):\(saved.port)"
            if saved.name == saved.host || saved.name == addr {
                return "\(addr) — TCP/IP"
            }
            return "\(saved.name) — \(addr)"
        case "ethertalk":
            if let iface = saved.interface, !iface.isEmpty {
                let ifaceName = NetworkInterfaceDisplay.shortLabel(for: iface)
                return "\(saved.name) — AppleTalk (\(ifaceName))"
            }
            return "\(saved.name) — AppleTalk \(saved.host)"
        case "ltoudp":
            return "\(saved.name) — LToUDP \(saved.host)"
        case "aurp":
            if let peer = saved.interface, !peer.isEmpty {
                return "\(saved.name) — AURP (\(peer))"
            }
            return "\(saved.name) — AURP \(saved.host)"
        default:
            return saved.name
        }
    }

    /// Parses a dotted `network.node.socket` AppleTalk address string.
    static func parseAppleTalkAddress(_ input: String) throws -> AppleTalkAddress {
        let parts = input.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard parts.count == 3,
              let net = UInt16(parts[0]),
              let node = UInt8(parts[1]),
              let sock = UInt8(parts[2]) else {
            throw NSError(
                domain: "AfterTalk",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Enter a valid AppleTalk address (for example, 65280.128.250)."]
            )
        }
        return AppleTalkAddress(network: net, node: node, socket: sock)
    }

    /// Map raw AFP, XPC, POSIX, and mount error strings into calm, plain-English user messages.
    static func friendlyError(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "An unexpected error occurred." }
        let lower = trimmed.lowercased()

        if lower.contains("-5023") || lower.contains("user not auth") || lower.contains("authentication failed") {
            return "The user name or password was rejected by the server."
        }
        if lower.contains("-5000") || lower.contains("access denied") {
            return "Access was denied by the server."
        }
        if lower.contains("-5018") || lower.contains("object not found") {
            return "The requested file or folder could not be found on the server."
        }
        if lower.contains("-5017") || lower.contains("object exists") {
            return "An item with that name already exists."
        }
        if lower.contains("-5006") || lower.contains("disk full") {
            return "The server volume does not have enough free space."
        }
        if lower.contains("-5022") || lower.contains("session closed") {
            return "The connection to the server was closed."
        }
        if lower.contains("eacces") || lower.contains("eperm") || lower.contains("permission denied") || lower.contains("operation not permitted") {
            return "AfterTalk Helper is needed to access this network interface. Enable it in Settings → Finder."
        }
        if lower.contains("connection refused") {
            return "The server refused the connection. Make sure File Sharing is turned on."
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return "The server did not respond in time."
        }
        if lower.contains("xpc") && (lower.contains("invalidat") || lower.contains("interrupt") || lower.contains("couldn't communicate")) {
            return "Could not reach AfterTalk Helper. Make sure it is enabled in Settings → Finder."
        }
        return trimmed
    }

    static func friendlyError(_ error: Error) -> String {
        friendlyError(error.localizedDescription)
    }
}
