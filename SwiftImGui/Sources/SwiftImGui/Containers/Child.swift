import CImGui

/// A child window region within a parent window.
///
/// Wraps `ImGui.BeginChild` / `ImGui.EndChild`. Child windows can have
/// their own scrolling region, border, and background.
///
/// Usage:
/// ```swift
/// Child("scrolling_region", size: ImVec2(0, 200), border: true) {
///     Text("Scrollable content")
/// }
/// ```
public struct Child: UIComponent {
    let id: String
    var size: ImVec2
    var childFlags: ImGuiChildFlags
    var windowFlags: ImGuiWindowFlags
    let content: () -> Void

    public init(
        _ id: String,
        size: ImVec2 = ImVec2(0, 0),
        childFlags: ImGuiChildFlags = 0,
        windowFlags: ImGuiWindowFlags = 0,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.id = id
        self.size = size
        self.childFlags = childFlags
        self.windowFlags = windowFlags
        self.content = content
    }

    public func render() {
        let visible = ImGui.BeginChild(id, size, childFlags, windowFlags)

        if visible {
            LayoutStack.pushVerticalScope()
            defer { LayoutStack.pop() }
            content()
        }

        ImGui.EndChild()
    }

    // MARK: - Modifiers

    /// Returns a copy with the specified size.
    public func size(_ size: ImVec2) -> Child {
        var copy = self
        copy.size = size
        return copy
    }

    /// Returns a copy with the specified child flags.
    public func childFlags(_ flags: ImGuiChildFlags) -> Child {
        var copy = self
        copy.childFlags = flags
        return copy
    }

    /// Returns a copy with the specified window flags.
    public func windowFlags(_ flags: ImGuiWindowFlags) -> Child {
        var copy = self
        copy.windowFlags = flags
        return copy
    }
}
