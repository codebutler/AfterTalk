import CImGui

/// Groups child components together so they can be treated as a single item
/// for layout purposes (e.g., `SameLine`, `IsItemHovered`).
///
/// Wraps `ImGui.BeginGroup` / `ImGui.EndGroup`.
///
/// Usage:
/// ```swift
/// Group {
///     Text("Line 1")
///     Text("Line 2")
/// }
/// ```
public struct Group: UIComponent {
    let content: [UIComponent]

    public init(
        @UIBuilder content: () -> [UIComponent]
    ) {
        self.content = content()
    }

    public func render() {
        ImGui.BeginGroup()

        for component in content {
            component.render()
        }

        ImGui.EndGroup()
    }
}
