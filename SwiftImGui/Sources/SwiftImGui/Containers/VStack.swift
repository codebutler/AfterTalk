import CImGui

/// Lays out child components vertically, which is ImGui's default behavior.
///
/// This container is provided for symmetry with `HStack` and to make
/// vertical grouping explicit in the declarative DSL. It wraps its
/// children in a `BeginGroup` / `EndGroup` so the stack behaves as
/// a single layout item.
///
/// Usage:
/// ```swift
/// VStack {
///     Text("Top")
///     Text("Bottom")
/// }
/// ```
///
/// With custom spacing:
/// ```swift
/// VStack(spacing: 10) {
///     Text("A")
///     Text("B")
/// }
/// ```
public struct VStack: UIComponent {
    var spacing: Float?
    let content: () -> Void

    /// Creates a vertical layout container.
    /// - Parameters:
    ///   - spacing: Vertical spacing between items. Pass `nil` to use
    ///     ImGui's default item spacing.
    ///   - content: The child components to lay out vertically.
    public init(
        spacing: Float? = nil,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.spacing = spacing
        self.content = content
    }

    public func render() {
        ImGui.BeginGroup()

        content()

        ImGui.EndGroup()
    }

    // MARK: - Modifiers

    /// Returns a copy with the specified spacing.
    public func spacing(_ spacing: Float?) -> VStack {
        var copy = self
        copy.spacing = spacing
        return copy
    }
}
