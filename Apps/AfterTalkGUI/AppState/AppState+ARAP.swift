// AppState+ARAP.swift
// AfterTalkGUI
//
// Convenience window navigation & serial discovery helpers for ARAP Dial-In Server.

import Foundation
import SwiftImGui

extension AppState {
    /// Open Settings directly to the Dial-In (ARAP) configuration tab (tab index 8).
    func openARAPSettingsWindow() {
        refreshSerialDevices()
        openSettingsWindow(tab: 8)
    }

    /// Open (or focus) the dedicated ARAP Activity monitor window (live clients + session log).
    func openARAPActivityWindow() {
        showARAPActivity = true
        SetWindowFocus.now(AfterTalkWindowID.arapActivity)
    }
}
