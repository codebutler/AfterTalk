// TimeServerService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let time = Self(id: "time", toolbarLabel: "Time", menuTitle: "Time Server")
}

extension SettingsPane {
    static let time = Self(rawValue: 5)
}

extension TimeServerService: ToolbarService, ActivityService {
    var button: ToolbarServiceButton { .time }
    var icon: ServiceIcon { ServiceIcon(small: \.time16, large: \.time32, largeOff: \.time32Disabled) }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool {
        let usesSNTP = PlatformBridge.supportsSNTP && enableSNTP
        return (enableTimeLord || usesSNTP) && (!usesSNTP || parsedSNTPPort != nil)
    }

    func start(in app: AppState) { start(on: app.serviceNetworks) }
    func startAtLaunch(in app: AppState) {
        if autoStart, !isRunning, !isStarting { start(in: app) }
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableTimeServer }

    func activityScreen(in app: AppState) -> any Screen { TimeActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .time }
    var settingsTitle: String { "Time" }

    func prepareSettings(in app: AppState) {
        if app.links.interfaces.isEmpty { app.refreshInterfaces() }
    }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderTimeHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderTimeBody(width: width)
    }
}
