// MacIPGatewayService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let macIP = Self(id: "macIP", toolbarLabel: "MacIP", menuTitle: "MacIP Gateway")
}

extension MacIPGatewayService: ToolbarService {
    var button: ToolbarServiceButton { .macIP }
    var icon: ServiceIcon { ServiceIcon(small: \.macip16, large: \.macip32, largeOff: \.macip32Disabled) }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool { canStart }
    func start(in app: AppState) { start(on: app.serviceNetworks) }
    func startAtLaunch(in app: AppState) {
        if autoStart, !isRunning, !isStarting { start(in: app) }
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableMacIPGateway }

    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("MacIP Leases...") {
            app.openMacIPLeasesWindow()
        }
        Separator()
        MenuItem("MacIP Settings...") {
            app.openMacIPSettingsWindow()
        }
    }
}
