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
            SetNextWindowSize(ImVec2(360, 0))
                .condition(ImGuiCond(ImGuiCond_Always.rawValue))
            Window("Alert###error_alert", flags: ImGuiWindowFlags(
                ImGuiWindowFlags_NoCollapse.rawValue |
                ImGuiWindowFlags_NoDocking.rawValue |
                ImGuiWindowFlags_NoResize.rawValue |
                ImGuiWindowFlags_NoScrollbar.rawValue |
                ImGuiWindowFlags_NoScrollWithMouse.rawValue |
                ImGuiWindowFlags_AlwaysAutoResize.rawValue
            )) { [self] in
                OnWindowFocused { [self] in
                    state._focusedWindow = .errorAlert
                }

                KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), allowInTextInput: true) { [self] in
                    dismiss()
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), allowInTextInput: true) { [self] in
                    dismiss()
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    dismiss()
                }

                Spacing()

                // Stop sign icon from bundled PNG
                Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(32, 32))
                SameLine(spacing: 12)

                Group {
                    TextWrapped(state.errorAlertTitle)
                    if !state.connectionError.isEmpty {
                        Spacing()
                        Caption(state.connectionError, wrapped: true)
                    }
                }

                Spacing()
                Spacing()
                Separator()
                Spacing()

                // Right-aligned default OK button (Mac OS 9 alert convention)
                SetCursorPosX(max(8, UI.windowSize.x - 102))
                Button("OK", size: ImVec2(80, 0)) { [self] in
                    dismiss()
                }
                .isDefault(true)
                Spacing()
            }
        }
    }

    private func dismiss() {
        state.dismissErrorAlert()
    }
}
