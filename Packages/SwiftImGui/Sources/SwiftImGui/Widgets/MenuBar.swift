import CImGui
import Foundation

/// One entry in the app's menu bar.
///
/// The menu bar is described once, as a tree of these entries. macOS shows it as the system menu bar
/// (`NativeMenuController`), and the browser build draws it at the top of the page (`MenuBar`).
/// For a menu inside a window, such as a context menu, use `Menu` and `MenuItem`.
public protocol MenuBarElement {}

/// A menu, or a submenu inside another menu.
public struct MenuBarMenu: MenuBarElement {
    public let title: String
    public let children: [any MenuBarElement]

    public init(_ title: String, @MenuBarBuilder content: () -> [any MenuBarElement]) {
        self.title = title
        self.children = content()
    }
}

/// A menu item. `isEnabled` and `isChecked` are asked each time the menu is shown.
public struct MenuBarItem: MenuBarElement {
    public let title: String
    /// Tells items with the same title apart, such as two windows in the Window menu.
    public let id: String
    public let shortcut: MenuBarShortcut?
    public let isEnabled: () -> Bool
    public let isChecked: () -> Bool
    public let action: () -> Void

    public init(
        _ title: String,
        id: String? = nil,
        shortcut: MenuBarShortcut? = nil,
        isEnabled: @escaping () -> Bool = { true },
        isChecked: @escaping () -> Bool = { false },
        action: @escaping () -> Void
    ) {
        self.title = title
        self.id = id ?? title
        self.shortcut = shortcut
        self.isEnabled = isEnabled
        self.isChecked = isChecked
        self.action = action
    }
}

/// A separator line in a menu.
public struct MenuBarSeparator: MenuBarElement {
    public init() {}
}

/// Entries that are built again each time the menu is shown.
public struct MenuBarDynamic: MenuBarElement {
    public let content: () -> [any MenuBarElement]

    public init(@MenuBarBuilder content: @escaping () -> [any MenuBarElement]) {
        self.content = content
    }
}

/// The key pressed together with Command for a menu item.
public enum MenuBarShortcut: Equatable, Sendable, ExpressibleByStringLiteral {
    /// A character key, in lower case.
    case key(String)
    case upArrow
    case delete

    public init(stringLiteral value: String) {
        self = .key(value)
    }

    /// The text shown beside the item, such as "Cmd+K".
    public var label: String {
        switch self {
        case .key(let key): ShortcutText.shown("Cmd+\(key.uppercased())")
        case .upArrow: ShortcutText.shown("Cmd+Up")
        case .delete: ShortcutText.shown("Cmd+Delete")
        }
    }
}

/// How the keys of a shortcut are called on this computer.
public enum ShortcutText {
    /// Whether Ctrl does what Command does on a Mac.
    public static let usesControl: Bool = {
        #if os(Linux)
        // Pictures for the website show the Mac app.
        ProcessInfo.processInfo.environment["AFTERTALK_CAPTURE_PLATFORM"] != "macos"
        #else
        false
        #endif
    }()

    /// `text` with the Mac's "Cmd+" and "Delete" in the words of this computer's keyboard.
    public static func shown(_ text: String, usesControl: Bool = ShortcutText.usesControl) -> String {
        guard usesControl else { return text }
        return text.replacingOccurrences(of: "Cmd+Delete", with: "Ctrl+Backspace")
            .replacingOccurrences(of: "Cmd+", with: "Ctrl+")
    }
}

extension MenuBarItem {
    /// The command for `shortcut` that can be used now, as the system menu bar of a Mac finds it.
    ///
    /// Entries of a ``MenuBarDynamic`` have no shortcuts and are not built for this.
    public static func enabled(for shortcut: MenuBarShortcut, in elements: [any MenuBarElement]) -> MenuBarItem? {
        for element in elements {
            switch element {
            case let item as MenuBarItem where item.shortcut == shortcut && item.isEnabled():
                return item
            case let menu as MenuBarMenu:
                if let item = enabled(for: shortcut, in: menu.children) { return item }
            default:
                continue
            }
        }
        return nil
    }
}

/// Result builder for the entries of a menu bar or a menu.
@resultBuilder
public enum MenuBarBuilder {
    public static func buildBlock(_ components: [any MenuBarElement]...) -> [any MenuBarElement] {
        components.flatMap { $0 }
    }

    public static func buildExpression(_ element: any MenuBarElement) -> [any MenuBarElement] {
        [element]
    }

    public static func buildExpression(_ elements: [any MenuBarElement]) -> [any MenuBarElement] {
        elements
    }

    public static func buildOptional(_ component: [any MenuBarElement]?) -> [any MenuBarElement] {
        component ?? []
    }

    public static func buildEither(first: [any MenuBarElement]) -> [any MenuBarElement] {
        first
    }

    public static func buildEither(second: [any MenuBarElement]) -> [any MenuBarElement] {
        second
    }

    public static func buildArray(_ components: [[any MenuBarElement]]) -> [any MenuBarElement] {
        components.flatMap { $0 }
    }
}

/// Draws a menu bar at the top of the screen, for hosts that have no menu bar of their own.
public struct MenuBar: UIComponent {
    private let menus: [any MenuBarElement]

    public init(_ menus: [any MenuBarElement]) {
        self.menus = menus
    }

    public func render() {
        guard ImGui.BeginMainMenuBar() else { return }
        Self.draw(menus)
        ImGui.EndMainMenuBar()
    }

    private static func draw(_ elements: [any MenuBarElement]) {
        for element in elements {
            switch element {
            case let menu as MenuBarMenu:
                if ImGui.BeginMenu(menu.title, true) {
                    draw(menu.children)
                    ImGui.EndMenu()
                }
            case let item as MenuBarItem:
                ImGui.PushID(Int32(truncatingIfNeeded: item.id.hashValue))
                if ImGui.MenuItem(item.title, item.shortcut?.label, item.isChecked(), item.isEnabled()) {
                    item.action()
                }
                ImGui.PopID()
            case let dynamic as MenuBarDynamic:
                draw(dynamic.content())
            default:
                ImGui.Separator()
            }
        }
    }
}
