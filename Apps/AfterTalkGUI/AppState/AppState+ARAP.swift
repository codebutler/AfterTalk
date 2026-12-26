// AppState+ARAP.swift
// AfterTalkGUI
//
// Convenience window navigation & serial discovery helpers for ARAP Dial-In Server.

import Foundation

extension AppState {
    /// Open Settings directly to the ARAP Dial-In Server tab (tab index 7).
    func openARAPSettingsWindow() {
        refreshSerialDevices()
        openSettingsWindow(tab: 7)
    }
}
