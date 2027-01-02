// AppleTalkRouterService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let router = Self(id: "router", toolbarLabel: "Router", menuTitle: "AppleTalk Router")
}

extension SettingsPane {
    static let router = Self(rawValue: 12)
}

extension AppleTalkRouterService: ToolbarService, ActivityService {
    var button: ToolbarServiceButton { .router }
    var icon: ServiceIcon { ServiceIcon(small: \.router16, large: \.router32, largeOff: \.router32Disabled) }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool {
        !ports.isEmpty || !app.links.defaultInterface.isEmpty || !app.links.interfaces.isEmpty
    }

    func start(in app: AppState) {
        ensureDefaultPorts(defaultInterface: app.links.defaultInterface)
        start()
    }

    func startAtLaunch(in app: AppState) {
        if autoStart, !isRunning, !isStarting { start(in: app) }
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableRouter }

    func prepareActivityWindow(in app: AppState) {
        if app.links.interfaces.isEmpty { app.refreshInterfaces() }
        ensureDefaultPorts(defaultInterface: app.links.defaultInterface)
    }

    func activityScreen(in app: AppState) -> any Screen { RouterActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .router }
    var settingsTitle: String { "Router" }

    func prepareSettings(in app: AppState) {
        if app.links.interfaces.isEmpty { app.refreshInterfaces() }
        app.refreshSerialDevices()
        ensureDefaultPorts(defaultInterface: app.links.defaultInterface)
    }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderRouterHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderRouterBody(width: width)
    }
}
