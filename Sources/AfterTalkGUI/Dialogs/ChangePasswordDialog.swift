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
        // The close box does what Cancel does, and like Cancel it waits while the server is answering.
        let openBinding = Binding<Bool>(
            get: { true },
            set: { [self] isOpen in
                if !isOpen && !state.login.changePassword.isWorking { state.login.cancelChangePassword() }
            }
        )

        Window("Change Password\(AfterTalkWindowID.changePassword)",
               open: openBinding,
               size: ImVec2(dialogWidth, 0),
               sizeCondition: .always,
               isModal: true,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .changePassword }

            let trimmedUser = state.login.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let mismatch = !state.login.changePassword.verifyPassword.isEmpty && state.login.changePassword.newPassword != state.login.changePassword.verifyPassword
            let canSubmit = !state.login.changePassword.isWorking
                && !trimmedUser.isEmpty
                && !state.login.changePassword.newPassword.isEmpty
                && state.login.changePassword.newPassword == state.login.changePassword.verifyPassword

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                state.login.cancelChangePassword()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
                if canSubmit { state.login.submitChangePassword() }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
                if canSubmit { state.login.submitChangePassword() }
            }

            let contentStartX = UI.cursorPos.x
            let availW = UI.contentRegionAvail.x
            let rightEdgeX = contentStartX + availW

            // Classic Mac OS 9 AppleShare header: 32x32 icon + Charcoal prompt + black Geneva caption
            Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                TextWrapped("Change password for \"\(trimmedUser)\" on \"\(server.name)\":")
                let subtitle = state.login.changePassword.promptNote.isEmpty
                    ? server.subtitle
                    : state.login.changePassword.promptNote
                Caption(subtitle, wrapped: true)
            }

            Spacing()
            Spacing()

            BeginDisabled(state.login.changePassword.isWorking) { [self] in
                FormGrid(
                    labels: ["Old Password:", "New Password:", "Verify Password:"],
                    startX: contentStartX,
                    rightEdgeX: rightEdgeX,
                    gap: 10,
                    minFieldWidth: 140
                ) { [self] form in
                    form.row("Old Password:") {
                        if UI.isWindowAppearing && state.login.changePassword.oldPassword.isEmpty {
                            SetKeyboardFocusHere()
                        }
                        InputText("##chgpwd_old", text: state.login.changePassword.$oldPassword,
                                  flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                            .onSubmit { [self] in
                                if canSubmit { state.login.submitChangePassword() }
                            }
                    }

                    form.row("New Password:") {
                        if UI.isWindowAppearing && !state.login.changePassword.oldPassword.isEmpty {
                            SetKeyboardFocusHere()
                        }
                        InputText("##chgpwd_new", text: state.login.changePassword.$newPassword,
                                  flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                            .onSubmit { [self] in
                                if canSubmit { state.login.submitChangePassword() }
                            }
                    }

                    form.row("Verify Password:") {
                        InputText("##chgpwd_verify", text: state.login.changePassword.$verifyPassword,
                                  flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                            .onSubmit { [self] in
                                if canSubmit { state.login.submitChangePassword() }
                            }
                    }
                }
            }

            // Classic Mac inline error / mismatch feedback (Stop icon + black Geneva text, no modern banners)
            if !state.login.changePassword.errorMessage.isEmpty {
                Spacing()
                Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(16, 16))
                SameLine(spacing: 8)
                Caption(state.login.changePassword.errorMessage, wrapped: true)
            } else if mismatch {
                Spacing()
                Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(16, 16))
                SameLine(spacing: 8)
                Caption("The new passwords do not match.", wrapped: true)
            }

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 84, enabled: !state.login.changePassword.isWorking) { [self] in
                        state.login.cancelChangePassword()
                    },
                    DialogButton(state.login.changePassword.isWorking ? "Changing..." : "OK", minWidth: 88, enabled: canSubmit, isDefault: true) { [self] in
                        state.login.submitChangePassword()
                    }
                ],
                width: availW
            )
        }
        .dialogPadding()
    }
}
