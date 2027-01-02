// AppleTalkRouterService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let router = Self(id: "router", toolbarLabel: "Router", menuTitle: "AppleTalk Router")
}

extension AppleTalkRouterService: ToolbarService {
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

    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("Router Activity...") {
            app.openRouterActivityWindow()
        }
        Separator()
        MenuItem("Router Settings...") {
            app.openRouterSettingsWindow()
        }
    }
}
