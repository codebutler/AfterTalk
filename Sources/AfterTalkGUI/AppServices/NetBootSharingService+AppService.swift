// NetBootSharingService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let netBoot = Self(id: "netBoot", toolbarLabel: "NetBoot", menuTitle: "NetBoot Server")
}

extension NetBootSharingService: ToolbarService {
    var button: ToolbarServiceButton { .netBoot }
    var icon: ServiceIcon { ServiceIcon(small: \.volume16, large: \.volume32, largeOff: \.volume32Disabled) }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool { canStart }
    func start(in app: AppState) { start(on: app.serviceNetworks) }
    func startAtLaunch(in app: AppState) {
        if autoStart, !isRunning, !isStarting { start(in: app) }
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableNetBootServer }

    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("NetBoot Activity...") {
            app.openNetBootActivityWindow()
        }
        Separator()
        MenuItem("NetBoot Settings...") {
            app.openNetBootSettingsWindow()
        }
    }
}
