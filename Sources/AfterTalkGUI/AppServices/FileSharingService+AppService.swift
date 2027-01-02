// FileSharingService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let appleShare = Self(id: "appleShare", toolbarLabel: "AppleShare", menuTitle: "AppleShare", isPinnedByDefault: true)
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

    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("AppleShare Activity...") {
            app.openActivityWindow(of: self)
        }
        Separator()
        MenuItem("AppleShare Settings...") {
            app.openAppleShareSettingsWindow()
        }
    }

    func activityScreen(in app: AppState) -> any Screen { AppleShareActivityScreen(appState: app) }
}
