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
    let content: [UIComponent]

    /// Creates a vertical layout container.
    /// - Parameters:
    ///   - spacing: Vertical spacing between items. Pass `nil` to use
    ///     ImGui's default item spacing.
    ///   - content: The child components to lay out vertically.
    public init(
        spacing: Float? = nil,
        @UIBuilder content: () -> [UIComponent]
    ) {
        self.spacing = spacing
        self.content = content()
    }

    public func render() {
        ImGui.BeginGroup()

        if let spacing {
            let style = ImGui.GetStyle().pointee
            let defaultSpacing = style.ItemSpacing.y

            for (index, component) in content.enumerated() {
                if index > 0 {
                    let delta = spacing - defaultSpacing
                    if abs(delta) > 0.01 {
                        ImGui.Dummy(ImVec2(x: 0, y: delta))
                    }
                }
                component.render()
            }
        } else {
            for component in content {
                component.render()
            }
        }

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
