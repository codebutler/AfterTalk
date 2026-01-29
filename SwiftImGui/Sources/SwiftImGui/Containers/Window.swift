import CImGui

/// A top-level ImGui window created with Begin/End.
///
/// Always calls `ImGui.End()` regardless of whether `Begin` returns true,
/// as required by the ImGui API contract.
///
/// Usage:
/// ```swift
/// Window("My Window") {
///     Text("Hello")
/// }
/// ```
///
/// With an open binding:
/// ```swift
/// Window("Closable", open: $showWindow) {
///     Text("Close me via the X button")
/// }
/// ```
public struct Window: UIComponent {
    let name: String
    var open: Binding<Bool>?
    var flags: ImGuiWindowFlags
    let content: [UIComponent]

    @discardableResult
    public init(
        _ name: String,
        open: Binding<Bool>? = nil,
        flags: ImGuiWindowFlags = 0,
        @UIBuilder content: () -> [UIComponent]
    ) {
        self.name = name
        self.open = open
        self.flags = flags
        self.content = content()
        render()
    }

    public func render() {
        let visible: Bool
        if var open {
            visible = open.withUnsafeMutablePointer { ptr in
                ImGui.Begin(name, ptr, flags)
            }
        } else {
            visible = ImGui.Begin(name, nil, flags)
        }

        if visible {
            for component in content {
                component.render()
            }
        }

        ImGui.End()
    }

    // MARK: - Modifiers

    /// Returns a copy with the specified window flags.
    public func windowFlags(_ flags: ImGuiWindowFlags) -> Window {
        var copy = self
        copy.flags = flags
        return copy
    }
}
