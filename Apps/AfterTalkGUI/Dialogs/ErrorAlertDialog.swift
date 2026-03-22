// ErrorAlertDialog.swift
// AfterTalkGUI
//
// Mac OS 9 style error alert dialog

import SwiftImGui
import CImGui

@MainActor
struct ErrorAlertDialog: Screen {
    let state: AppState

    @UIBuilder var body: Void {
        if state.showErrorAlert {
            SetNextWindowSize(ImVec2(340, 0))
                .condition(ImGuiCond(ImGuiCond_Always.rawValue))
            Window("Error###error_alert", open: state.$showErrorAlert, flags: ImGuiWindowFlags(
                ImGuiWindowFlags_NoCollapse.rawValue |
                ImGuiWindowFlags_NoDocking.rawValue |
                ImGuiWindowFlags_NoResize.rawValue |
                ImGuiWindowFlags_AlwaysAutoResize.rawValue
            )) {
                Spacing()

                // Stop sign icon from bundled PNG
                Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(32, 32))
                SameLine(spacing: 8)

                Group {
                    Text("The connection could not be made.")
                    Spacing()
                    TextWrapped(state.connectionError)
                }

                Spacing()
                Spacing()
                Separator()
                Spacing()

                // OK button centered
                ContentRegion { avail in
                    SetCursorPosX((avail.x - 80) / 2)
                    Button("OK", size: ImVec2(80, 0)) { [self] in
                        state.showErrorAlert = false
                        state.connectionError = ""
                    }
                    Spacing()
                }
            }
        }
    }
}
