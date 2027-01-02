// FileSharingService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let appleShare = Self(id: "appleShare", toolbarLabel: "AppleShare", menuTitle: "AppleShare", isPinnedByDefault: true)
}

extension SettingsPane {
    static let appleShare = Self(rawValue: 2)
}

extension FileSharingService: ToolbarService, ActivityService {
    var button: ToolbarServiceButton { .appleShare }
    var icon: ServiceIcon { ServiceIcon(small: \.appleShare16, large: \.appleShare32, largeOff: \.appleShare32Disabled) }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool { !volumes.isEmpty }
    func start(in app: AppState) { start(on: app.serviceNetworks) }
    func startAtLaunch(in app: AppState) {
        if autoStart, !isRunning, !isStarting { start(in: app) }
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableFileSharing }

    func activityScreen(in app: AppState) -> any Screen { AppleShareActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .appleShare }
    var settingsTitle: String { "AppleShare" }

    func prepareSettings(in app: AppState) {
        if app.links.interfaces.isEmpty { app.refreshInterfaces() }
    }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderAppleShareHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderAppleShareBody(width: width)
    }

    /// Its settings are not in the Network menu.
    func networkMenuItems(in app: AppState) -> [any MenuBarElement] { [activityMenuItem(in: app)] }
}
