import CImGui

/// Calls `ImGui::Separator` to draw a horizontal separator line.
public struct Separator: UIComponent {
    public init() {}

    public func render() {
        ImGui.Separator()
    }
}

/// Calls `ImGui::SameLine` to place the next widget on the same line as the previous one.
public struct SameLine: UIComponent {
    private var offsetFromStartX: Float
    private var spacing: Float

    public init(offsetFromStartX: Float = 0.0, spacing: Float = -1.0) {
        self.offsetFromStartX = offsetFromStartX
        self.spacing = spacing
    }

    public func render() {
        ImGui.SameLine(offsetFromStartX, spacing)
    }

    /// Sets the offset from the start of the line.
    public func offsetFromStartX(_ offset: Float) -> SameLine {
        var copy = self
        copy.offsetFromStartX = offset
        return copy
    }

    /// Sets the spacing between items.
    public func spacing(_ spacing: Float) -> SameLine {
        var copy = self
        copy.spacing = spacing
        return copy
    }
}

/// Calls `ImGui::NewLine` to move the cursor to a new line.
public struct NewLine: UIComponent {
    public init() {}

    public func render() {
        ImGui.NewLine()
    }
}

/// Calls `ImGui::Spacing` to add vertical spacing.
public struct Spacing: UIComponent {
    public init() {}

    public func render() {
        ImGui.Spacing()
    }
}

/// Sets the cursor X position for the next widget.
public struct SetCursorPosX: UIComponent {
    private let x: Float

    public init(_ x: Float) {
        self.x = x
    }

    public func render() {
        ImGui.SetCursorPosX(x)
    }
}

/// Sets the cursor Y position for the next widget.
public struct SetCursorPosY: UIComponent {
    private let y: Float

    public init(_ y: Float) {
        self.y = y
    }

    public func render() {
        ImGui.SetCursorPosY(y)
    }
}

/// Offsets the cursor Y position by a delta from its current position.
public struct CursorOffsetY: UIComponent {
    private let dy: Float

    public init(_ dy: Float) {
        self.dy = dy
    }

    public func render() {
        ImGui.SetCursorPosY(ImGui.GetCursorPosY() + dy)
    }
}

/// Sets the cursor position (both X and Y) for the next widget.
public struct SetCursorPos: UIComponent {
    private let pos: ImVec2

    public init(_ pos: ImVec2) {
        self.pos = pos
    }

    public init(x: Float, y: Float) {
        self.pos = ImVec2(x, y)
    }

    public func render() {
        ImGui.SetCursorPos(pos)
    }
}

/// Provides the available content region size to a builder closure.
///
/// ```swift
/// ContentRegion { avail in
///     Child("##content", size: ImVec2(avail.x, avail.y)) { ... }
/// }
/// ```
public struct ContentRegion: UIComponent {
    private let content: (ImVec2) -> Void

    public init(@UIBuilder content: @escaping (ImVec2) -> Void) {
        self.content = content
    }

    public func render() {
        let avail = ImGui.GetContentRegionAvail()
        content(avail)
    }
}

/// Focuses a named window, bringing it to front.
public struct SetWindowFocus: UIComponent {
    private let name: String

    public init(_ name: String) {
        self.name = name
    }

    public func render() {
        Self.now(name)
    }

    /// Convenience for use inside action closures (non-builder context).
    @MainActor
    public static func now(_ name: String) {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.focusWindow(named: name)
        } else if ImGui.GetCurrentContext() != nil {
            // No context means no windows, as in unit tests.
            ImGui.SetWindowFocus(name)
        }
    }
}

/// Repositions a named window to absolute desktop coordinates.
public struct SetWindowPosition {
    @MainActor
    public static func now(_ name: String, x: Float, y: Float) {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.setWindowPosition(named: name, x: x, y: y)
        } else {
            ImGui.SetWindowPos(name, ImVec2(x, y), Int32(ImGuiCond_Always.rawValue))
        }
    }
}

/// Sets a named window's collapsed (WindowShade) state.
public struct SetWindowCollapsed: UIComponent {
    private let name: String
    private let collapsed: Bool

    public init(_ name: String, collapsed: Bool) {
        self.name = name
        self.collapsed = collapsed
    }

    public func render() {
        Self.now(name, collapsed: collapsed)
    }

    @MainActor
    public static func now(_ name: String, collapsed: Bool) {
        if NativeWindowManager.shared.isEnabled {
            NativeWindowManager.shared.setWindowCollapsed(named: name, collapsed: collapsed)
        } else {
            ImGui.SetWindowCollapsed(name, collapsed, 0)
        }
    }
}

/// Moves keyboard focus to the next widget (offset 0) or a relative offset.
public struct SetKeyboardFocusHere: UIComponent {
    private let offset: Int32

    public init(offset: Int32 = 0) {
        self.offset = offset
    }

    public func render() {
        ImGui.SetKeyboardFocusHere(offset)
    }
}

/// Calls a handler when the current window is focused.
public struct OnWindowFocused: UIComponent {
    private let flags: ImGuiFocusedFlags
    private let handler: () -> Void

    public init(_ flags: ImGuiFocusedFlags = ImGuiFocusedFlags(ImGuiFocusedFlags_RootAndChildWindows.rawValue),
                handler: @escaping () -> Void) {
        self.flags = flags
        self.handler = handler
    }

    public func render() {
        if ImGui.IsWindowFocused(flags) {
            handler()
        }
    }
}

/// Calls a handler each frame with the current window position and size.
public struct OnWindowGeometry: UIComponent {
    private let handler: (ImVec2, ImVec2) -> Void

    public init(handler: @escaping (ImVec2, ImVec2) -> Void) {
        self.handler = handler
    }

    public func render() {
        let pos = ImGui.GetWindowPos()
        let size = ImGui.GetWindowSize()
        handler(pos, size)
    }
}

/// Calls `ImGui::Dummy` to add an invisible item of a given size for layout purposes.
public struct Dummy: UIComponent {
    private let size: ImVec2

    public init(size: ImVec2) {
        self.size = size
    }

    public init(width: Float, height: Float) {
        self.size = ImVec2(width, height)
    }

    public func render() {
        ImGui.Dummy(size)
    }
}

/// Calls `ImGui::Indent` to increase the indentation level.
public struct Indent: UIComponent {
    private var indentWidth: Float

    public init(_ indentWidth: Float = 0.0) {
        self.indentWidth = indentWidth
    }

    public func render() {
        ImGui.Indent(indentWidth)
    }
}

/// Calls `ImGui::Unindent` to decrease the indentation level.
public struct Unindent: UIComponent {
    private var indentWidth: Float

    public init(_ indentWidth: Float = 0.0) {
        self.indentWidth = indentWidth
    }

    public func render() {
        ImGui.Unindent(indentWidth)
    }
}

/// Wraps `BeginDisabled`/`EndDisabled` to disable a group of widgets.
public struct BeginDisabled: UIComponent {
    private var disabled: Bool
    private let content: () -> Void

    public init(
        _ disabled: Bool = true,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.disabled = disabled
        self.content = content
    }

    public func render() {
        ImGui.BeginDisabled(disabled)
        content()
        ImGui.EndDisabled()
    }

    /// Sets whether the content is disabled.
    public func disabled(_ disabled: Bool) -> BeginDisabled {
        var copy = self
        copy.disabled = disabled
        return copy
    }
}

/// Wraps `PushItemWidth`/`PopItemWidth` to set the width of input widgets for contained children.
public struct PushItemWidth: UIComponent {
    private let width: Float
    private let content: () -> Void

    public init(
        _ width: Float,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.width = width
        self.content = content
    }

    public func render() {
        ImGui.PushItemWidth(width)
        content()
        ImGui.PopItemWidth()
    }
}

/// Calls `ImGui::SetNextItemWidth` to set the width of the next input widget.
public struct SetNextItemWidth: UIComponent {
    private let width: Float

    public init(_ width: Float) {
        self.width = width
    }

    public func render() {
        ImGui.SetNextItemWidth(width)
    }
}

/// Calls `ImGui::AlignTextToFramePadding` to vertically align text baseline
/// to match the frame padding of surrounding framed items.
public struct AlignTextToFramePadding: UIComponent {
    public init() {}

    public func render() {
        ImGui.AlignTextToFramePadding()
    }
}

/// Calls `ImGui::Bullet` to render a bullet point.
public struct Bullet: UIComponent {
    public init() {}

    public func render() {
        ImGui.Bullet()
    }
}

/// Calls `ImGui::SetScrollHereY` to scroll the current scrollable region to the cursor Y position.
public struct ScrollHereY: UIComponent {
    private let centerYRatio: Float

    public init(_ centerYRatio: Float = 1.0) {
        self.centerYRatio = centerYRatio
    }

    public func render() {
        ImGui.SetScrollHereY(centerYRatio)
    }
}
