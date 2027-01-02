// ARAPSharingService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let dialIn = Self(id: "dialIn", toolbarLabel: "Dial-In", menuTitle: "Dial-In Server")
}

extension SettingsPane {
    static let dialIn = Self(rawValue: 8)
}

extension ARAPSharingService: ToolbarService, ActivityService {
    var button: ToolbarServiceButton { .dialIn }
    var icon: ServiceIcon { ServiceIcon(small: \.modem16, large: \.modem32, largeOff: \.modem32Disabled) }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool { canStart }
    func start(in app: AppState) { start() }
    func startAtLaunch(in app: AppState) {
        if autoStart, !isRunning, !isStarting { start(in: app) }
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableARAPServer }

    func activityScreen(in app: AppState) -> any Screen { ARAPActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .dialIn }
    var settingsTitle: String { "Dial-In" }

    func prepareSettings(in app: AppState) {
        app.refreshSerialDevices()
    }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderARAPHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderARAPBody(width: width)
    }
}
