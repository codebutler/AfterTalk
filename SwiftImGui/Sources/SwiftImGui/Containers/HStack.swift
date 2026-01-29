import CImGui

/// Lays out child components horizontally using `ImGui.SameLine()`.
///
/// By default, ImGui places widgets vertically. `HStack` calls `SameLine`
/// between each child to arrange them in a horizontal row.
///
/// Usage:
/// ```swift
/// HStack {
///     Text("Left")
///     Text("Right")
/// }
/// ```
///
/// With custom spacing:
/// ```swift
/// HStack(spacing: 20) {
///     Text("A")
///     Text("B")
///     Text("C")
/// }
/// ```
public struct HStack: UIComponent {
    var spacing: Float
    let content: [UIComponent]

    /// Creates a horizontal layout container.
    /// - Parameters:
    ///   - spacing: Horizontal spacing between items. Pass a negative value
    ///     to use ImGui's default item spacing.
    ///   - content: The child components to lay out horizontally.
    public init(
        spacing: Float = -1,
        @UIBuilder content: () -> [UIComponent]
    ) {
        self.spacing = spacing
        self.content = content()
    }

    public func render() {
        for (index, component) in content.enumerated() {
            if index > 0 {
                ImGui.SameLine(0, spacing)
            }
            component.render()
        }
    }

    // MARK: - Modifiers

    /// Returns a copy with the specified spacing.
    public func spacing(_ spacing: Float) -> HStack {
        var copy = self
        copy.spacing = spacing
        return copy
    }
}
