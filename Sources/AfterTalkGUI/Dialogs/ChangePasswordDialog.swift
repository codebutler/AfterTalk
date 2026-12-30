// ChangePasswordDialog.swift
// AfterTalkGUI
//
// Period-authentic Classic Mac OS 9 AppleShare Chooser "Change Password" Platinum modal
// wired to AFP `FPChangePassword` (0x24) across DHCAST128, Randnum Exchange, and Cleartext.

import SwiftImGui
import CImGui
import AFPProtocol
import Foundation

/// Classic Mac OS 9 Platinum modal dialog for changing an AFP user's password (`FPChangePassword`, `0x24`).
///
/// Mirrors AppleShare Client 3.8.8/3.9.4's Chooser "Change Password" dialog (`PACK -4096`):
/// 32×32 AppleShare icon header, right-aligned `Old Password:` / `New Password:` / `Verify Password:`
/// form grid, crisp black Geneva validation/status text, and standard `Cancel` / default `OK` bar.
@MainActor
struct ChangePasswordDialog: Screen {
    let state: AppState
    let server: ServerSelection

    // Outer 416pt with comfortable 14pt horizontal Platinum dialog padding
    private let dialogWidth: Float = 416

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        Window("Change Password\(AfterTalkWindowID.changePassword)",
               size: ImVec2(dialogWidth, 0),
               sizeCondition: .always,
               isModal: true,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .changePassword }

            let trimmedUser = state.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let mismatch = !state.changePasswordVerify.isEmpty && state.changePasswordNew != state.changePasswordVerify
            let canSubmit = !state.isChangingPassword
                && !trimmedUser.isEmpty
                && !state.changePasswordNew.isEmpty
                && state.changePasswordNew == state.changePasswordVerify

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                state.cancelChangePassword()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
                if canSubmit { state.submitChangePassword() }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
                if canSubmit { state.submitChangePassword() }
            }

            let contentStartX = UI.cursorPos.x
            let availW = UI.contentRegionAvail.x
            let rightEdgeX = contentStartX + availW

            // Classic Mac OS 9 AppleShare header: 32x32 icon + Charcoal prompt + black Geneva caption
            Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                TextWrapped("Change password for \"\(trimmedUser)\" on \"\(server.name)\":")
                let subtitle = state.changePasswordPromptNote.isEmpty
                    ? server.subtitle
                    : state.changePasswordPromptNote
                Caption(subtitle, wrapped: true)
            }

            Spacing()
            Spacing()

            BeginDisabled(state.isChangingPassword) { [self] in
                FormGrid(
                    labels: ["Old Password:", "New Password:", "Verify Password:"],
                    startX: contentStartX,
                    rightEdgeX: rightEdgeX,
                    gap: 10,
                    minFieldWidth: 140
                ) { [self] form in
                    form.row("Old Password:") {
                        if UI.isWindowAppearing && state.changePasswordOld.isEmpty {
                            SetKeyboardFocusHere()
                        }
                        InputText("##chgpwd_old", text: state.$changePasswordOld,
                                  flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                            .onSubmit { [self] in
                                if canSubmit { state.submitChangePassword() }
                            }
                    }

                    form.row("New Password:") {
                        if UI.isWindowAppearing && !state.changePasswordOld.isEmpty {
                            SetKeyboardFocusHere()
                        }
                        InputText("##chgpwd_new", text: state.$changePasswordNew,
                                  flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                            .onSubmit { [self] in
                                if canSubmit { state.submitChangePassword() }
                            }
                    }

                    form.row("Verify Password:") {
                        InputText("##chgpwd_verify", text: state.$changePasswordVerify,
                                  flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                            .onSubmit { [self] in
                                if canSubmit { state.submitChangePassword() }
                            }
                    }
                }
            }

            // Classic Mac inline error / mismatch feedback (Stop icon + black Geneva text, no modern banners)
            if !state.changePasswordError.isEmpty {
                Spacing()
                Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(16, 16))
                SameLine(spacing: 8)
                Caption(state.changePasswordError, wrapped: true)
            } else if mismatch {
                Spacing()
                Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(16, 16))
                SameLine(spacing: 8)
                Caption("The new passwords do not match.", wrapped: true)
            }

            Spacing()
            Separator()
            Spacing()

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 84, enabled: !state.isChangingPassword) { [self] in
                        state.cancelChangePassword()
                    },
                    DialogButton(state.isChangingPassword ? "Changing..." : "OK", minWidth: 88, enabled: canSubmit, isDefault: true) { [self] in
                        state.submitChangePassword()
                    }
                ],
                width: availW
            )
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(14, 12))
    }
}
