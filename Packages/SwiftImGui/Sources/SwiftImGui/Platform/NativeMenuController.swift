#if os(macOS)
import AppKit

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

/// Shows a tree of `MenuBarElement` values as the macOS menu bar, and
/// keeps the menu items' action targets alive as long as the menu bar.
public final class NativeMenuController: NSObject, NSMenuDelegate {
    private final class DynamicSection {
        weak var menu: NSMenu?
        let anchor: NSMenuItem
        let builder: () -> [any MenuBarElement]
        var items: [NSMenuItem] = []
        var trampolines: [MenuActionTarget] = []

        init(menu: NSMenu, anchor: NSMenuItem, builder: @escaping () -> [any MenuBarElement]) {
            self.menu = menu
            self.anchor = anchor
            self.builder = builder
        }
    }

    private var trampolines: [MenuActionTarget] = []
    private var checkedItems: [(item: NSMenuItem, isChecked: () -> Bool)] = []
    private var enabledItems: [(item: NSMenuItem, key: String, isEnabled: () -> Bool)] = []
    private var dynamicSections: [DynamicSection] = []
    public let mainMenu: NSMenu

    public init(
        appName: String? = nil,
        menus: [any MenuBarElement],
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
        addItems(for: menus, to: bar, isDynamic: false, trampolines: &trampolines)
    }

    func retainTrampoline(_ trampoline: MenuActionTarget) {
        trampolines.append(trampoline)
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

            for (offset, element) in section.builder().enumerated() {
                let item = makeItem(for: element, isDynamic: true, trampolines: &section.trampolines)
                menu.insertItem(item, at: anchorIdx + 1 + offset)
                section.items.append(item)
            }
        }
        for (item, isChecked) in checkedItems {
            item.state = isChecked() ? .on : .off
        }
        for (item, _, isEnabled) in enabledItems {
            item.isEnabled = isEnabled()
        }
        // Two items can have the same key if only one of them can be used at a time. That one gets it.
        let keys = Set(enabledItems.filter { $0.item.isEnabled }.map(\.key))
        for (item, key, _) in enabledItems where !key.isEmpty {
            item.keyEquivalent = item.isEnabled || !keys.contains(key) ? key : ""
        }
    }

    // MARK: - Private

    private func addItems(
        for elements: [any MenuBarElement],
        to menu: NSMenu,
        isDynamic: Bool,
        trampolines: inout [MenuActionTarget]
    ) {
        for element in elements {
            let item = makeItem(for: element, isDynamic: isDynamic, trampolines: &trampolines)
            menu.addItem(item)
            if let dynamic = element as? MenuBarDynamic {
                dynamicSections.append(DynamicSection(menu: menu, anchor: item, builder: dynamic.content))
            }
        }
    }

    /// Items of a dynamic section are thrown away when the menu opens again, so they are not kept up to date.
    private func makeItem(
        for element: any MenuBarElement,
        isDynamic: Bool,
        trampolines: inout [MenuActionTarget]
    ) -> NSMenuItem {
        switch element {
        case let menu as MenuBarMenu:
            let submenu = NSMenu(title: menu.title)
            submenu.delegate = self
            submenu.autoenablesItems = false
            addItems(for: menu.children, to: submenu, isDynamic: isDynamic, trampolines: &trampolines)
            let item = NSMenuItem()
            item.submenu = submenu
            item.title = menu.title
            return item
        case let entry as MenuBarItem:
            let trampoline = MenuActionTarget(entry.action)
            trampolines.append(trampoline)
            let item = NSMenuItem(
                title: entry.title,
                action: #selector(MenuActionTarget.invoke),
                keyEquivalent: entry.shortcut?.keyEquivalent ?? ""
            )
            item.target = trampoline
            item.state = entry.isChecked() ? .on : .off
            item.isEnabled = entry.isEnabled()
            if !isDynamic {
                checkedItems.append((item, entry.isChecked))
                enabledItems.append((item, item.keyEquivalent, entry.isEnabled))
            }
            return item
        case is MenuBarDynamic:
            // A hidden item marks where the section's items go.
            let anchor = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            anchor.isHidden = true
            anchor.isEnabled = false
            return anchor
        default:
            return .separator()
        }
    }
}

private extension MenuBarShortcut {
    var keyEquivalent: String {
        switch self {
        case .key(let key): key
        case .upArrow: String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case .delete: String(UnicodeScalar(NSBackspaceCharacter)!)
        }
    }
}

#endif
