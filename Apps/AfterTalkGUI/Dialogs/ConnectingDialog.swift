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
            Window("Connecting###connecting_dlg",
                   size: ImVec2(290, 0),
                   sizeCondition: .always,
                   flags: ImGuiWindowFlags(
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
                DialogButtonBar(trailing: [
                    DialogButton("Cancel", minWidth: 76) { [self] in
                        state.cancelLogin()
                    }
                ])
                Spacing()
            }
        }
    }
}
