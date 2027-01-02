// ConnectingDialog.swift
// AfterTalkGUI
//
// Modal "Connecting..." dialog shown during connection

import SwiftImGui
import CImGui

/// Shows that a connection is being made.
@MainActor
struct ConnectingDialog: Screen {
    let state: AppState

    @UIBuilder var body: Void {
        if state.login.isConnecting {
            Window("Connecting###connecting_dlg",
                   style: .dialog,
                   size: ImVec2(290, 0),
                   sizeCondition: .always,
                   isModal: true) { [self] in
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
        }
    }
}
