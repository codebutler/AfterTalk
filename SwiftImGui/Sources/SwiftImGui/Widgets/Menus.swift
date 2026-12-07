import CImGui

/// Wraps `BeginMenuBar`/`EndMenuBar` to create a menu bar within a window.
public struct MenuBar: UIComponent {
    private let content: () -> Void

    public init(@UIBuilder content: @escaping () -> Void) {
        self.content = content
    }

    public func render() {
        if ImGui.BeginMenuBar() {
            content()
            ImGui.EndMenuBar()
        }
    }
}

/// Wraps `BeginMainMenuBar`/`EndMainMenuBar` to create the application-level main menu bar.
public struct MainMenuBar: UIComponent {
    private let content: () -> Void

    public init(@UIBuilder content: @escaping () -> Void) {
        self.content = content
    }

    public func render() {
        if ImGui.BeginMainMenuBar() {
            content()
            ImGui.EndMainMenuBar()
        }
    }
}

/// Wraps `BeginMenu`/`EndMenu` to create a menu within a menu bar or another menu.
public struct Menu: UIComponent {
    private let label: String
    private var enabled: Bool
    private let content: () -> Void

    public init(
        _ label: String,
        enabled: Bool = true,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.label = label
        self.enabled = enabled
        self.content = content
    }

    public func render() {
        if ImGui.BeginMenu(label, enabled) {
            content()
            ImGui.EndMenu()
        }
    }

    /// Sets whether the menu is enabled.
    public func enabled(_ enabled: Bool) -> Menu {
        var copy = self
        copy.enabled = enabled
        return copy
    }
}

/// Wraps `ImGui::MenuItem` to create a clickable menu item.
public struct MenuItem: UIComponent {
    private let label: String
    private var shortcut: String?
    private var selected: Binding<Bool>?
    private var enabled: Bool
    private var action: (() -> Void)?

    public init(
        _ label: String,
        shortcut: String? = nil,
        selected: Binding<Bool>? = nil,
        enabled: Bool = true,
        action: (() -> Void)? = nil
    ) {
        self.label = label
        self.shortcut = shortcut
        self.selected = selected
        self.enabled = enabled
        self.action = action
    }

    public func render() {
        if let selected {
            selected.withUnsafeMutablePointer { selectedPtr in
                let clicked: Bool
                if let shortcut {
                    clicked = shortcut.withCString { shortcutCStr in
                        ImGui.MenuItem(label, shortcutCStr, selectedPtr, enabled)
                    }
                } else {
                    clicked = ImGui.MenuItem(label, nil, selectedPtr, enabled)
                }
                if clicked {
                    action?()
                }
            }
        } else {
            if ImGui.MenuItem(label, shortcut, false, enabled) {
                action?()
            }
        }
    }

    /// Sets the keyboard shortcut display text.
    public func shortcut(_ shortcut: String) -> MenuItem {
        var copy = self
        copy.shortcut = shortcut
        return copy
    }

    /// Sets whether the item is enabled.
    public func enabled(_ enabled: Bool) -> MenuItem {
        var copy = self
        copy.enabled = enabled
        return copy
    }

    /// Sets the action to perform when clicked.
    public func action(_ action: @escaping () -> Void) -> MenuItem {
        var copy = self
        copy.action = action
        return copy
    }
}
