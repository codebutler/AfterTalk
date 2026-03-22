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

    // MARK: - Text Measurement

    /// Calculate the size of text without rendering it.
    public static func calcTextSize(_ text: String, wrapWidth: Float = 0) -> ImVec2 {
        ImGui.CalcTextSize(text, nil, false, wrapWidth)
    }
}
