// ToolbarAndMenuBarModel.swift
// AfterTalkClient
//
// The buttons of the services on the toolbar, and the menu of the menu bar icon, which has the same services.

public import Foundation

/// The button of a background service on the toolbar. The menu of the menu bar icon has the same
/// services. Each service of the app defines its own button.
public struct ToolbarServiceButton: Sendable, Hashable, Identifiable {
    /// Saved in the settings, so it must stay the same.
    public let id: String
    /// Short, for the toolbar and Customize Toolbar.
    public let toolbarLabel: String
    /// What the service is, for menus and alerts.
    public let menuTitle: String
    /// Whether it is on the toolbar before the user chose anything.
    public let isPinnedByDefault: Bool

    public init(id: String, toolbarLabel: String, menuTitle: String, isPinnedByDefault: Bool = false) {
        self.id = id
        self.toolbarLabel = toolbarLabel
        self.menuTitle = menuTitle
        self.isPinnedByDefault = isPinnedByDefault
    }

    /// UserDefaults key storing the persisted array of pinned service IDs.
    public static let userDefaultsKey = "AfterTalkGUI.PinnedToolbarServices.v1"

    /// The buttons of `all` that the user pinned, or those that are pinned by default if nothing was saved yet.
    public static func loadPinned(
        from defaults: UserDefaults = .standard, of all: [ToolbarServiceButton]
    ) -> Set<ToolbarServiceButton> {
        guard let stored = defaults.strings(forKey: userDefaultsKey) else {
            return Set(all.filter(\.isPinnedByDefault))
        }
        return Set(all.filter { stored.contains($0.id) })
    }

    /// Saves the pinned buttons, in this order.
    public static func savePinned(_ buttons: [ToolbarServiceButton], to defaults: UserDefaults = .standard) {
        defaults.setStrings(buttons.map(\.id), forKey: userDefaultsKey)
    }
}

/// Live runtime status snapshot for one toolbar/menu-bar service.
public struct ToolbarServiceRuntimeState: Sendable, Equatable {
    public let isRunning: Bool
    public let isStarting: Bool
    public let hasError: Bool
    public let pendingBadgeCount: Int
    public let canToggle: Bool

    public init(
        isRunning: Bool = false,
        isStarting: Bool = false,
        hasError: Bool = false,
        pendingBadgeCount: Int = 0,
        canToggle: Bool = true
    ) {
        self.isRunning = isRunning
        self.isStarting = isStarting
        self.hasError = hasError
        self.pendingBadgeCount = pendingBadgeCount
        self.canToggle = canToggle
    }

    /// Full-color icon is used while running or starting; stopped services render
    /// with the Classic Mac OS 50% checkerboard (`kTransformDisabled`) icon.
    public var isActiveForIcon: Bool {
        isRunning || isStarting
    }

    /// Unpinned services automatically appear while running, starting, errored,
    /// or carrying a pending approval/request badge.
    public var shouldAutoShow: Bool {
        isRunning || isStarting || hasError || pendingBadgeCount > 0
    }
}

// MARK: - Menu Bar Icon Menu Model

/// Pure item reference used by `StatusBarMenuSnapshot` (e.g. a saved server).
public struct StatusBarMenuItemRef: Sendable, Equatable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// Pure snapshot of live GUI state needed to construct the menu bar icon menu.
public struct StatusBarMenuSnapshot: Sendable, Equatable {
    public struct Service: Sendable, Equatable {
        public let button: ToolbarServiceButton
        public let state: ToolbarServiceRuntimeState

        public init(button: ToolbarServiceButton, state: ToolbarServiceRuntimeState) {
            self.button = button
            self.state = state
        }
    }

    public let isMainWindowVisible: Bool
    public let savedServers: [StatusBarMenuItemRef]
    public let services: [Service]

    public init(
        isMainWindowVisible: Bool = true,
        savedServers: [StatusBarMenuItemRef] = [],
        services: [Service] = []
    ) {
        self.isMainWindowVisible = isMainWindowVisible
        self.savedServers = savedServers
        self.services = services
    }
}

/// Action identifier emitted by `StatusBarMenuBuilder` and mapped to closures by `StatusBarController`.
public enum StatusBarMenuActionID: Sendable, Equatable {
    case toggleMainWindow
    case connectSavedServer(index: Int)
    case toggleService(ToolbarServiceButton)
    case openSettings
    case quit
}

/// Pure, SwiftImGui-free representation of a menu bar item.
public enum StatusBarMenuDescriptor: Sendable, Equatable {
    case action(id: StatusBarMenuActionID, title: String, isChecked: Bool?, isEnabled: Bool)
    case sectionHeader(title: String)
    case separator
}

/// Builds the flat section-header menu bar structure mirroring the floating toolbar.
public enum StatusBarMenuBuilder {
    public static func buildDescriptors(from snapshot: StatusBarMenuSnapshot) -> [StatusBarMenuDescriptor] {
        var items: [StatusBarMenuDescriptor] = []

        // Top window visibility toggle
        items.append(.action(
            id: .toggleMainWindow,
            title: "Show AfterTalk",
            isChecked: snapshot.isMainWindowVisible,
            isEnabled: true
        ))

        // Saved Servers (omitted when empty)
        if !snapshot.savedServers.isEmpty {
            items.append(.sectionHeader(title: "Saved Servers"))
            for (index, saved) in snapshot.savedServers.prefix(12).enumerated() {
                items.append(.action(
                    id: .connectSavedServer(index: index),
                    title: saved.title,
                    isChecked: nil,
                    isEnabled: true
                ))
            }
        }

        // Services (exact same visible list as the floating toolbar)
        if !snapshot.services.isEmpty {
            items.append(.sectionHeader(title: "Services"))
            for service in snapshot.services {
                let (button, state) = (service.button, service.state)
                let title = state.isStarting ? "\(button.menuTitle) (Starting...)" : button.menuTitle
                items.append(.action(
                    id: .toggleService(button),
                    title: title,
                    isChecked: state.isRunning,
                    isEnabled: state.canToggle
                ))
            }
        }

        // Footer
        items.append(.separator)
        items.append(.action(id: .openSettings, title: "Settings...", isChecked: nil, isEnabled: true))
        items.append(.action(id: .quit, title: "Quit AfterTalk", isChecked: nil, isEnabled: true))

        return items
    }
}
