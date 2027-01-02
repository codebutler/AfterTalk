// NetBootSharingService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let netBoot = Self(id: "netBoot", toolbarLabel: "NetBoot", menuTitle: "NetBoot Server")
}

extension SettingsPane {
    static let netBoot = Self(rawValue: 7)
}

extension NetBootSharingService: ToolbarService, ActivityService {
    var button: ToolbarServiceButton { .netBoot }
    var icon: ServiceIcon { ServiceIcon(small: \.volume16, large: \.volume32, largeOff: \.volume32Disabled) }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool { canStart }
    func start(in app: AppState) { start(on: app.serviceNetworks) }
    func startAtLaunch(in app: AppState) {
        if autoStart, !isRunning, !isStarting { start(in: app) }
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableNetBootServer }

    func activityScreen(in app: AppState) -> any Screen { NetBootActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .netBoot }
    var settingsTitle: String { "NetBoot" }

    func prepareSettings(in app: AppState) {
        rescanImages()
    }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderNetBootHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderNetBootBody(width: width)
    }
}
