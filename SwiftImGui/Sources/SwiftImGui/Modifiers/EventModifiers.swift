import CImGui

extension UIComponent {
    /// Shows a text tooltip when the previous item is hovered.
    public func tooltip(_ text: String) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemHovered() {
                    ImGui.BeginTooltip()
                    ImGui.TextUnformatted(text)
                    ImGui.EndTooltip()
                }
            }
        )
    }

    /// Shows a rich tooltip built from content when the previous item is hovered.
    public func tooltip(@UIBuilder content: @escaping () -> [UIComponent]) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemHovered() {
                    ImGui.BeginTooltip()
                    for component in content() {
                        component.render()
                    }
                    ImGui.EndTooltip()
                }
            }
        )
    }

    /// Shows a right-click context menu on the previous item.
    public func contextMenu(@UIBuilder content: @escaping () -> [UIComponent]) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.BeginPopupContextItem() {
                    for component in content() {
                        component.render()
                    }
                    ImGui.EndPopup()
                }
            }
        )
    }

    /// Calls the handler when the previous item is hovered.
    public func onHover(_ handler: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemHovered() {
                    handler()
                }
            }
        )
    }

    /// Calls the handler when the previous item is active (held).
    public func onActive(_ handler: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemActive() {
                    handler()
                }
            }
        )
    }

    /// Calls the handler when the previous item is clicked with the given mouse button.
    public func onClicked(_ button: ImGuiMouseButton = 0, _ handler: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemClicked(button) {
                    handler()
                }
            }
        )
    }

    /// Calls the handler when the previous item has been edited (e.g. slider moved, text input changed).
    public func onEdited(_ handler: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemEdited() {
                    handler()
                }
            }
        )
    }

    /// Calls the handler when the previous item has just become active.
    public func onActivated(_ handler: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemActivated() {
                    handler()
                }
            }
        )
    }

    /// Calls the handler when the previous item has just become inactive.
    public func onDeactivated(_ handler: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemDeactivated() {
                    handler()
                }
            }
        )
    }

    /// Calls the handler when the previous item has been deactivated after being edited.
    public func onDeactivatedAfterEdit(_ handler: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemDeactivatedAfterEdit() {
                    handler()
                }
            }
        )
    }
}
