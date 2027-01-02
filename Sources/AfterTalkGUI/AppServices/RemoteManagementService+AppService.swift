// RemoteManagementService+AppService.swift
// AfterTalkGUI

import SwiftImGui

extension SettingsPane {
    static let remoteManagement = Self(rawValue: 14)
}

extension RemoteManagementService: SettingsService {
    var isStarting: Bool { false }
    var hasError: Bool { !errorMessage.isEmpty }
    /// The daemon serves the administrators, so quitting the app stops nothing.
    var nameInQuitAlert: String? { nil }
    func startAtLaunch(in app: AppState) {}
    func stopForQuitting() {}

    var settingsPane: SettingsPane { .remoteManagement }
    var settingsTitle: String { "Remote" }
    var settingsMenuTitle: String { "Remote Management Settings..." }
    var settingsIcon: ServiceIcon.Picture { \.remoteManagement16 }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderRemoteManagementHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderRemoteManagementBody(width: width)
    }

    var settingsStatus: StatusDot.State {
        if hasError { return .error }
        return isRunning ? .active : .inactive
    }
}
