import CImGui

/// The app's only tooltip: a small pale yellow (dark slate in Dark Platinum) box with a thin border.
///
/// Style, padding, text wrapping, placement and the focus rule all live here, so every tooltip looks
/// and behaves the same in native windows and in the browser. Use the `.tooltip(_:)` modifier for a
/// widget. Call `Tooltip.show(_:at:)` only for something drawn on a canvas, which has no widget to
/// attach the modifier to. `OneWayTests` fails when a tooltip is made any other way.
@MainActor
public enum Tooltip {
    /// Where the tooltip goes, in the coordinates of the window being rendered.
    public enum Placement {
        /// Below and to the right of the pointer.
        case pointer
        /// Left-aligned under an item.
        case below(min: ImVec2, max: ImVec2)
        /// Centered over an item, or under it when there is no room above.
        case above(min: ImVec2, max: ImVec2)
    }

    /// Set once when the app loads its fonts. The current font is used until then.
    public static var font: UnsafeMutablePointer<ImFont>?

    static let fontSize: Float = 12
    static let padding = ImVec2(8, 5)
    /// Longer text wraps to several lines.
    static let maxTextWidth: Float = 324

    /// Shows a tooltip for this frame, unless the window being rendered does not have focus.
    public static func show(_ text: String, at placement: Placement = .pointer) {
        guard isCurrentWindowFocused else { return }
        present(text, at: placement)
    }

    /// Shows what a drop would do over its target. This ignores focus, because files are usually
    /// dragged in from another app, which keeps the focus during the drag.
    public static func showDropHint(_ text: String, at placement: Placement) {
        present(text, at: placement)
    }

    static var isCurrentWindowFocused: Bool {
        let manager = NativeWindowManager.shared
        return manager.isEnabled ? manager.isRenderingFocusedWindow : PlatinumIsWindowActive()
    }

    /// Frame and context of the last tooltip drawn inside a window's own surface.
    private static var lastShown: (context: OpaquePointer?, frame: Int32)?

    private static func present(_ text: String, at placement: Placement) {
        guard !text.isEmpty else { return }
        let manager = NativeWindowManager.shared
        let size = measure(text)

        if manager.isEnabled && manager.currentRenderingWindowKey != nil {
            // The tooltip gets its own OS window, which may extend past this one. The window host
            // keeps it on the screen.
            let corner: ImVec2
            switch placement {
            case .pointer: corner = ImGui.GetItemRectMin()
            case .below(let min, _), .above(let min, _): corner = min
            }
            manager.enqueueTooltip(
                item: "\(corner.x),\(corner.y),\(text)",
                anchor: origin(for: placement, size: size, limit: nil)
            ) {
                renderText(text)
            }
            return
        }

        // Only one tooltip per frame. `BeginTooltip` would append a second one to the first.
        let context = ImGui.GetCurrentContext()
        let frame = ImGui.GetFrameCount()
        if let last = lastShown, last.context == context, last.frame == frame { return }
        lastShown = (context, frame)

        let limit = ImGui.GetIO().pointee.DisplaySize
        ImGui.SetNextWindowPos(
            origin(for: placement, size: size, limit: limit),
            Int32(ImGuiCond_Always.rawValue),
            ImVec2(0, 0)
        )
        withWindowStyle {
            if ImGui.BeginTooltip() {
                drawShadow(limit: limit)
                renderText(text)
                ImGui.EndTooltip()
            }
        }
    }

    /// Runs `body`, which begins and ends the tooltip window, with the tooltip's colors and padding.
    /// Setting the padding here matters: windows with edge-to-edge content set theirs to zero, and a
    /// tooltip begun inside one would inherit that.
    static func withWindowStyle(_ body: () -> Void) {
        let dark = PlatinumIsDarkMode()
        ImGui.PushStyleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), padding)
        ImGui.PushStyleColor(ImGuiCol(ImGuiCol_PopupBg.rawValue), dark ? color(0x38, 0x3B, 0x4A) : color(0xFF, 0xFF, 0xD8))
        ImGui.PushStyleColor(ImGuiCol(ImGuiCol_Border.rawValue), dark ? color(0x7B, 0x81, 0x99) : color(0x22, 0x22, 0x22))
        ImGui.PushStyleColor(ImGuiCol(ImGuiCol_Text.rawValue), dark ? color(0xF0, 0xF2, 0xF8) : color(0x11, 0x11, 0x11))
        body()
        ImGui.PopStyleColor(3)
        ImGui.PopStyleVar(1)
    }

    /// Top-left corner for a tooltip of `size`. `limit` is the surface it must stay inside, if any.
    static func origin(for placement: Placement, size: ImVec2, limit: ImVec2?) -> ImVec2 {
        let margin: Float = 6
        var x: Float
        var y: Float
        let itemTop: Float
        switch placement {
        case .pointer:
            let mouse = ImGui.GetMousePos()
            (x, y, itemTop) = (mouse.x + 12, mouse.y + 18, mouse.y)
        case .below(let min, let max):
            (x, y, itemTop) = (min.x, max.y + 4, min.y)
        case .above(let min, let max):
            x = (min.x + max.x - size.x) * 0.5
            y = min.y - size.y - margin
            itemTop = min.y
            if y < margin { y = max.y + margin }
            // Clear of the window's frame.
            x = Swift.max(x, 10)
        }
        if let limit {
            if y + size.y > limit.y - margin { y = itemTop - size.y - 4 }
            x = min(x, limit.x - margin - size.x)
            y = max(y, 0)
        }
        return ImVec2(max(x, 0).rounded(), y.rounded())
    }

    private static func measure(_ text: String) -> ImVec2 {
        withFont {
            let content = ImGui.CalcTextSize(text, nil, false, maxTextWidth)
            return ImVec2(content.x + padding.x * 2, content.y + padding.y * 2)
        }
    }

    private static func renderText(_ text: String) {
        withFont {
            ImGui.PushTextWrapPos(padding.x + maxTextWidth)
            ImGui.TextUnformatted(text, nil)
            ImGui.PopTextWrapPos()
        }
    }

    private static func withFont<T>(_ body: () -> T) -> T {
        guard let font else { return body() }
        // Fonts are loaded at the display's resolution, which this factor scales back to points.
        ImGui.PushFont(font, fontSize / ImGui.GetStyle().pointee.FontScaleDpi)
        defer { ImGui.PopFont() }
        return body()
    }

    /// A two-point drop shadow along the right and bottom edges. Native tooltips get theirs from the OS.
    private static func drawShadow(limit: ImVec2) {
        guard let list = ImGui.GetWindowDrawList() else { return }
        let pos = ImGui.GetWindowPos()
        let size = ImGui.GetWindowSize()
        let (right, bottom) = (pos.x + size.x, pos.y + size.y)
        let shadow = color(0, 0, 0, alpha: PlatinumIsDarkMode() ? 0x88 : 0x48)
        CImGui_DrawListPushClipRect(list, 0, 0, limit.x, limit.y, false)
        CImGui_DrawListAddRectFilled(list, right, pos.y + 2, right + 2, bottom + 2, shadow)
        CImGui_DrawListAddRectFilled(list, pos.x + 2, bottom, right, bottom + 2, shadow)
        CImGui_DrawListPopClipRect(list)
    }

    private static func color(_ r: UInt32, _ g: UInt32, _ b: UInt32, alpha: UInt32 = 0xFF) -> ImU32 {
        alpha << 24 | b << 16 | g << 8 | r
    }
}
