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
    public init(_ label: String, flags: ImGuiSelectableFlags = ImGuiSelectableFlags(0), size: ImVec2 = ImVec2(x: 0, y: 0), action: (() -> Void)? = nil) {
        self.label = label
        self.selected = nil
        self.flags = flags
        self.size = size
        self.action = action
    }

    /// Creates a selectable bound to a Bool value.
    public init(_ label: String, selected: Binding<Bool>, flags: ImGuiSelectableFlags = ImGuiSelectableFlags(0), size: ImVec2 = ImVec2(x: 0, y: 0), action: (() -> Void)? = nil) {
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
        if var selected {
            clicked = selected.withUnsafeMutablePointer { ptr in
                ImGui.Selectable(label, ptr, flags, size)
            }
        } else {
            clicked = ImGui.Selectable(label, false, flags, size)
        }
        if clicked {
            action?()
        }
    }
}

// MARK: - Combo

/// A combo box (drop-down) widget.
public struct Combo: UIComponent {
    private let label: String
    private let renderBlock: () -> Void

    /// Creates a combo box from an array of string items.
    /// - Parameters:
    ///   - label: The widget label.
    ///   - currentItem: Binding to the selected index.
    ///   - items: Array of display strings.
    ///   - heightInItems: Maximum number of visible items in the popup (default -1 = use default height).
    public init(_ label: String, currentItem: Binding<Int32>, items: [String], heightInItems: Int32 = -1) {
        self.label = label
        self.renderBlock = {
            // Build a null-separated string list terminated by double null.
            let joined = items.joined(separator: "\0") + "\0"
            currentItem.withUnsafeMutablePointer { ptr in
                _ = ImGui.Combo(label, ptr, joined, heightInItems)
            }
        }
    }

    /// Creates a combo using a callback-based approach with BeginCombo/EndCombo.
    /// - Parameters:
    ///   - label: The widget label.
    ///   - previewValue: The string shown when the combo is closed.
    ///   - flags: Combo flags.
    ///   - content: Child components rendered inside the combo popup.
    public init(_ label: String, previewValue: String, flags: ImGuiComboFlags = ImGuiComboFlags(0), @UIBuilder content: () -> [UIComponent]) {
        self.label = label
        let children = content()
        self.renderBlock = {
            if ImGui.BeginCombo(label, previewValue, flags) {
                for child in children {
                    child.render()
                }
                ImGui.EndCombo()
            }
        }
    }

    public func render() {
        renderBlock()
    }
}
