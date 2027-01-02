// BackupService+AppService.swift
// AfterTalkGUI

import SwiftImGui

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
}
