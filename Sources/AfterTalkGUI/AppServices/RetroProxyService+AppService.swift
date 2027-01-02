// RetroProxyService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let proxy = Self(id: "proxy", toolbarLabel: "Proxy", menuTitle: "Retro Proxy")
}

extension SettingsPane {
    static let proxy = Self(rawValue: 6)
}

extension RetroProxyService: ToolbarService, ActivityService {
    var button: ToolbarServiceButton { .proxy }
    var icon: ServiceIcon { ServiceIcon(small: \.proxy16, large: \.proxy32, largeOff: \.proxy32Disabled) }
    var isRunning: Bool { isAnyRunning }
    var isStarting: Bool { isAnyStarting }
    var hasError: Bool { hasAnyError }

    func canStart(in app: AppState) -> Bool { canStartAny }
    func start(in app: AppState) { startEnabled() }
    func startAtLaunch(in app: AppState) { startIfAutoStartEnabled() }
    func stop(persistStop: Bool) { stopAll(persistStop: persistStop) }
    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableHTTPProxy || draft.enableTLSBridge }

    func activityScreen(in app: AppState) -> any Screen { ProxyActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .proxy }
    var settingsTitle: String { "Proxy" }
    var settingsMenuTitle: String { "Retro Proxy Settings..." }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderProxyHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderProxyBody(width: width)
    }
}
