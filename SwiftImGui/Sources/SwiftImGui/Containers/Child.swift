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
    var navFlattened: Bool
    let content: () -> Void

    public init(
        _ id: String,
        size: ImVec2 = ImVec2(0, 0),
        childFlags: ImGuiChildFlags = 0,
        windowFlags: ImGuiWindowFlags = 0,
        navFlattened: Bool = true,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.id = id
        self.size = size
        self.childFlags = childFlags
        self.windowFlags = windowFlags
        self.navFlattened = navFlattened
        self.content = content
    }

    public func render() {
        let effectiveChildFlags = navFlattened
            ? (childFlags | ImGuiChildFlags(ImGuiChildFlags_NavFlattened.rawValue))
            : childFlags
        let visible = ImGui.BeginChild(id, size, effectiveChildFlags, windowFlags)

        if visible {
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

    /// Controls whether Tab/arrow focus flows seamlessly across this child's boundary.
    public func navFlattened(_ flattened: Bool) -> Child {
        var copy = self
        copy.navFlattened = flattened
        return copy
    }
}
