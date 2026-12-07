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
            SetNextWindowSize(ImVec2(290, 0))
                .condition(ImGuiCond(ImGuiCond_Always.rawValue))
            Window("Connecting###connecting_dlg", flags: ImGuiWindowFlags(
                ImGuiWindowFlags_NoCollapse.rawValue |
                ImGuiWindowFlags_NoDocking.rawValue |
                ImGuiWindowFlags_NoResize.rawValue |
                ImGuiWindowFlags_AlwaysAutoResize.rawValue
            )) { [self] in
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    state.cancelLogin()
                }

                Spacing()
                TextWrapped("Connecting to \"\(state.connectingServerName)\"...")
                Spacing()
                ProgressBar(fraction: -1.0, size: ImVec2(-1, 0))
                Spacing()
                ContentRegion { avail in
                    SetCursorPosX(max(8, avail.x - 84))
                    Button("Cancel", size: ImVec2(76, 0)) { [self] in
                        state.cancelLogin()
                    }
                }
                Spacing()
            }
        }
    }
}
