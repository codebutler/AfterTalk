#if os(macOS)
import AppKit

// MARK: - Menu Element Protocol

/// A type that can produce an NSMenuItem for use in a native macOS menu bar.
public protocol NativeMenuElement {
    func makeNSMenuItem() -> NSMenuItem
}

// MARK: - NativeMenu

/// A submenu containing other menu elements, built with a result builder.
public struct NativeMenu: NativeMenuElement {
    public let title: String
    public let children: [NativeMenuElement]

    public init(_ title: String, @NativeMenuBuilder content: () -> [NativeMenuElement]) {
        self.title = title
        self.children = content()
    }

    public func makeNSMenuItem() -> NSMenuItem {
        let submenu = NSMenu(title: title)
        for child in children {
            submenu.addItem(child.makeNSMenuItem())
        }
        let item = NSMenuItem()
        item.submenu = submenu
        item.title = title
        return item
    }
}

// MARK: - NativeMenuItem

/// A single menu item with an optional keyboard shortcut and action.
public struct NativeMenuItem: NativeMenuElement {
    public let title: String
    public let shortcut: String
    let modifiers: NSEvent.ModifierFlags?
    let isChecked: (() -> Bool)?
    let isEnabled: (() -> Bool)?
    private let actionProvider: (NativeMenuController, Bool) -> (target: AnyObject?, action: Selector, trampoline: MenuActionTarget?)

    /// Creates a menu item with a closure action.
    public init(_ title: String, shortcut: String = "", modifiers: NSEvent.ModifierFlags? = nil, isEnabled: (() -> Bool)? = nil, action closure: @escaping () -> Void) {
        self.title = title
        self.shortcut = shortcut
        self.modifiers = modifiers
        self.isChecked = nil
        self.isEnabled = isEnabled
        self.actionProvider = { controller, isDynamic in
            let trampoline = MenuActionTarget(closure)
            if !isDynamic {
                controller.retainTrampoline(trampoline)
            }
            return (trampoline, #selector(MenuActionTarget.invoke), trampoline)
        }
    }

    /// Creates a toggling menu item that shows a checkmark reflecting `isChecked`.
    /// The action closure should toggle the underlying state.
    public init(_ title: String, shortcut: String = "", modifiers: NSEvent.ModifierFlags? = nil, isEnabled: (() -> Bool)? = nil, isChecked: @escaping () -> Bool, action closure: @escaping () -> Void) {
        self.title = title
        self.shortcut = shortcut
        self.modifiers = modifiers
        self.isChecked = isChecked
        self.isEnabled = isEnabled
        self.actionProvider = { controller, isDynamic in
            let trampoline = MenuActionTarget(closure)
            if !isDynamic {
                controller.retainTrampoline(trampoline)
            }
            return (trampoline, #selector(MenuActionTarget.invoke), trampoline)
        }
    }

    /// Creates a menu item with a selector action (uses the responder chain).
    public init(_ title: String, shortcut: String = "", modifiers: NSEvent.ModifierFlags? = nil, action selector: Selector) {
        self.title = title
        self.shortcut = shortcut
        self.modifiers = modifiers
        self.isChecked = nil
        self.isEnabled = nil
        self.actionProvider = { _, _ in
            return (nil, selector, nil)
        }
    }

    public func makeNSMenuItem() -> NSMenuItem {
        fatalError("Use makeNSMenuItem(controller:) instead")
    }

    func makeNSMenuItem(controller: NativeMenuController, isDynamic: Bool = false, dynamicTrampolines: inout [MenuActionTarget]) -> NSMenuItem {
        let (target, action, trampoline) = actionProvider(controller, isDynamic)
        if isDynamic, let trampoline {
            dynamicTrampolines.append(trampoline)
        }
        let item = NSMenuItem(title: title, action: action, keyEquivalent: shortcut)
        if let modifiers {
            item.keyEquivalentModifierMask = modifiers
        }
        item.target = target
        if let isChecked {
            item.state = isChecked() ? .on : .off
            if !isDynamic {
                controller.trackCheckedItem(item, isChecked: isChecked)
            }
        }
        if let isEnabled {
            item.isEnabled = isEnabled()
            if !isDynamic {
                controller.trackEnabledItem(item, isEnabled: isEnabled)
            }
        }
        return item
    }
}

// MARK: - NativeMenuDynamic

/// A dynamic section of menu items rebuilt each time its parent menu opens.
public struct NativeMenuDynamic: NativeMenuElement {
    let builder: () -> [NativeMenuElement]

    public init(@NativeMenuBuilder content: @escaping () -> [NativeMenuElement]) {
        self.builder = content
    }

    public func makeNSMenuItem() -> NSMenuItem {
        fatalError("NativeMenuDynamic must be used inside a NativeMenu")
    }
}

// MARK: - NativeMenuSeparator

/// A separator line in a menu.
public struct NativeMenuSeparator: NativeMenuElement {
    public init() {}

    public func makeNSMenuItem() -> NSMenuItem {
        .separator()
    }
}

// MARK: - NativeMenuBuilder

/// Result builder for composing native menu elements.
@resultBuilder
public struct NativeMenuBuilder {
    public static func buildBlock(_ components: [NativeMenuElement]...) -> [NativeMenuElement] {
        components.flatMap { $0 }
    }

    public static func buildExpression(_ element: NativeMenuElement) -> [NativeMenuElement] {
        [element]
    }

    public static func buildOptional(_ component: [NativeMenuElement]?) -> [NativeMenuElement] {
        component ?? []
    }

    public static func buildEither(first: [NativeMenuElement]) -> [NativeMenuElement] {
        first
    }

    public static func buildEither(second: [NativeMenuElement]) -> [NativeMenuElement] {
        second
    }

    public static func buildArray(_ components: [[NativeMenuElement]]) -> [NativeMenuElement] {
        components.flatMap { $0 }
    }
}

// MARK: - MenuActionTarget

/// NSObject trampoline that bridges a Swift closure to Cocoa target/action.
final class MenuActionTarget: NSObject {
    private let closure: () -> Void

    init(_ closure: @escaping () -> Void) {
        self.closure = closure
    }

    @objc func invoke() {
        closure()
    }
}

// MARK: - NativeMenuController

/// Materializes a tree of `NativeMenuElement` values into an `NSMenu` and
/// retains any closure trampolines for the lifetime of the menu bar.
public final class NativeMenuController: NSObject, NSMenuDelegate {
    private final class DynamicSection {
        weak var menu: NSMenu?
        let anchor: NSMenuItem
        let builder: () -> [NativeMenuElement]
        var items: [NSMenuItem] = []
        var trampolines: [MenuActionTarget] = []

        init(menu: NSMenu, anchor: NSMenuItem, builder: @escaping () -> [NativeMenuElement]) {
            self.menu = menu
            self.anchor = anchor
            self.builder = builder
        }
    }

    private var trampolines: [MenuActionTarget] = []
    private var checkedItems: [(item: NSMenuItem, isChecked: () -> Bool)] = []
    private var enabledItems: [(item: NSMenuItem, isEnabled: () -> Bool)] = []
    private var dynamicSections: [DynamicSection] = []
    public let mainMenu: NSMenu

    public init(
        appName: String? = nil,
        menus: [NativeMenuElement],
        onAbout: (() -> Void)? = nil,
        onCheckForUpdates: (() -> Void)? = nil,
        onSettings: (() -> Void)? = nil
    ) {
        let bar = NSMenu()
        let resolvedAppName = appName
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? ProcessInfo.processInfo.processName

        // Auto-add the application menu (About, Settings, Hide, Quit)
        let appMenu = NSMenu(title: resolvedAppName)
        var aboutTrampoline: MenuActionTarget?
        if let onAbout {
            let trampoline = MenuActionTarget(onAbout)
            aboutTrampoline = trampoline
            let aboutItem = NSMenuItem(title: "About \(resolvedAppName)",
                                       action: #selector(MenuActionTarget.invoke),
                                       keyEquivalent: "")
            aboutItem.target = trampoline
            appMenu.addItem(aboutItem)
        } else {
            appMenu.addItem(NSMenuItem(title: "About \(resolvedAppName)",
                                       action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                                       keyEquivalent: ""))
        }
        var checkForUpdatesTrampoline: MenuActionTarget?
        if let onCheckForUpdates {
            let trampoline = MenuActionTarget(onCheckForUpdates)
            checkForUpdatesTrampoline = trampoline
            let updateItem = NSMenuItem(title: "Check for Updates…",
                                        action: #selector(MenuActionTarget.invoke),
                                        keyEquivalent: "")
            updateItem.target = trampoline
            appMenu.addItem(updateItem)
        }
        appMenu.addItem(.separator())
        var settingsTrampoline: MenuActionTarget?
        if let onSettings {
            let trampoline = MenuActionTarget(onSettings)
            settingsTrampoline = trampoline
            let settingsItem = NSMenuItem(title: "Settings...",
                                          action: #selector(MenuActionTarget.invoke),
                                          keyEquivalent: ",")
            settingsItem.target = trampoline
            appMenu.addItem(settingsItem)
            appMenu.addItem(.separator())
        }
        appMenu.addItem(NSMenuItem(title: "Hide \(resolvedAppName)",
                                   action: #selector(NSApplication.hide(_:)),
                                   keyEquivalent: "h"))
        let hideOthersItem = NSMenuItem(title: "Hide Others",
                                        action: #selector(NSApplication.hideOtherApplications(_:)),
                                        keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(NSMenuItem(title: "Show All",
                                   action: #selector(NSApplication.unhideAllApplications(_:)),
                                   keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit \(resolvedAppName)",
                                   action: #selector(NSApplication.terminate(_:)),
                                   keyEquivalent: "q"))
        let appMenuItem = NSMenuItem(title: resolvedAppName, action: nil, keyEquivalent: "")
        appMenuItem.submenu = appMenu
        bar.addItem(appMenuItem)

        self.mainMenu = bar

        super.init()

        if let aboutTrampoline {
            retainTrampoline(aboutTrampoline)
        }
        if let checkForUpdatesTrampoline {
            retainTrampoline(checkForUpdatesTrampoline)
        }
        if let settingsTrampoline {
            retainTrampoline(settingsTrampoline)
        }

        // Materialize user menus
        for element in menus {
            if let menu = element as? NativeMenu {
                let item = materializeMenu(menu)
                bar.addItem(item)
            } else {
                bar.addItem(element.makeNSMenuItem())
            }
        }
    }

    func retainTrampoline(_ trampoline: MenuActionTarget) {
        trampolines.append(trampoline)
    }

    func trackCheckedItem(_ item: NSMenuItem, isChecked: @escaping () -> Bool) {
        checkedItems.append((item, isChecked))
    }

    func trackEnabledItem(_ item: NSMenuItem, isEnabled: @escaping () -> Bool) {
        enabledItems.append((item, isEnabled))
    }

    // MARK: - NSMenuDelegate

    /// Called when a menu is about to open. Updates dynamic sections, checkmarks, and enabled state.
    public func menuNeedsUpdate(_ menu: NSMenu) {
        for section in dynamicSections where section.menu === menu {
            for oldItem in section.items {
                if menu.index(of: oldItem) != -1 {
                    menu.removeItem(oldItem)
                }
            }
            section.items.removeAll()
            section.trampolines.removeAll()

            let anchorIdx = menu.index(of: section.anchor)
            guard anchorIdx != -1 else { continue }

            var insertIdx = anchorIdx + 1
            for element in section.builder() {
                let nsItem: NSMenuItem
                if let item = element as? NativeMenuItem {
                    nsItem = item.makeNSMenuItem(
                        controller: self,
                        isDynamic: true,
                        dynamicTrampolines: &section.trampolines
                    )
                } else if let nested = element as? NativeMenu {
                    nsItem = materializeMenu(nested, isDynamic: true, dynamicTrampolines: &section.trampolines)
                } else {
                    nsItem = element.makeNSMenuItem()
                }
                menu.insertItem(nsItem, at: insertIdx)
                section.items.append(nsItem)
                insertIdx += 1
            }
        }
        for (item, isChecked) in checkedItems {
            item.state = isChecked() ? .on : .off
        }
        for (item, isEnabled) in enabledItems {
            item.isEnabled = isEnabled()
        }
    }

    // MARK: - Private

    private func materializeMenu(
        _ menu: NativeMenu,
        isDynamic: Bool = false,
        dynamicTrampolines: inout [MenuActionTarget]
    ) -> NSMenuItem {
        let submenu = NSMenu(title: menu.title)
        submenu.delegate = self
        submenu.autoenablesItems = false
        for child in menu.children {
            if let item = child as? NativeMenuItem {
                submenu.addItem(item.makeNSMenuItem(controller: self, isDynamic: isDynamic, dynamicTrampolines: &dynamicTrampolines))
            } else if let dynamic = child as? NativeMenuDynamic {
                let anchor = NSMenuItem(title: "", action: nil, keyEquivalent: "")
                anchor.isHidden = true
                anchor.isEnabled = false
                submenu.addItem(anchor)
                dynamicSections.append(DynamicSection(menu: submenu, anchor: anchor, builder: dynamic.builder))
            } else if let nested = child as? NativeMenu {
                submenu.addItem(materializeMenu(nested, isDynamic: isDynamic, dynamicTrampolines: &dynamicTrampolines))
            } else {
                submenu.addItem(child.makeNSMenuItem())
            }
        }
        let item = NSMenuItem()
        item.submenu = submenu
        item.title = menu.title
        return item
    }

    private func materializeMenu(_ menu: NativeMenu) -> NSMenuItem {
        var unused: [MenuActionTarget] = []
        return materializeMenu(menu, isDynamic: false, dynamicTrampolines: &unused)
    }
}

#endif
