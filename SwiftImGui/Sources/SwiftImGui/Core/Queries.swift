import CImGui

/// Swift-friendly wrappers for ImGui query functions.
/// These return values used in layout calculations and input handling.
/// They don't render anything — they're pure queries.
public enum UI {
    // MARK: - Mouse

    /// Current mouse position in screen coordinates.
    public static var mousePos: ImVec2 {
        ImGui.GetMousePos()
    }

    /// Whether a mouse button is currently held down.
    public static func isMouseDown(_ button: ImGuiMouseButton = 0) -> Bool {
        ImGui.IsMouseDown(button)
    }

    /// Whether a mouse button was clicked this frame.
    public static func isMouseClicked(_ button: ImGuiMouseButton = 0) -> Bool {
        ImGui.IsMouseClicked(button, false)
    }

    /// Whether a mouse button was double-clicked this frame.
    public static func isMouseDoubleClicked(_ button: ImGuiMouseButton = 0) -> Bool {
        ImGui.IsMouseDoubleClicked(button)
    }

    /// Disambiguates single-click from double-click on the last item using Dear ImGui v1.93.1's
    /// delayed click counter. Returns `1` after single-click delay (no double-click followed),
    /// `2+` on double-click or repeated clicks, or `0` otherwise.
    public static func itemClickedCountWithSingleClickDelay(
        button: ImGuiMouseButton = 0,
        delay: Float = -1.0
    ) -> Int {
        Int(ImGui.GetItemClickedCountWithSingleClickDelay(button, delay))
    }

    // MARK: - Window State

    /// Whether the current window is hovered.
    public static func isWindowHovered(_ flags: ImGuiHoveredFlags = 0) -> Bool {
        ImGui.IsWindowHovered(flags)
    }

    /// Whether the current window is appearing for the first time (e.g. just opened).
    public static var isWindowAppearing: Bool {
        ImGui.IsWindowAppearing()
    }

    /// Whether the last item is hovered.
    public static func isItemHovered(_ flags: ImGuiHoveredFlags = 0) -> Bool {
        ImGui.IsItemHovered(flags)
    }

    /// Whether any widget item is currently hovered.
    public static var isAnyItemHovered: Bool {
        ImGui.IsAnyItemHovered()
    }

    // MARK: - Keyboard

    /// Access to IO state (modifier keys, etc.)
    public static var io: UnsafePointer<ImGuiIO> {
        UnsafePointer(ImGui.GetIO())
    }

    /// Safely returns whether an ImGui text input widget currently wants keyboard input.
    /// Returns `false` if no ImGui context is active yet (e.g. during menu initialization).
    @MainActor
    public static var isWantTextInput: Bool {
        if NativeWindowManager.shared.isEnabled {
            return NativeWindowManager.shared.isFocusedWindowWantTextInput
        }
        guard ImGui.GetCurrentContext() != nil else { return false }
        return ImGui.GetIO().pointee.WantTextInput
    }

    // MARK: - Layout Queries

    /// Available content region size.
    public static var contentRegionAvail: ImVec2 {
        ImGui.GetContentRegionAvail()
    }

    /// Bottom grow-box gutter height for the current window (15pt if resizable, 0 otherwise).
    @MainActor
    public static var windowBottomGutter: Float {
        Window.currentBottomGutter
    }

    /// Available content region size minus the current window's resizable bottom gutter.
    /// Use this for scrollable lists and bottom-anchored panes in resizable windows so
    /// content never collides with the Platinum WDEF 64 grow box.
    @MainActor
    public static var usableContentRegionAvail: ImVec2 {
        let avail = ImGui.GetContentRegionAvail()
        return ImVec2(avail.x, max(0, avail.y - Window.currentBottomGutter))
    }

    /// Current cursor position (window-local).
    public static var cursorPos: ImVec2 {
        ImGui.GetCursorPos()
    }

    /// Current cursor position (screen coordinates).
    public static var cursorScreenPos: ImVec2 {
        ImGui.GetCursorScreenPos()
    }

    /// Current window position in screen coordinates.
    public static var windowPos: ImVec2 {
        ImGui.GetWindowPos()
    }

    /// Current window size.
    public static var windowSize: ImVec2 {
        ImGui.GetWindowSize()
    }

    /// Current style's item spacing.
    public static var itemSpacing: ImVec2 {
        ImGui.GetStyle().pointee.ItemSpacing
    }

    /// Current font pointer (if any).
    public static var currentFont: UnsafeMutablePointer<ImFont>? {
        ImGui.GetFont()
    }

    /// Current font size in pixels.
    public static var fontSize: Float {
        ImGui.GetFontSize()
    }

    /// Packed ImU32 color for an ImGuiCol style color.
    public static func colorU32(_ col: ImGuiCol, alphaMul: Float = 1.0) -> ImU32 {
        ImGui.GetColorU32(col, alphaMul)
    }

    /// Convert an RGBA float vector to packed ImU32.
    public static func colorU32(_ vec: ImVec4) -> ImU32 {
        ImGui.ColorConvertFloat4ToU32(vec)
    }

    /// Whether the current Platinum window is active/focused.
    public static var isWindowActive: Bool {
        PlatinumIsWindowActive()
    }

    /// Active Platinum scheme highlight/accent color as ImVec4.
    public static var platinumHighlightColor: ImVec4 {
        var r: UInt8 = 0x33
        var g: UInt8 = 0x33
        var b: UInt8 = 0x66
        PlatinumGetHighlightColor(&r, &g, &b)
        return ImVec4(Float(r) / 255.0, Float(g) / 255.0, Float(b) / 255.0, 1.0)
    }

    /// Active Platinum scheme highlight/accent color packed as ImU32 with configurable alpha.
    public static func platinumHighlightU32(alpha: UInt8 = 255) -> ImU32 {
        var r: UInt8 = 0x33
        var g: UInt8 = 0x33
        var b: UInt8 = 0x66
        PlatinumGetHighlightColor(&r, &g, &b)
        return ImU32(r) | (ImU32(g) << 8) | (ImU32(b) << 16) | (ImU32(alpha) << 24)
    }

    /// Selection row background for Platinum lists and tables:
    /// full accent highlight when the window is active, muted #CCCCCC when inactive.
    public static func platinumRowHighlightU32() -> ImU32 {
        isWindowActive ? platinumHighlightU32() : 0xFFCCCCCC
    }

    /// Text color for Platinum list and table rows (white on active selection, #444444 on inactive selection).
    public static func platinumRowTextColor(selected: Bool) -> ImVec4 {
        guard selected else { return ImVec4(0, 0, 0, 1) }
        return isWindowActive ? ImVec4(1, 1, 1, 1) : ImVec4(0.27, 0.27, 0.27, 1)
    }

    /// Printable ASCII/Unicode characters typed this frame (empty when an InputText is focused).
    public static var typedCharacters: String {
        let io = ImGui.GetIO()
        guard !io.pointee.WantTextInput,
              !io.pointee.KeySuper,
              !io.pointee.KeyCtrl,
              !io.pointee.KeyAlt else {
            return ""
        }
        let queue = io.pointee.InputQueueCharacters
        guard queue.Size > 0, let data = queue.Data else { return "" }
        var result = ""
        for i in 0..<Int(queue.Size) {
            let codepoint = UInt32(data[i])
            if codepoint >= 0x20, let scalar = UnicodeScalar(codepoint) {
                result.append(Character(scalar))
            }
        }
        return result
    }

    // MARK: - Text Measurement

    /// Calculate the size of text without rendering it.
    public static func calcTextSize(_ text: String, wrapWidth: Float = 0) -> ImVec2 {
        ImGui.CalcTextSize(text, nil, false, wrapWidth)
    }

    /// Calculate the size of text using an optional font override.
    public static func calcTextSize(_ text: String, font: UnsafeMutablePointer<ImFont>?, wrapWidth: Float = 0) -> ImVec2 {
        if let font {
            ImGui.PushFont(font)
            defer { ImGui.PopFont() }
            return ImGui.CalcTextSize(text, nil, false, wrapWidth)
        }
        return ImGui.CalcTextSize(text, nil, false, wrapWidth)
    }

    /// Forward a native macOS Edit menu command (Cut/Copy/Paste/Select All) into Dear ImGui's active text input.
    @MainActor
    public static func sendTextEditShortcut(_ key: ImGuiKey) {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.sendTextEditShortcutToFocusedWindow(key)
        } else {
            CImGui_SendTextEditShortcut(key)
        }
    }
}

/// Temporarily pushes a custom font for its child components.
public struct WithFont: UIComponent {
    private let font: UnsafeMutablePointer<ImFont>?
    private let content: () -> Void

    public init(_ font: UnsafeMutablePointer<ImFont>?, @UIBuilder content: @escaping () -> Void) {
        self.font = font
        self.content = content
    }

    public func render() {
        if let font {
            ImGui.PushFont(font)
            defer { ImGui.PopFont() }
            content()
        } else {
            content()
        }
    }
}
