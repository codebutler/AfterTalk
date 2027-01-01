import CImGui

extension UIComponent {
    /// Shows a text tooltip while the previous item is hovered and its window has focus.
    public func tooltip(_ text: String, allowWhenDisabled: Bool = false) -> ModifiedComponent {
        let flags: ImGuiHoveredFlags = allowWhenDisabled ? ImGuiHoveredFlags(ImGuiHoveredFlags_AllowWhenDisabled.rawValue) : 0
        return modifier(
            after: {
                if ImGui.IsItemHovered(flags) {
                    // An item reached with the keyboard also counts as hovered, wherever the pointer is.
                    let (min, max) = (ImGui.GetItemRectMin(), ImGui.GetItemRectMax())
                    let underPointer = ImGui.IsMouseHoveringRect(min, max)
                    Tooltip.show(text, at: underPointer ? .pointer : .below(min: min, max: max))
                }
            }
        )
    }

    /// Shows a right-click (or Shift+F10 / Menu key) context menu on the previous item.
    public func contextMenu(@UIBuilder content: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                let itemID = ImGui.GetItemID()
                let io = ImGui.GetIO()
                let keyboardMenuKey = CImGui_IsNavFocusOnItem(itemID) && !io.pointee.WantTextInput && (
                    ImGui.IsKeyPressed(ImGuiKey_Menu, false) ||
                    (io.pointee.KeyShift && ImGui.IsKeyPressed(ImGuiKey_F10, false))
                )
                if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
                    let popupKey = "##ctx_item_\(itemID)"
                    if ImGui.IsItemHovered(0) && ImGui.IsMouseReleased(ImGuiMouseButton(ImGuiMouseButton_Right.rawValue)) {
                        NativeWindowManager.shared.openPopup(id: popupKey, anchor: ImGui.GetMousePos())
                    } else if keyboardMenuKey {
                        let rMin = ImGui.GetItemRectMin()
                        let rMax = ImGui.GetItemRectMax()
                        NativeWindowManager.shared.openPopup(id: popupKey, anchor: ImVec2(rMin.x + 8, rMax.y))
                    }
                    if NativeWindowManager.shared.isPopupOpen(id: popupKey) {
                        NativeWindowManager.shared.enqueueMenuPopup(id: popupKey, content: content)
                    }
                } else {
                    if keyboardMenuKey {
                        ImGui.OpenPopup("##ctx_item_kbd_\(itemID)", 0)
                    }
                    if ImGui.BeginPopupContextItem() {
                        content()
                        ImGui.EndPopup()
                    }
                    if ImGui.BeginPopup("##ctx_item_kbd_\(itemID)", 0) {
                        content()
                        ImGui.EndPopup()
                    }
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

    /// Calls the handler when the previous item is double-clicked.
    /// Uses `IsItemHovered` so it respects window occlusion automatically.
    public func onDoubleClicked(_ button: ImGuiMouseButton = 0, _ handler: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                if ImGui.IsItemHovered(0) && ImGui.IsMouseDoubleClicked(button) {
                    handler()
                }
            }
        )
    }

    /// Calls the handler when Return is pressed while the previous item has the keyboard focus. The shortcuts of the
    /// window that give way to a focused control don't see the key.
    public func onReturnKey(_ handler: @escaping () -> Void) -> ModifiedComponent {
        modifier(
            after: {
                if CImGui_IsNavFocusOnItem(ImGui.GetItemID()),
                   ImGui.IsKeyPressed(ImGuiKey_Enter, false) || ImGui.IsKeyPressed(ImGuiKey_KeypadEnter, false) {
                    KeyboardNavState.shared.markEnterConsumed()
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
