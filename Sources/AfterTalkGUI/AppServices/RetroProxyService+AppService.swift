// RetroProxyService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let proxy = Self(id: "proxy", toolbarLabel: "Proxy", menuTitle: "Retro Proxy")
}

extension RetroProxyService: ToolbarService {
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

    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("Proxy Activity...") {
            app.openRetroProxyLogWindow()
        }
        Separator()
        MenuItem("Retro Proxy Settings...") {
            app.openRetroProxySettingsWindow()
        }
    }
}
