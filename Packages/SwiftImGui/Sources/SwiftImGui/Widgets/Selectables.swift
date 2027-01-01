import CImGui

// MARK: - Selectable

/// A selectable item in a list. Can be used standalone or within a `ListBox`.
public struct Selectable: UIComponent {
    private let label: String
    private var selected: Binding<Bool>?
    private var flags: ImGuiSelectableFlags
    private var size: ImVec2
    private var action: (() -> Void)?

    /// Creates a simple selectable (stateless, fires action on click).
    public init(_ label: String, flags: ImGuiSelectableFlags = ImGuiSelectableFlags(0), size: ImVec2 = ImVec2(0, 0), action: (() -> Void)? = nil) {
        self.label = label
        self.selected = nil
        self.flags = flags
        self.size = size
        self.action = action
    }

    /// Creates a selectable bound to a Bool value.
    public init(_ label: String, selected: Binding<Bool>, flags: ImGuiSelectableFlags = ImGuiSelectableFlags(0), size: ImVec2 = ImVec2(0, 0), action: (() -> Void)? = nil) {
        self.label = label
        self.selected = selected
        self.flags = flags
        self.size = size
        self.action = action
    }

    public func flags(_ flags: ImGuiSelectableFlags) -> Selectable {
        var copy = self; copy.flags = flags; return copy
    }

    public func size(_ size: ImVec2) -> Selectable {
        var copy = self; copy.size = size; return copy
    }

    /// Sets the action closure called when the selectable is clicked.
    public func onPress(_ action: @escaping () -> Void) -> Selectable {
        var copy = self; copy.action = action; return copy
    }

    public func render() {
        let clicked: Bool
        if let selected {
            clicked = selected.withUnsafeMutablePointer { ptr in
                ImGui.Selectable(label, ptr, flags, size)
            }
        } else {
            clicked = ImGui.Selectable(label, false, flags, size)
        }
        if clicked {
            action?()
            // In native multi-window combo popups, selecting an item closes the popup cleanly.
            // A list in a dialog stays open.
            if NativeWindowManager.shared.isEnabled,
               NativeWindowManager.shared.isRenderingPopup,
               (flags & Int32(ImGuiSelectableFlags_NoAutoClosePopups.rawValue)) == 0 {
                NativeWindowManager.shared.closeCurrentOverlay()
            }
        }
    }
}

// MARK: - Combo

/// A combo box (drop-down) widget.
/// In native multi-window mode, the dropdown menu renders in a child OS popup window
/// (`NSWindow` on macOS, `SDL_CreatePopupWindow` / `xdg_popup` on Linux) so Combos near
/// dialog edges never clip against their parent window.
public struct Combo: UIComponent {
    private let label: String
    private let renderBlock: () -> Void

    /// Creates a combo box from an array of string items.
    public init(_ label: String, currentItem: Binding<Int32>, items: [String], heightInItems: Int32 = -1) {
        self.label = label
        self.renderBlock = {
            if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
                let idx = Int(currentItem.value)
                let preview = (idx >= 0 && idx < items.count) ? items[idx] : ""
                let popupId = "##native_combo_\(label)"
                let isOpen = NativeWindowManager.shared.isPopupOpen(id: popupId)
                var bbMin = ImVec2(0, 0)
                var bbMax = ImVec2(0, 0)
                let clicked = label.withCString { labelCStr in
                    preview.withCString { previewCStr in
                        CImGui_RenderComboButton(labelCStr, previewCStr, 0, isOpen, &bbMin, &bbMax)
                    }
                }
                if clicked {
                    let maxCount = heightInItems > 0 ? heightInItems : 8
                    let maxH = Float(maxCount) * max(18.0, ImGui.GetTextLineHeightWithSpacing()) + 12.0
                    NativeWindowManager.shared.toggleComboPopup(
                        id: popupId,
                        anchor: ImVec2(bbMin.x, bbMax.y),
                        minWidth: max(80.0, bbMax.x - bbMin.x),
                        maxHeight: maxH
                    )
                } else if !ImGui.IsMouseDown(0) {
                    NativeWindowManager.shared.clearPopupDismissedOnMouseDown(id: popupId)
                }
                if NativeWindowManager.shared.isPopupOpen(id: popupId) {
                    NativeWindowManager.shared.enqueueComboPopup(id: popupId) {
                        for (i, item) in items.enumerated() {
                            // Two items may have the same text.
                            ImGui.PushID(Int32(i))
                            defer { ImGui.PopID() }
                            let isSelected = (Int(currentItem.value) == i)
                            if ImGui.Selectable(MenuLabel.literal(item), isSelected, 0, ImVec2(0, 0)) {
                                currentItem.setIfChanged(Int32(i))
                                NativeWindowManager.shared.closeCurrentOverlay()
                            }
                            if isSelected {
                                ImGui.SetItemDefaultFocus()
                            }
                        }
                    }
                }
                return
            }

            // Single-window / headless mode: standard Dear ImGui Combo.
            // An empty item would end the list.
            let joined = items.map { MenuLabel.literal($0) }.joined(separator: "\0") + "\0"
            currentItem.withUnsafeMutablePointer { ptr in
                _ = ImGui.Combo(label, ptr, joined, heightInItems)
            }
        }
    }

    /// Creates a combo using a callback-based approach with BeginCombo/EndCombo.
    public init(_ label: String, previewValue: String, flags: ImGuiComboFlags = ImGuiComboFlags(0), @UIBuilder content: @escaping () -> Void) {
        self.label = label
        let children = content
        self.renderBlock = {
            if NativeWindowManager.shared.isEnabled && NativeWindowManager.shared.currentRenderingWindowKey != nil {
                let popupId = "##native_combo_\(label)"
                let isOpen = NativeWindowManager.shared.isPopupOpen(id: popupId)
                var bbMin = ImVec2(0, 0)
                var bbMax = ImVec2(0, 0)
                let clicked = label.withCString { labelCStr in
                    previewValue.withCString { previewCStr in
                        CImGui_RenderComboButton(labelCStr, previewCStr, flags, isOpen, &bbMin, &bbMax)
                    }
                }
                if clicked {
                    let maxItems: Float = (flags & Int32(ImGuiComboFlags_HeightSmall.rawValue)) != 0 ? 4
                        : ((flags & Int32(ImGuiComboFlags_HeightLarge.rawValue)) != 0 ? 20 : 8)
                    let maxH = maxItems * max(18.0, ImGui.GetTextLineHeightWithSpacing()) + 12.0
                    NativeWindowManager.shared.toggleComboPopup(
                        id: popupId,
                        anchor: ImVec2(bbMin.x, bbMax.y),
                        minWidth: max(80.0, bbMax.x - bbMin.x),
                        maxHeight: maxH
                    )
                } else if !ImGui.IsMouseDown(0) {
                    NativeWindowManager.shared.clearPopupDismissedOnMouseDown(id: popupId)
                }
                if NativeWindowManager.shared.isPopupOpen(id: popupId) {
                    NativeWindowManager.shared.enqueueComboPopup(id: popupId, content: children)
                }
                return
            }

            if ImGui.BeginCombo(label, previewValue, flags) {
                children()
                ImGui.EndCombo()
            }
        }
    }

    public func render() {
        renderBlock()
    }
}
