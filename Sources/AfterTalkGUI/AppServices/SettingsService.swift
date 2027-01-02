// SettingsService.swift
// AfterTalkGUI
//
// The pages of the Settings window that belong to services, and the services in the Network menu.

import CImGui
import SwiftImGui

/// A page of the Settings window. AI assistants open a page with its number, so a number never changes.
struct SettingsPane: Hashable {
    let rawValue: Int32

    static let appleTalk = Self(rawValue: 0)
    static let finder = Self(rawValue: 1)
    static let appearance = Self(rawValue: 9)
}

/// A service with a page in the Settings window, which also gives it commands in the Network menu.
@MainActor
protocol SettingsService: AppService {
    var settingsPane: SettingsPane { get }

    /// The name in the list of pages.
    var settingsTitle: String { get }

    /// The command in menus that opens the page.
    var settingsMenuTitle: String { get }

    /// The picture in the list of pages, 16 x 16.
    var settingsIcon: ServiceIcon.Picture { get }

    /// The light in the list of pages.
    var settingsStatus: StatusDot.State { get }

    /// Reads again what the page shows, just before it opens.
    func prepareSettings(in app: AppState)

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void
    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void

    /// The commands of the service in the Network menu.
    @MenuBarBuilder func networkMenuItems(in app: AppState) -> [any MenuBarElement]
}

extension SettingsService {
    var settingsMenuTitle: String { "\(settingsTitle) Settings..." }
    var settingsStatus: StatusDot.State {
        if isRunning { return .active }
        if isStarting { return .caution }
        return hasError ? .error : .inactive
    }

    func prepareSettings(in app: AppState) {}

    func settingsMenuItem(in app: AppState) -> MenuBarItem {
        MenuBarItem(settingsMenuTitle) { app.openSettingsWindow(self.settingsPane) }
    }

    @MenuBarBuilder func networkMenuItems(in app: AppState) -> [any MenuBarElement] {
        settingsMenuItem(in: app)
    }
}

extension ActivityService {
    func activityMenuItem(in app: AppState) -> MenuBarItem {
        MenuBarItem("\(activityWindow.title)...") { app.openActivityWindow(of: self) }
    }

    @MenuBarBuilder func networkMenuItems(in app: AppState) -> [any MenuBarElement] {
        settingsMenuItem(in: app)
        activityMenuItem(in: app)
    }
}

extension ToolbarService {
    var settingsIcon: ServiceIcon.Picture { icon.small }
}

extension ToolbarService where Self: ActivityService {
    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("\(activityWindow.title)...") {
            app.openActivityWindow(of: self)
        }
        Separator()
        MenuItem(settingsMenuTitle) {
            app.openSettingsWindow(self.settingsPane)
        }
    }
}

extension AppState {
    /// The service that a page of the Settings window belongs to. Nil for the pages of the app itself.
    func service(for pane: SettingsPane) -> (any SettingsService)? {
        settingsServices.first { $0.settingsPane == pane }
    }

    /// The services in the order of the Network menu, which is older than the toolbar. New ones come last.
    var networkMenuServices: [any SettingsService] {
        let order: [SettingsPane] = [
            .appleShare, .backups, .printing, .macIP, .time, .chat, .proxy, .netBoot, .dialIn, .p2p, .remoteManagement,
            .mcp, .router,
        ]
        return order.compactMap(service(for:)) + settingsServices.filter { !order.contains($0.settingsPane) }
    }
}
