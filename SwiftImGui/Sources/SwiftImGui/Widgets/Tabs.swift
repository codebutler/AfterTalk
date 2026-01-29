import CImGui

/// Wraps `BeginTabBar`/`EndTabBar` to create a tab bar container.
public struct TabBar: UIComponent {
    private let strId: String
    private var flags: Int32
    private let content: [UIComponent]

    public init(
        _ strId: String,
        flags: Int32 = 0,
        @UIBuilder content: () -> [UIComponent]
    ) {
        self.strId = strId
        self.flags = flags
        self.content = content()
    }

    public func render() {
        if ImGui.BeginTabBar(strId, flags) {
            for component in content {
                component.render()
            }
            ImGui.EndTabBar()
        }
    }

    /// Sets the tab bar flags.
    public func flags(_ flags: Int32) -> TabBar {
        var copy = self
        copy.flags = flags
        return copy
    }
}

/// Wraps `BeginTabItem`/`EndTabItem` to create a tab within a tab bar.
public struct TabItem: UIComponent {
    private let label: String
    private var open: Binding<Bool>?
    private var flags: Int32
    private let content: [UIComponent]

    public init(
        _ label: String,
        open: Binding<Bool>? = nil,
        flags: Int32 = 0,
        @UIBuilder content: () -> [UIComponent]
    ) {
        self.label = label
        self.open = open
        self.flags = flags
        self.content = content()
    }

    public func render() {
        let isOpen: Bool
        if let open {
            isOpen = open.withUnsafeMutablePointer { openPtr in
                ImGui.BeginTabItem(label, openPtr, flags)
            }
        } else {
            isOpen = ImGui.BeginTabItem(label, nil, flags)
        }
        if isOpen {
            for component in content {
                component.render()
            }
            ImGui.EndTabItem()
        }
    }

    /// Sets the tab item flags.
    public func flags(_ flags: Int32) -> TabItem {
        var copy = self
        copy.flags = flags
        return copy
    }
}

/// Wraps `ImGui::TabItemButton` to create a button that appears as a tab.
public struct TabItemButton: UIComponent {
    private let label: String
    private var flags: Int32
    private var action: (() -> Void)?

    public init(
        _ label: String,
        flags: Int32 = 0,
        action: (() -> Void)? = nil
    ) {
        self.label = label
        self.flags = flags
        self.action = action
    }

    public func render() {
        if ImGui.TabItemButton(label, flags) {
            action?()
        }
    }

    /// Sets the tab item button flags.
    public func flags(_ flags: Int32) -> TabItemButton {
        var copy = self
        copy.flags = flags
        return copy
    }

    /// Sets the action to perform when clicked.
    public func action(_ action: @escaping () -> Void) -> TabItemButton {
        var copy = self
        copy.action = action
        return copy
    }
}
