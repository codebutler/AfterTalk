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
    let content: () -> Void

    /// Creates a horizontal layout container.
    /// - Parameters:
    ///   - spacing: Horizontal spacing between items. Pass a negative value
    ///     to use ImGui's default item spacing.
    ///   - content: The child components to lay out horizontally.
    public init(
        spacing: Float = -1,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.spacing = spacing
        self.content = content
    }

    public func render() {
        ImGui.BeginGroup()
        LayoutStack.pushHStack(spacing: spacing)
        defer {
            LayoutStack.pop()
            ImGui.EndGroup()
        }
        content()
    }

    // MARK: - Modifiers

    /// Returns a copy with the specified spacing.
    public func spacing(_ spacing: Float) -> HStack {
        var copy = self
        copy.spacing = spacing
        return copy
    }
}
