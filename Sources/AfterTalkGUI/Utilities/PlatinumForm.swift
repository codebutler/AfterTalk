// PlatinumForm.swift
// AfterTalkGUI
//
// Shared Classic Mac OS 9 Platinum layout, typography, formatting, and error helpers:
// - `Caption`: black small-system-font (Geneva) captions instead of dimmed gray
// - `ErrorText` / `StatusText`: failure messages, and list cells that report a failure
// - `GenevaScope` / `ListFontScope` / `MonospaceScope`: consistent Classic Mac typography
// - `PlatinumKeyValueRow`: right-aligned Geneva label + value pair with accurate local coordinates
// - `PlatinumForm`: dynamic label column width, durations, and friendly errors

import Foundation
import SwiftImGui
import CImGui
import AppleTalkCore
import AfterTalkClient

/// A short explanation in the small font.
///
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

/// The one way to say that something failed, below the fields or list it is about:
/// a small Stop icon and black Geneva text.
@MainActor
struct ErrorText: Screen {
    /// Width of the icon and the gap after it.
    static let textIndent: Float = 24

    let message: String
    /// `false` keeps the message on one line, for a footer or beside a field.
    let wrapped: Bool

    init(_ message: String, wrapped: Bool = true) {
        self.message = message
        self.wrapped = wrapped
    }

    @UIBuilder var body: Void {
        Image(textureID: SystemIconTextures.shared.stop16, size: ImVec2(16, 16))
        SameLine(spacing: Self.textIndent - 16)
        Caption(message, wrapped: wrapped)
    }
}

/// Text in a list or log that turns red when its row reports a failure.
@MainActor
struct StatusText: Screen {
    let text: String
    let isError: Bool

    init(_ text: String, isError: Bool) {
        self.text = text
        self.isError = isError
    }

    @UIBuilder var body: Void {
        if isError {
            Text(text).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
        } else {
            Text(text)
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

/// Compact Classic Mac Geneva caption row with clickable blue hyperlinks (e.g. Macintosh Garden downloads)
/// that wraps cleanly onto multiple lines when the window is narrow, font sizes increase, or strings are localized.
///
/// With a `conjunction` and `suffix` the row reads as one sentence ("Connect to remote A, B, or C peers.").
@MainActor
struct ClassicSoftwareLinks: Screen {
    let prefix: String
    let links: [ExternalLinkItem]
    var conjunction: String?
    var suffix: String?

    private enum InlineToken {
        case text(String)
        case link(ExternalLinkItem, trailingComma: Bool)
    }

    private func tooltip(for item: ExternalLinkItem) -> String {
        URL(string: item.url)?.host == "macintoshgarden.org"
            ? "Open on Macintosh Garden (\(item.url))"
            : "Open \(item.url)"
    }

    /// Packs inline token widths into visual lines fitting within `maxWidth`.
    static func wrapTokenLines(widths: [Float], spacing: Float, maxWidth: Float) -> [[Int]] {
        guard !widths.isEmpty else { return [] }
        let limit = max(1, maxWidth)
        var lines: [[Int]] = []
        var currentLine: [Int] = []
        var currentWidth: Float = 0

        for (index, tokenW) in widths.enumerated() {
            if currentLine.isEmpty {
                currentLine.append(index)
                currentWidth = tokenW
            } else if currentWidth + spacing + tokenW <= limit {
                currentLine.append(index)
                currentWidth += spacing + tokenW
            } else {
                lines.append(currentLine)
                currentLine = [index]
                currentWidth = tokenW
            }
        }
        if !currentLine.isEmpty {
            lines.append(currentLine)
        }
        return lines
    }

    private static func appendTextTokens(_ text: String, into tokens: inout [InlineToken], font: UnsafeMutablePointer<ImFont>?, maxWidth: Float) {
        guard !text.isEmpty else { return }
        if UI.calcTextSize(text, font: font).x <= maxWidth {
            tokens.append(.text(text))
        } else {
            for word in text.split(whereSeparator: \.isWhitespace) {
                tokens.append(.text(String(word)))
            }
        }
    }

    @UIBuilder var body: Void {
        let font = AppFonts.geneva
        let tokenGap: Float = 4
        let availWidth = max(1, UI.contentRegionAvail.x)
        let commaW = UI.calcTextSize(",", font: font).x

        let tokens: [InlineToken] = {
            var out: [InlineToken] = []
            Self.appendTextTokens(prefix, into: &out, font: font, maxWidth: availWidth)
            for i in links.indices {
                if i > 0, let conjunction, i == links.count - 1 {
                    Self.appendTextTokens(conjunction, into: &out, font: font, maxWidth: availWidth)
                }
                out.append(.link(links[i], trailingComma: i < links.count - 1))
            }
            if let suffix {
                Self.appendTextTokens(suffix, into: &out, font: font, maxWidth: availWidth)
            }
            return out
        }()

        let widths: [Float] = tokens.map { token in
            switch token {
            case .text(let s):
                return UI.calcTextSize(s, font: font).x
            case .link(let item, let trailingComma):
                return UI.calcTextSize(item.label, font: font).x + (trailingComma ? commaW : 0)
            }
        }
        let lines = Self.wrapTokenLines(widths: widths, spacing: tokenGap, maxWidth: availWidth)

        GenevaScope {
            ForEachIndex(lines.indices) { lineIdx in
                let line = lines[lineIdx]
                ForEachIndex(line.indices) { pos in
                    if pos > 0 {
                        SameLine(spacing: tokenGap)
                    }
                    switch tokens[line[pos]] {
                    case .text(let s):
                        Text(s)
                    case .link(let item, let trailingComma):
                        TextLink(item.label) {
                            if let url = URL(string: item.url) {
                                PlatformBridge.openURL(url)
                            }
                        }
                        .tooltip(tooltip(for: item))
                        if trailingComma {
                            SameLine(spacing: 0)
                            Text(",")
                        }
                    }
                }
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

/// The label of a form field or a value: Charcoal, right-aligned so that the labels above and below line up.
@MainActor
struct FieldLabel: Screen {
    let text: String
    let rightX: Float
    let alignsToFrame: Bool

    /// - Parameters:
    ///   - rightX: where the label ends, in the window's coordinates (`UI.cursorPos`).
    ///   - alignsToFrame: lines the text up with a field or pop-up menu beside it.
    init(_ text: String, rightX: Float, alignsToFrame: Bool = true) {
        self.text = text
        self.rightX = rightX
        self.alignsToFrame = alignsToFrame
    }

    /// Labels to measure for `rightX` use this font.
    static var font: UnsafeMutablePointer<ImFont>? { AppFonts.charcoalSmall ?? AppFonts.charcoal }

    @UIBuilder var body: Void {
        SetCursorPosX(max(UI.cursorPos.x, rightX - UI.calcTextSize(text, font: Self.font).x))
        WithFont(Self.font) {
            if alignsToFrame {
                Text(text).alignTextToFramePadding()
            } else {
                Text(text)
            }
        }
    }
}

/// A label with a value the reader can't change, as in the Finder's Get Info window.
@MainActor
struct LabelValueRow: Screen {
    /// Space between the label and the value.
    static let gap: Float = 8

    let label: String
    let value: String
    let labelRightX: Float
    let isMonospaced: Bool
    let alignsToFrame: Bool

    /// - Parameter labelRightX: where the label ends, in the window's coordinates (`UI.cursorPos`).
    init(
        _ label: String,
        _ value: String,
        labelRightX: Float,
        isMonospaced: Bool = false,
        alignsToFrame: Bool = false
    ) {
        self.label = label
        self.value = value
        self.labelRightX = labelRightX
        self.isMonospaced = isMonospaced
        self.alignsToFrame = alignsToFrame
    }

    @UIBuilder var body: Void {
        FieldLabel(label, rightX: labelRightX, alignsToFrame: alignsToFrame)
        SameLine(spacing: 0)
        SetCursorPosX(labelRightX + Self.gap)
        WithFont(isMonospaced ? AppFonts.monospace ?? AppFonts.geneva : AppFonts.genevaList ?? AppFonts.geneva) {
            if alignsToFrame {
                Text(value).alignTextToFramePadding()
            } else {
                TextWrapped(value)
            }
        }
    }
}

/// Secondary header button (e.g. `"Activity..."` in Settings or `"Settings..."` in Activity windows).
struct ServiceHeaderAction {
    let label: String
    let tooltip: String?
    let action: () -> Void

    init(_ label: String, tooltip: String? = nil, action: @escaping () -> Void) {
        self.label = label
        self.tooltip = tooltip
        self.action = action
    }
}

/// Primary Start / Stop / Cancel service button placed consistently at the top-right edge.
enum ServiceHeaderControl {
    case stopped(canStart: Bool, onStart: () -> Void)
    case starting(onCancel: () -> Void)
    case running(onStop: () -> Void)
}

/// The top of each service's settings page and activity window.
///
/// Consistent Classic Mac OS 9 Platinum top header shared across every Settings pane
/// and every Service Activity window:
/// `[32x32 Icon]  Title / 1-line Subtitle      [ Secondary... ]  [ Start / Stop ]`
/// followed by a full-width etched separator at a fixed `52pt` height.
@MainActor
struct ServiceHeaderBar: Screen {
    static let height: Float = 52

    let id: String
    let icon: ImTextureID
    let title: String
    let subtitle: String
    let width: Float
    let rightInset: Float
    let secondaryAction: ServiceHeaderAction?
    let serviceControl: ServiceHeaderControl?

    init(
        id: String,
        icon: ImTextureID,
        title: String,
        subtitle: String,
        width: Float,
        rightInset: Float = 0,
        secondaryAction: ServiceHeaderAction? = nil,
        serviceControl: ServiceHeaderControl? = nil
    ) {
        self.id = id
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.width = width
        self.rightInset = rightInset
        self.secondaryAction = secondaryAction
        self.serviceControl = serviceControl
    }

    @UIBuilder var body: Void {
        let startBtnW: Float = 84
        let secBtnW: Float = secondaryAction.map { max(92, ceil(UI.calcTextSize($0.label).x + 22)) } ?? 0
        let rightEdge = max(240, width - rightInset)
        let rightClusterW: Float = {
            if secondaryAction != nil && serviceControl != nil { return secBtnW + 8 + startBtnW }
            if secondaryAction != nil { return secBtnW }
            if serviceControl != nil { return startBtnW }
            return 0
        }()

        let textMaxW = max(140, rightEdge - 44 - (rightClusterW > 0 ? rightClusterW + 12 : 0))
        let startLocal = UI.cursorPos
        let startScreen = UI.cursorScreenPos

        // Left: 32x32 Classic Mac icon
        SetCursorPos(ImVec2(startLocal.x, startLocal.y + 2))
        Image(textureID: icon, size: ImVec2(32, 32))

        // Middle: Title (Charcoal) + 1-line Status Subtitle (Geneva, ellipsized cleanly if needed)
        let textX = startLocal.x + 44
        SetCursorPos(ImVec2(textX, startLocal.y + 2))
        Text(title)

        SetCursorPos(ImVec2(textX, startLocal.y + 20))
        let fittedSubtitle = TextFit.line(subtitle, font: AppFonts.geneva, maxWidth: textMaxW)
        let wasTruncated = fittedSubtitle != subtitle
        if wasTruncated {
            GenevaScope {
                Text(fittedSubtitle).tooltip(subtitle)
            }
        } else {
            Caption(fittedSubtitle)
        }

        // Right cluster: Secondary action immediately left of Start/Stop, vertically centered
        let btnY = startLocal.y + 7
        if let sec = secondaryAction {
            let secX = serviceControl != nil
                ? (startLocal.x + rightEdge - startBtnW - 8 - secBtnW)
                : (startLocal.x + rightEdge - secBtnW)
            SetCursorPos(ImVec2(secX, btnY))
            if let tip = sec.tooltip {
                Button("\(sec.label)##hdr_sec_\(id)", size: ImVec2(secBtnW, 0)) {
                    sec.action()
                }
                .tooltip(tip)
            } else {
                Button("\(sec.label)##hdr_sec_\(id)", size: ImVec2(secBtnW, 0)) {
                    sec.action()
                }
            }
        }

        if let control = serviceControl {
            SetCursorPos(ImVec2(startLocal.x + rightEdge - startBtnW, btnY))
            switch control {
            case .running(let onStop):
                Button("Stop##hdr_stop_\(id)", size: ImVec2(startBtnW, 0)) {
                    onStop()
                }
            case .starting(let onCancel):
                Button("Cancel##hdr_cancel_\(id)", size: ImVec2(startBtnW, 0)) {
                    onCancel()
                }
            case .stopped(let canStart, let onStart):
                BeginDisabled(!canStart) {
                    Button("Start##hdr_start_\(id)", size: ImVec2(startBtnW, 0)) {
                        onStart()
                    }
                }
            }
        }

        // Fixed-position etched Platinum separator below the header
        let sepY = (startScreen.y + 42).rounded()
        DrawList(.window) { dl in
            platinum_draw_separator(
                dl,
                Int32(startScreen.x.rounded()),
                Int32(sepY),
                Int32((startScreen.x + rightEdge).rounded()),
                Int32(sepY + 1),
                UI.isWindowActive
            )
        }

        SetCursorPos(ImVec2(startLocal.x, startLocal.y + Self.height))
    }
}

/// Sizes and texts that the app's forms and lists share.
@MainActor
enum PlatinumForm {
    /// Window-local content left inset (`WindowPadding.x = 8` in Application.swift).
    static let windowPadX: Float = 8

    /// Bottom grow-box gutter height (15pt) drawn by resizable Platinum WDEF windows.
    /// Note: ImGui already reserves this gutter in `window->DecoOuterSizeY2`, so
    /// `UI.contentRegionAvail.y` already excludes it — do not subtract it again from `avail.y`.
    static let resizableBottomGutter: Float = Window.resizableBottomGutter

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
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let address = try? AddressParser.parseAddress(trimmed) else {
            throw NSError(
                domain: "AfterTalk",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Enter a valid AppleTalk address (for example, 65280.128.250)."]
            )
        }
        return address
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
        if lower.contains("-5006") || lower.contains("sharing mode conflict")
            || lower.contains("-5010") || lower.contains("file busy") {
            return "The item is in use by another program or computer."
        }
        if lower.contains("-5008") || lower.contains("disk full") {
            return "The server volume does not have enough free space."
        }
        if lower.contains("-5022") || lower.contains("session closed") {
            return "The connection to the server was closed."
        }
        if lower.contains("eacces") || lower.contains("eperm") || lower.contains("permission denied") || lower.contains("operation not permitted") {
            return MountPlatformLabels.current.permissionDeniedError
        }
        if lower.contains("connection refused") {
            return "The server refused the connection. Make sure File Sharing is turned on."
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return "The server did not respond in time."
        }
        if lower.contains("xpc") && (lower.contains("invalidat") || lower.contains("interrupt") || lower.contains("couldn't communicate")) {
            return MountPlatformLabels.current.helperUnavailableError
        }
        return trimmed
    }

    static func friendlyError(_ error: any Error) -> String {
        if let localized = error as? any LocalizedError,
           let desc = localized.errorDescription, !desc.isEmpty {
            return friendlyError(desc)
        }
        let localized = error.localizedDescription
        if localized.contains("The operation could not be completed.") {
            let desc = String(describing: error)
            if !desc.isEmpty {
                return friendlyError(desc)
            }
        }
        return friendlyError(localized)
    }
}
