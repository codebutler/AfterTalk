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

    // MARK: - Window State

    /// Whether the current window is hovered.
    public static func isWindowHovered(_ flags: ImGuiHoveredFlags = 0) -> Bool {
        ImGui.IsWindowHovered(flags)
    }

    /// Whether the last item is hovered.
    public static func isItemHovered(_ flags: ImGuiHoveredFlags = 0) -> Bool {
        ImGui.IsItemHovered(flags)
    }

    // MARK: - Keyboard

    /// Access to IO state (modifier keys, etc.)
    public static var io: UnsafePointer<ImGuiIO> {
        UnsafePointer(ImGui.GetIO())
    }

    // MARK: - Layout Queries

    /// Available content region size.
    public static var contentRegionAvail: ImVec2 {
        ImGui.GetContentRegionAvail()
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
