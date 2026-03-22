// ConnectingDialog.swift
// AfterTalkGUI
//
// Modal "Connecting..." dialog shown during connection

import SwiftImGui
import CImGui

@MainActor
struct ConnectingDialog: Screen {
    let state: AppState

    @UIBuilder var body: Void {
        if state.isConnecting {
            SetNextWindowSize(ImVec2(250, 0))
                .condition(ImGuiCond(ImGuiCond_Always.rawValue))
            Window("Connecting###connecting_dlg", flags: ImGuiWindowFlags(
                ImGuiWindowFlags_NoCollapse.rawValue |
                ImGuiWindowFlags_NoDocking.rawValue |
                ImGuiWindowFlags_NoResize.rawValue |
                ImGuiWindowFlags_AlwaysAutoResize.rawValue
            )) {
                TextWrapped("Connecting to \(state.connectingServerName)...")
                Spacing()
            }
        }
    }
}
