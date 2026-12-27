import CImGui

extension UIComponent {
    /// Places this component on the same line as the previous item.
    public func sameLine(offsetFromStartX: Float = 0, spacing: Float = -1) -> ModifiedComponent {
        modifier(
            before: { ImGui.SameLine(offsetFromStartX, spacing) }
        )
    }

    /// Renders the component with additional indentation.
    public func indent(_ width: Float = 0) -> ModifiedComponent {
        modifier(
            before: { ImGui.Indent(width) },
            after: { ImGui.Unindent(width) }
        )
    }

    /// Wraps the component in an ImGui group (BeginGroup/EndGroup).
    public func group() -> ModifiedComponent {
        modifier(
            before: { ImGui.BeginGroup() },
            after: { ImGui.EndGroup() }
        )
    }

    /// Vertically aligns text baseline with adjacent framed controls (InputText, Combo, Button).
    public func alignTextToFramePadding() -> ModifiedComponent {
        modifier(
            before: { ImGui.AlignTextToFramePadding() }
        )
    }
}
