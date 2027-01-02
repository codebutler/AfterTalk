import CImGui

/// Makes names from other computers safe to show in a menu.
enum MenuLabel {
    /// `text` in a form that Dear ImGui shows as it is, for names that come from other computers.
    ///
    /// Dear ImGui takes what follows "##" for the identifier, and hides it. An empty label, or one that
    /// ends with "###", would get the identifier of its window, and Dear ImGui stops the app for that.
    static func literal(_ text: String) -> String {
        guard !text.isEmpty else { return " " }
        guard text.contains("##") else { return text }
        return String(text.flatMap { $0 == "#" ? ["#", " "] : [$0] })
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

/// Wraps `ImGui::MenuItem` to create a clickable menu item. The label is shown as it is, also with "##" in it.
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
        self.label = MenuLabel.literal(label)
        self.shortcut = shortcut.map { ShortcutText.shown($0) }
        self.selected = selected
        self.enabled = enabled
        self.action = action
    }

    public func render() {
        let clicked: Bool
        if let selected {
            clicked = selected.withUnsafeMutablePointer { selectedPtr in
                if let shortcut {
                    shortcut.withCString { shortcutCStr in
                        ImGui.MenuItem(label, shortcutCStr, selectedPtr, enabled)
                    }
                } else {
                    ImGui.MenuItem(label, nil, selectedPtr, enabled)
                }
            }
        } else {
            clicked = ImGui.MenuItem(label, shortcut, false, enabled)
        }
        // After the binding has its new value, which the action may read.
        if clicked { action?() }
    }

    /// Sets the keyboard shortcut display text.
    public func shortcut(_ shortcut: String) -> MenuItem {
        var copy = self
        copy.shortcut = ShortcutText.shown(shortcut)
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
