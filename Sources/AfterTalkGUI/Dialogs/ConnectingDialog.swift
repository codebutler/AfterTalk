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
        if state.login.isConnecting {
            Window("Connecting###connecting_dlg",
                   size: ImVec2(290, 0),
                   sizeCondition: .always,
                   isModal: true,
                   flags: ImGuiWindowFlags(
                ImGuiWindowFlags_NoCollapse.rawValue |
                ImGuiWindowFlags_NoResize.rawValue |
                ImGuiWindowFlags_AlwaysAutoResize.rawValue
            )) { [self] in
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    state.login.cancel()
                }

                TextWrapped("Connecting to \"\(state.login.connectingServerName)\"...")
                Spacing()
                ProgressBar(fraction: -1.0, size: ImVec2(-1, 0))
                DialogButtonBar(trailing: [
                    DialogButton("Cancel", minWidth: 76) { [self] in
                        state.login.cancel()
                    }
                ])
            }
            .dialogPadding()
        }
    }
}
