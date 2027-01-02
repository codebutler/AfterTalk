// BackupService+AppService.swift
// AfterTalkGUI

import SwiftImGui

extension SettingsPane {
    static let backups = Self(rawValue: 13)
}

extension BackupService: ActivityService {
    var isRunning: Bool { isSchedulerRunning }
    var isStarting: Bool { false }
    var hasError: Bool { !errorMessage.isEmpty }
    /// The alert names the backups that are running instead.
    var nameInQuitAlert: String? { nil }

    /// Nothing to do: the schedule starts when the app attaches the service.
    func startAtLaunch(in app: AppState) {}
    /// Nothing to do: `AppState.disconnectAll()` waits for the backups to end.
    func stopForQuitting() {}

    func prepareActivityWindow(in app: AppState) { refreshFromDisk() }
    func activityScreen(in app: AppState) -> any Screen { BackupActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .backups }
    var settingsTitle: String { "Backups" }
    var settingsIcon: ServiceIcon.Picture { \.volume16 }
    var pendingCount: Int { overdueCount }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderBackupsHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderBackupsBody(width: width)
    }

    /// A backup that is late matters more than the schedule that runs.
    var settingsStatus: StatusDot.State {
        if hasError { return .error }
        if hasAnyRunning { return .caution }
        if overdueCount > 0 { return .error }
        return isRunning ? .active : .inactive
    }
}
