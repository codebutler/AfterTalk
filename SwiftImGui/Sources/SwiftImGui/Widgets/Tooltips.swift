import CImGui

/// Wraps `BeginTooltip`/`EndTooltip` to display a tooltip with arbitrary content.
public struct Tooltip: UIComponent {
    private let content: [UIComponent]

    public init(@UIBuilder content: () -> [UIComponent]) {
        self.content = content()
    }

    public func render() {
        if ImGui.BeginTooltip() {
            for component in content {
                component.render()
            }
            ImGui.EndTooltip()
        }
    }
}

/// Wraps `BeginItemTooltip`/`EndItemTooltip` to display a tooltip for the previously declared item.
/// Only renders content if the item is hovered.
public struct ItemTooltip: UIComponent {
    private let content: [UIComponent]

    public init(@UIBuilder content: () -> [UIComponent]) {
        self.content = content()
    }

    public func render() {
        if ImGui.BeginItemTooltip() {
            for component in content {
                component.render()
            }
            ImGui.EndTooltip()
        }
    }
}

/// Wraps `ImGui::SetItemTooltip` to display a simple text tooltip for the previously declared item.
public struct SetItemTooltip: UIComponent {
    private let text: String

    public init(_ text: String) {
        self.text = text
    }

    public func render() {
        if ImGui.IsItemHovered(0) {
            if ImGui.BeginTooltip() {
                ImGui.TextUnformatted(text, nil)
                ImGui.EndTooltip()
            }
        }
    }
}
