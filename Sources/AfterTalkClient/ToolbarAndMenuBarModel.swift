// ToolbarAndMenuBarModel.swift
// AfterTalkClient
//
// Pure Sendable/Codable models for the 1:1 customizable floating toolbar
// (service buttons, default pins, Setup Assistant pinning, auto-show-while-active)
// and the flat section-header menu bar builder.

public import Foundation

/// All 10 toggleable AfterTalk background services represented 1:1 on the
/// floating toolbar and in the menu bar's Services section.
public enum ToolbarServiceButton: String, CaseIterable, Codable, Sendable, Hashable {
    case appleShare
    case printing
    case peers
    case proxy
    case router
    case macIP
    case time
    case netBoot
    case dialIn
    case mcp

    /// UserDefaults key storing the persisted array of pinned service raw values.
    public static let userDefaultsKey = "AfterTalkGUI.PinnedToolbarServices.v1"

    /// Default set of services pinned to the floating toolbar before customization
    /// or Setup Assistant completion.
    public static let defaultPinned: Set<ToolbarServiceButton> = [
        .appleShare,
        .printing,
        .peers,
    ]

    /// Concise display name used in tooltips and Customize Toolbar.
    public var displayName: String {
        switch self {
        case .appleShare: return "AppleShare"
        case .printing: return "Printing"
        case .peers: return "Peers"
        case .proxy: return "Proxy"
        case .router: return "Router"
        case .macIP: return "MacIP"
        case .time: return "Time"
        case .netBoot: return "NetBoot"
        case .dialIn: return "Dial-In"
        case .mcp: return "MCP"
        }
    }

    /// Host-oriented short label shown on the compact top Control-Strip toolbar buttons
    /// (distinct from the Chooser's client-side AppleShare / Printers tiles directly below).
    public var toolbarLabel: String {
        switch self {
        case .appleShare: return "File Sharing"
        case .printing: return "Print Server"
        case .peers: return "Peers"
        case .proxy: return "Proxy"
        case .router: return "Router"
        case .macIP: return "MacIP"
        case .time: return "Time"
        case .netBoot: return "NetBoot"
        case .dialIn: return "Dial-In"
        case .mcp: return "MCP"
        }
    }

    /// Descriptive toggle label used in service popup menus and the menu bar.
    public var menuTitle: String {
        switch self {
        case .appleShare: return "AppleShare"
        case .printing: return "Virtual Printers"
        case .peers: return "Peer Sharing"
        case .proxy: return "Retro Proxy"
        case .router: return "AppleTalk Router"
        case .macIP: return "MacIP Gateway"
        case .time: return "Network Time"
        case .netBoot: return "NetBoot Server"
        case .dialIn: return "Dial-In Server"
        case .mcp: return "MCP Server"
        }
    }

    /// Returns every service enabled in a completed Setup Assistant draft so they
    /// are automatically pinned to the toolbar and stay visible even if later stopped.
    public static func servicesEnabled(in draft: SetupWizardDraft) -> Set<ToolbarServiceButton> {
        var enabled: Set<ToolbarServiceButton> = []
        if draft.enableFileSharing { enabled.insert(.appleShare) }
        if draft.enablePrinting { enabled.insert(.printing) }
        if draft.enableP2P { enabled.insert(.peers) }
        if draft.enableHTTPProxy || draft.enableTLSBridge { enabled.insert(.proxy) }
        if draft.enableRouter { enabled.insert(.router) }
        if draft.enableMacIPGateway { enabled.insert(.macIP) }
        if draft.enableTimeServer { enabled.insert(.time) }
        if draft.enableNetBootServer { enabled.insert(.netBoot) }
        if draft.enableARAPServer { enabled.insert(.dialIn) }
        if draft.enableMCP { enabled.insert(.mcp) }
        return enabled
    }

    /// Computes the ordered list of service buttons currently visible on the toolbar
    /// and in the menu bar's Services section.
    ///
    /// A service is shown when it is pinned OR when it is currently running, starting,
    /// has an active error, or has a pending badge count.
    public static func visibleServices(
        pinned: Set<ToolbarServiceButton>,
        states: [ToolbarServiceButton: ToolbarServiceRuntimeState]
    ) -> [ToolbarServiceButton] {
        allCases.filter { service in
            pinned.contains(service) || (states[service]?.shouldAutoShow ?? false)
        }
    }

    /// Loads persisted pinned toolbar services from `UserDefaults`, falling back to
    /// `defaultPinned` when no preference has been saved yet.
    public static func loadPinned(from defaults: UserDefaults = .standard) -> Set<ToolbarServiceButton> {
        guard let stored = defaults.array(forKey: userDefaultsKey) as? [String] else {
            return defaultPinned
        }
        return Set(stored.compactMap(ToolbarServiceButton.init(rawValue:)))
    }

    /// Persists pinned toolbar services in canonical order to `UserDefaults`.
    public static func savePinned(
        _ services: Set<ToolbarServiceButton>,
        to defaults: UserDefaults = .standard
    ) {
        let ordered = allCases.filter { services.contains($0) }.map(\.rawValue)
        defaults.set(ordered, forKey: userDefaultsKey)
    }
}

/// Live runtime status snapshot for one toolbar/menu-bar service.
public struct ToolbarServiceRuntimeState: Sendable, Equatable {
    public let isRunning: Bool
    public let isStarting: Bool
    public let hasError: Bool
    public let pendingBadgeCount: Int
    public let canToggle: Bool

    public static let stopped = ToolbarServiceRuntimeState(
        isRunning: false,
        isStarting: false,
        hasError: false,
        pendingBadgeCount: 0,
        canToggle: false
    )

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

/// Pure item reference used by `StatusBarMenuSnapshot` (saved server or mounted volume).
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
    public let isCompactMode: Bool
    public let savedServers: [StatusBarMenuItemRef]
    public let mountedVolumes: [StatusBarMenuItemRef]
    public let visibleServices: [ToolbarServiceButton]
    public let serviceStates: [ToolbarServiceButton: ToolbarServiceRuntimeState]
    public let supportsHelperDaemon: Bool
    public let showsCheckForUpdates: Bool
    public let canCheckForUpdates: Bool

    public init(
        isCompactMode: Bool = false,
        savedServers: [StatusBarMenuItemRef] = [],
        mountedVolumes: [StatusBarMenuItemRef] = [],
        visibleServices: [ToolbarServiceButton] = Array(ToolbarServiceButton.allCases.filter { ToolbarServiceButton.defaultPinned.contains($0) }),
        serviceStates: [ToolbarServiceButton: ToolbarServiceRuntimeState] = [:],
        supportsHelperDaemon: Bool = true,
        showsCheckForUpdates: Bool = true,
        canCheckForUpdates: Bool = true
    ) {
        self.isCompactMode = isCompactMode
        self.savedServers = savedServers
        self.mountedVolumes = mountedVolumes
        self.visibleServices = visibleServices
        self.serviceStates = serviceStates
        self.supportsHelperDaemon = supportsHelperDaemon
        self.showsCheckForUpdates = showsCheckForUpdates
        self.canCheckForUpdates = canCheckForUpdates
    }
}

/// Action identifier emitted by `StatusBarMenuBuilder` and mapped to closures by `StatusBarController`.
public enum StatusBarMenuActionID: Sendable, Equatable {
    case openChooser
    case openServerAddress
    case toggleCompactMode
    case connectSavedServer(index: Int)
    case openMountedVolumes
    case revealMountedVolume(index: Int)
    case toggleService(ToolbarServiceButton)
    case openNetworkInspector
    case openPacketMonitor
    case openProgramLinking
    case openHelperMonitor
    case bringAllToFront
    case openCustomizeToolbar
    case openSetupAssistant
    case openSettings
    case checkForUpdates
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

        // Top quick items
        items.append(.action(id: .openChooser, title: "Chooser...", isChecked: nil, isEnabled: true))
        items.append(.action(id: .openServerAddress, title: "Server Address...", isChecked: nil, isEnabled: true))
        items.append(.action(id: .toggleCompactMode, title: "Compact Mode", isChecked: snapshot.isCompactMode, isEnabled: true))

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

        // Mounted Volumes
        items.append(.sectionHeader(title: "Mounted Volumes"))
        items.append(.action(id: .openMountedVolumes, title: "Mounted Volumes...", isChecked: nil, isEnabled: true))
        for (index, volume) in snapshot.mountedVolumes.prefix(8).enumerated() {
            items.append(.action(
                id: .revealMountedVolume(index: index),
                title: volume.title,
                isChecked: nil,
                isEnabled: true
            ))
        }

        // Services (exact same visible list as the floating toolbar)
        if !snapshot.visibleServices.isEmpty {
            items.append(.sectionHeader(title: "Services"))
            for service in snapshot.visibleServices {
                let state = snapshot.serviceStates[service] ?? .stopped
                let title = state.isStarting ? "\(service.menuTitle) (Starting...)" : service.menuTitle
                items.append(.action(
                    id: .toggleService(service),
                    title: title,
                    isChecked: state.isRunning,
                    isEnabled: state.canToggle
                ))
            }
        }

        // Utilities
        items.append(.sectionHeader(title: "Utilities"))
        items.append(.action(id: .openNetworkInspector, title: "Network Inspector...", isChecked: nil, isEnabled: true))
        items.append(.action(id: .openPacketMonitor, title: "Packet Monitor...", isChecked: nil, isEnabled: true))
        items.append(.action(id: .openProgramLinking, title: "Program Linking...", isChecked: nil, isEnabled: true))
        if snapshot.supportsHelperDaemon {
            items.append(.action(id: .openHelperMonitor, title: "Helper Monitor...", isChecked: nil, isEnabled: true))
        }
        items.append(.action(id: .bringAllToFront, title: "Bring All to Front", isChecked: nil, isEnabled: true))

        // Footer
        items.append(.separator)
        items.append(.action(id: .openCustomizeToolbar, title: "Customize Toolbar...", isChecked: nil, isEnabled: true))
        items.append(.action(id: .openSetupAssistant, title: "Setup Assistant...", isChecked: nil, isEnabled: true))
        items.append(.action(id: .openSettings, title: "Settings...", isChecked: nil, isEnabled: true))
        if snapshot.showsCheckForUpdates {
            items.append(.action(
                id: .checkForUpdates,
                title: "Check for Updates...",
                isChecked: nil,
                isEnabled: snapshot.canCheckForUpdates
            ))
        }
        items.append(.action(id: .quit, title: "Quit AfterTalk", isChecked: nil, isEnabled: true))

        return items
    }
}
