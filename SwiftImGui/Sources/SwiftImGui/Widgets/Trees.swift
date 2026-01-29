import CImGui

// MARK: - TreeNode

/// A tree node that can be expanded/collapsed to reveal children content.
public struct TreeNode: UIComponent {
    private let label: String
    private var flags: ImGuiTreeNodeFlags
    private let children: [UIComponent]

    /// Creates a tree node with children built using the UI builder.
    public init(_ label: String, flags: ImGuiTreeNodeFlags = ImGuiTreeNodeFlags(0), @UIBuilder children: () -> [UIComponent]) {
        self.label = label
        self.flags = flags
        self.children = children()
    }

    /// Creates a tree node with an explicit children array.
    public init(_ label: String, flags: ImGuiTreeNodeFlags = ImGuiTreeNodeFlags(0), children: [UIComponent]) {
        self.label = label
        self.flags = flags
        self.children = children
    }

    public func flags(_ flags: ImGuiTreeNodeFlags) -> TreeNode {
        var copy = self; copy.flags = flags; return copy
    }

    public func render() {
        if ImGui.TreeNodeEx(label, flags) {
            for child in children {
                child.render()
            }
            ImGui.TreePop()
        }
    }
}

// MARK: - CollapsingHeader

/// A collapsing header that reveals children content when expanded.
/// Optionally supports a close button via the `visible` binding.
public struct CollapsingHeader: UIComponent {
    private let label: String
    private var flags: ImGuiTreeNodeFlags
    private var visible: Binding<Bool>?
    private let children: [UIComponent]

    /// Creates a collapsing header with children.
    /// - Parameters:
    ///   - label: The header label text.
    ///   - flags: Tree node flags.
    ///   - children: Child components shown when the header is open.
    public init(_ label: String, flags: ImGuiTreeNodeFlags = ImGuiTreeNodeFlags(0), @UIBuilder children: () -> [UIComponent]) {
        self.label = label
        self.flags = flags
        self.visible = nil
        self.children = children()
    }

    /// Creates a collapsing header with a close button.
    /// - Parameters:
    ///   - label: The header label text.
    ///   - visible: A binding that controls visibility. When the close button is pressed, this is set to false.
    ///   - flags: Tree node flags.
    ///   - children: Child components shown when the header is open.
    public init(_ label: String, visible: Binding<Bool>, flags: ImGuiTreeNodeFlags = ImGuiTreeNodeFlags(0), @UIBuilder children: () -> [UIComponent]) {
        self.label = label
        self.flags = flags
        self.visible = visible
        self.children = children()
    }

    public func flags(_ flags: ImGuiTreeNodeFlags) -> CollapsingHeader {
        var copy = self; copy.flags = flags; return copy
    }

    public func render() {
        let isOpen: Bool
        if var visible {
            isOpen = visible.withUnsafeMutablePointer { ptr in
                ImGui.CollapsingHeader(label, ptr, flags)
            }
        } else {
            isOpen = ImGui.CollapsingHeader(label, flags)
        }

        if isOpen {
            for child in children {
                child.render()
            }
        }
    }
}

// MARK: - SetNextItemOpen

/// Sets the next tree node / collapsing header open state.
public struct SetNextItemOpen: UIComponent {
    private let isOpen: Bool
    private var condition: ImGuiCond

    public init(_ isOpen: Bool, condition: ImGuiCond = ImGuiCond(0)) {
        self.isOpen = isOpen
        self.condition = condition
    }

    public func condition(_ cond: ImGuiCond) -> SetNextItemOpen {
        var copy = self; copy.condition = cond; return copy
    }

    public func render() {
        ImGui.SetNextItemOpen(isOpen, condition)
    }
}
