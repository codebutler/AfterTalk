// BottomDockedLayout.swift
// SwiftImGui
//
// Automatic immediate-mode vertical layout that sizes an expanding top region above a
// bottom footer whose intrinsic height is measured live on every frame. Handles font-size
// scaling, multi-line wrapped localizations, dynamic errors/captions, and nested
// PlatinumGroupBox containers without manual pixel-reserve constants.

import CImGui

/// Tracks nested vertical layout bounds (for example, the interior of a fixed-height
/// `PlatinumGroupBox` or the expanding content region of a `BottomDockedLayout`),
/// strictly scoped to the active ImGui window/child via `ImGui.GetWindowDrawList()`.
@MainActor
public enum LayoutBounds {
    private struct Entry {
        let drawList: UnsafeMutablePointer<ImDrawList>?
        let bottomScreenY: Float
    }

    private static var stack: [Entry] = []

    /// Bottom screen Y of the enclosing layout container in the current ImGui window,
    /// or `nil` when no explicit layout bound is active in this window.
    public static var currentBottomScreenY: Float? {
        let currentDL = ImGui.GetWindowDrawList()
        guard let top = stack.last, top.drawList == currentDL else { return nil }
        return top.bottomScreenY
    }

    /// Remaining vertical height from the current cursor screen Y to the active layout
    /// bound, falling back to `ImGui.GetContentRegionAvail().y`.
    public static func availableHeight() -> Float {
        let cursorY = ImGui.GetCursorScreenPos().y
        if let boundY = currentBottomScreenY {
            return max(0, boundY - cursorY)
        }
        return max(0, ImGui.GetContentRegionAvail().y)
    }

    /// Runs `body` with `bottomScreenY` pushed as the vertical bound for the current window.
    public static func withBottomScreenY<T>(_ bottomScreenY: Float, _ body: () -> T) -> T {
        stack.append(Entry(drawList: ImGui.GetWindowDrawList(), bottomScreenY: bottomScreenY))
        defer { stack.removeLast() }
        return body()
    }
}

/// Lays out an expanding top `content` region above a `footer` whose rendered height is
/// measured automatically on every frame.
///
/// - When `footer` renders nothing (for example, an empty error message), zero vertical space
///   is reserved and `content` receives the full available height.
/// - When `footer` grows or shrinks (font-size change, multi-line localization wrap, error
///   appearing or clearing), `BottomDockedLayout` measures the new height, updates its cache,
///   and calls `Application.requestRedraw()` once so the layout settles on the very next frame
///   while remaining completely idle (zero redraws) once settled.
/// - Nesting a `BottomDockedLayout` inside a `PlatinumGroupBox(..., height: boxH)` works
///   automatically via `LayoutBounds`.
@MainActor
public struct BottomDockedLayout: UIComponent {
    private static var cachedFooterHeights: [ImGuiID: Float] = [:]

    /// Clears cached footer measurements (intended for unit tests).
    public static func resetCache() {
        cachedFooterHeights.removeAll()
    }

    private let id: String
    private let spacing: Float
    private let minContentHeight: Float
    private let anchorFooterToBottom: Bool
    private let content: (Float) -> Void
    private let footer: () -> Void

    /// - Parameters:
    ///   - id: Stable ImGui ID scoped to this layout instance.
    ///   - spacing: Vertical gap between `content` and `footer` when `footer` is non-empty.
    ///   - minContentHeight: Lower bound for the height passed to `content`.
    ///   - anchorFooterToBottom: When `true`, pins `footer` to the bottom of the available
    ///     region even if `content` is shorter than its allocated height; when `false`, places
    ///     `footer` directly below `content` separated by `spacing`.
    ///   - content: Expanding body closure receiving its computed available height.
    ///   - footer: Bottom footer closure whose intrinsic rendered height is measured automatically.
    public init(
        _ id: String,
        spacing: Float = 8,
        minContentHeight: Float = 0,
        anchorFooterToBottom: Bool = true,
        @UIBuilder content: @escaping (Float) -> Void,
        @UIBuilder footer: @escaping () -> Void
    ) {
        self.id = id
        self.spacing = spacing
        self.minContentHeight = minContentHeight
        self.anchorFooterToBottom = anchorFooterToBottom
        self.content = content
        self.footer = footer
    }

    public func render() {
        let cacheKey: ImGuiID = id.withCString { cStr in
            ImGui.GetID(cStr, cStr + strlen(cStr))
        }

        let startPos = ImGui.GetCursorScreenPos()
        let availY = LayoutBounds.availableHeight()
        let cachedFooterH = Self.cachedFooterHeights[cacheKey]
        let effectiveFooterH = cachedFooterH ?? 0
        let reservedBottom: Float = effectiveFooterH > 0 ? (spacing + effectiveFooterH) : 0
        let contentHeight = max(minContentHeight, (availY - reservedBottom).rounded(.down))

        // 1. Render expanding content with LayoutBounds scoped to its allocated height.
        ImGui.BeginGroup()
        LayoutBounds.withBottomScreenY(startPos.y + contentHeight) {
            content(contentHeight)
        }
        ImGui.EndGroup()

        let contentEndY = ImGui.GetItemRectMax().y

        // 2. Position footer either at `contentEndY + spacing` or anchored to the bottom edge.
        //    Start the enclosing group at `contentEndY` so an empty footer never extends
        //    `CursorMaxPos.y` by a phantom `ItemSpacing.y` below `contentEndY`.
        let minFooterY = contentEndY + spacing
        let targetFooterY: Float
        if anchorFooterToBottom, effectiveFooterH > 0 {
            targetFooterY = max(minFooterY, (startPos.y + availY - effectiveFooterH).rounded(.down))
        } else {
            targetFooterY = minFooterY
        }

        var footerEmitted = false
        var measuredFooterH: Float = 0

        ImGui.SetCursorScreenPos(ImVec2(startPos.x, contentEndY))
        ImGui.BeginGroup()
        ImGui.SetCursorScreenPos(ImVec2(startPos.x, targetFooterY))
        let innerBefore = ImGui.GetCursorScreenPos()
        footer()
        let innerAfter = ImGui.GetCursorScreenPos()
        if innerAfter.y != innerBefore.y || innerAfter.x != innerBefore.x {
            footerEmitted = true
        } else {
            // Footer emitted nothing; reset cursor to contentEndY and submit a zero-size Dummy
            // so ImGui 1.92's SetCursorPos boundary check stays clean and CursorMaxPos stays at contentEndY.
            ImGui.SetCursorScreenPos(ImVec2(startPos.x, contentEndY))
            ImGui.Dummy(ImVec2(0, 0))
        }
        ImGui.EndGroup()

        if footerEmitted {
            measuredFooterH = max(0, (ImGui.GetItemRectMax().y - targetFooterY).rounded(.up))
        }

        // 3. Record measured footer height and request a single settle redraw only on change.
        if cachedFooterH == nil || abs(measuredFooterH - (cachedFooterH ?? 0)) > 0.5 {
            Self.cachedFooterHeights[cacheKey] = measuredFooterH
            if cachedFooterH != nil || measuredFooterH > 0 {
                Application.requestRedraw()
            }
        }
    }
}
