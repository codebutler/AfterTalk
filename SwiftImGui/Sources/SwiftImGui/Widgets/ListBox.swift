import CImGui

// MARK: - ListBox

/// A list box widget displaying a scrollable list of items.
public struct ListBox: UIComponent {
    private let label: String
    private let renderBlock: () -> Void

    /// Creates a list box from an array of string items.
    /// - Parameters:
    ///   - label: The widget label.
    ///   - currentItem: Binding to the selected index.
    ///   - items: Array of display strings.
    ///   - heightInItems: Number of visible items (default -1 = use default calculation).
    public init(_ label: String, currentItem: Binding<Int32>, items: [String], heightInItems: Int32 = -1) {
        self.label = label
        self.renderBlock = {
            // Convert Swift strings to C string pointers for ImGui.
            // Use BeginListBox/EndListBox with Selectable to avoid the
            // complex C array-of-pointers signature.
            if ImGui.BeginListBox(label, ImVec2(0, 0)) {
                for i in 0..<items.count {
                    let isSelected = currentItem.value == Int32(i)
                    if ImGui.Selectable(items[i], isSelected, 0, ImVec2(0, 0)) {
                        currentItem.value = Int32(i)
                    }
                }
                ImGui.EndListBox()
            }
        }
    }

    /// Creates a list box using BeginListBox/EndListBox for custom content.
    /// - Parameters:
    ///   - label: The widget label.
    ///   - size: The widget size (default 0,0 = auto).
    ///   - content: Child components rendered inside the list box.
    public init(_ label: String, size: ImVec2 = ImVec2(0, 0), @UIBuilder content: () -> [UIComponent]) {
        self.label = label
        let children = content()
        self.renderBlock = {
            if ImGui.BeginListBox(label, size) {
                for child in children {
                    child.render()
                }
                ImGui.EndListBox()
            }
        }
    }

    public func render() {
        renderBlock()
    }
}
