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
            // Build a null-separated string list terminated by double null.
            let joined = items.joined(separator: "\0") + "\0"
            currentItem.withUnsafeMutablePointer { ptr in
                _ = ImGui.ListBox(label, ptr, joined, Int32(items.count), heightInItems)
            }
        }
    }

    /// Creates a list box using BeginListBox/EndListBox for custom content.
    /// - Parameters:
    ///   - label: The widget label.
    ///   - size: The widget size (default 0,0 = auto).
    ///   - content: Child components rendered inside the list box.
    public init(_ label: String, size: ImVec2 = ImVec2(x: 0, y: 0), @UIBuilder content: () -> [UIComponent]) {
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
