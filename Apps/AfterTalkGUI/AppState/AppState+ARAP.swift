// AppState+ARAP.swift
// AfterTalkGUI
//
// Convenience window navigation & serial discovery helpers for ARAP Dial-In Server.

import Foundation
import SwiftImGui

extension AppState {
    /// Open Settings directly to the ARAP Dial-In Server configuration tab (tab index 7).
    func openARAPSettingsWindow() {
        refreshSerialDevices()
        openSettingsWindow(tab: 7)
    }

    /// Open (or focus) the dedicated ARAP Activity monitor window (live clients + session log).
    func openARAPActivityWindow() {
        showARAPActivity = true
        SetWindowFocus.now(AfterTalkWindowID.arapActivity)
    }
}
