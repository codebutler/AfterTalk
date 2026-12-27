// LoginScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 AFP login dialog (Guest / Registered User + Keychain)

import SwiftImGui
import CImGui
import AFPProtocol
import Foundation

@MainActor
struct LoginScreen: Screen {
    let state: AppState
    let server: ServerSelection

    // Outer 436pt -> usable content width = 436 - 29 = 407pt (room for leading Change Password... + trailing Cancel/Connect)
    private let dialogWidth: Float = 436
    private let contentWidth: Float = 407

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        Window("Connect to Server\(AfterTalkWindowID.login)",
               size: ImVec2(dialogWidth, 0),
               sizeCondition: .always,
               isModal: true,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .login }

            let trimmedUser = state.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let canConnect = !state.isConnecting
                && !state.showChangePasswordModal
                && (state.loginMode == 0 || !trimmedUser.isEmpty)
            let canChangePassword = state.loginServerSupportsChangePassword
                && state.loginMode == 1
                && !trimmedUser.isEmpty
                && !state.isConnecting
                && !state.showChangePasswordModal

            if !state.showChangePasswordModal {
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    state.cancelLogin()
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
                    if canConnect { state.connectToServer(server) }
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
                    if canConnect { state.connectToServer(server) }
                }
            }

            let rightEdgeX = PlatinumForm.windowPadX + contentWidth

            // Header with 32x32 AppleShare icon and black Geneva subtitle
            Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Connect to the file server \"\(server.name)\" as:")
                Caption(server.subtitle)
            }

            Spacing()

            RadioButtonInt("Guest", value: state.$loginMode, buttonValue: 0)
            RadioButtonInt("Registered User", value: state.$loginMode, buttonValue: 1)

            Spacing()

            // Indented under Registered User, aligned to one right edge
            let indentX: Float = PlatinumForm.windowPadX + 20

            BeginDisabled(state.loginMode != 1 || state.showChangePasswordModal) { [self] in
                FormGrid(labels: ["Name:", "Password:"], startX: indentX, rightEdgeX: rightEdgeX, gap: 10, minFieldWidth: 120) { [self] form in
                    form.row("Name:") {
                        if UI.isWindowAppearing && state.loginMode == 1 && state.username.isEmpty {
                            SetKeyboardFocusHere()
                        }
                        InputText("##username", text: state.$username)
                            .onSubmit { [self] in
                                if canConnect { state.connectToServer(server) }
                            }
                    }

                    form.row("Password:") {
                        if UI.isWindowAppearing && state.loginMode == 1 && !state.username.isEmpty {
                            SetKeyboardFocusHere()
                        }
                        InputText("##password", text: state.$password,
                                  flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                            .onSubmit { [self] in
                                if canConnect { state.connectToServer(server) }
                            }
                    }
                }

                Spacing()
                SetCursorPosX(indentX)
                Checkbox("Add to Keychain", value: state.$savePassword)
            }

            if !state.loginStatusNote.isEmpty {
                Spacing()
                SetCursorPosX(indentX)
                Caption(state.loginStatusNote, wrapped: true)
            }

            Spacing()
            Separator()
            Spacing()

            // Classic Mac OS 9 AppleShare Chooser layout: leading "Change Password..." when
            // server advertises SupportsChgPwd (0x0002), trailing "Cancel" & default "Connect".
            let leadingButtons: [DialogButton] = state.loginServerSupportsChangePassword
                ? [
                    DialogButton("Change Password...", minWidth: 146, enabled: canChangePassword) { [self] in
                        state.openChangePasswordDialog()
                    }
                ]
                : []

            DialogButtonBar(
                leading: leadingButtons,
                trailing: [
                    DialogButton("Cancel", minWidth: 84, enabled: !state.showChangePasswordModal) { [self] in
                        state.cancelLogin()
                    },
                    DialogButton(state.isConnecting ? "Connecting..." : "Connect", minWidth: 92, enabled: canConnect, isDefault: !state.showChangePasswordModal) { [self] in
                        state.connectToServer(server)
                    }
                ],
                width: contentWidth
            )
            Spacing()
        }
    }
}
