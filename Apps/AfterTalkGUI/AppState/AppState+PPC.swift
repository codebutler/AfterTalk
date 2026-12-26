// AppState+PPC.swift
// AfterTalkGUI
//
// Program Linking / PPC Toolbox window opener and AppState integration.

import Foundation
import SwiftImGui

extension AppState {
    /// Open (or bring to front) the Classic Mac OS 9 Program Linking / Remote Control window.
    func openProgramLinkingWindow() {
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }
        showProgramLinking = true
        SetWindowFocus.now(AfterTalkWindowID.programLinking)
    }
}
