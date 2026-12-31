// LoginScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 AFP login dialog (Guest / Registered User + Keychain)

import AfterTalkClient
import SwiftImGui
import CImGui
import AFPProtocol
import Foundation

@MainActor
struct LoginScreen: Screen {
    let state: AppState
    let server: ServerSelection

    private let dialogWidth: Float = 444

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        // The close box does what Cancel does, and like Cancel it waits while Change Password is open.
        let openBinding = Binding<Bool>(
            get: { true },
            set: { [self] isOpen in
                if !isOpen && !state.login.changePassword.isOpen { state.login.cancel() }
            }
        )

        Window("Connect to Server\(AfterTalkWindowID.login)",
               open: openBinding,
               size: ImVec2(dialogWidth, 0),
               sizeCondition: .always,
               isModal: true,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .login }

            let trimmedUser = state.login.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let canConnect = !state.login.isConnecting
                && !state.login.changePassword.isOpen
                && (state.login.mode == 0 || !trimmedUser.isEmpty)
            let canChangePassword = state.login.supportsChangePassword
                && state.login.mode == 1
                && !trimmedUser.isEmpty
                && !state.login.isConnecting
                && !state.login.changePassword.isOpen

            if !state.login.changePassword.isOpen {
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    state.login.cancel()
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), suppressWhenControlFocused: true) { [self] in
                    if canConnect { state.login.connect(to: server) }
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), suppressWhenControlFocused: true) { [self] in
                    if canConnect { state.login.connect(to: server) }
                }
            }

            let startX = UI.cursorPos.x
            let availW = UI.contentRegionAvail.x
            let rightEdgeX = startX + availW

            // Header with 32x32 AppleShare icon and black Geneva subtitle
            Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Connect to the file server \"\(server.name)\" as:")
                Caption(server.subtitle)
            }

            Spacing()

            RadioButtonInt("Guest", value: state.login.$mode, buttonValue: 0)
            RadioButtonInt("Registered User", value: state.login.$mode, buttonValue: 1)

            Spacing()

            // Indented under Registered User, aligned to one right edge
            let indentX: Float = startX + 20

            BeginDisabled(state.login.mode != 1 || state.login.changePassword.isOpen) { [self] in
                FormGrid(labels: ["Name:", "Password:"], startX: indentX, rightEdgeX: rightEdgeX, gap: 10, minFieldWidth: 120) { [self] form in
                    form.row("Name:") {
                        if UI.isWindowAppearing && state.login.mode == 1 && state.login.username.isEmpty {
                            SetKeyboardFocusHere()
                        }
                        InputText("##username", text: state.login.$username)
                            .onSubmit { [self] in
                                if canConnect { state.login.connect(to: server) }
                            }
                    }

                    form.row("Password:") {
                        if UI.isWindowAppearing && state.login.mode == 1 && !state.login.username.isEmpty {
                            SetKeyboardFocusHere()
                        }
                        InputText("##password", text: state.login.$password,
                                  flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                            .onSubmit { [self] in
                                if canConnect { state.login.connect(to: server) }
                            }
                    }
                }

                if let savePasswordLabel = state.mountLabels.savePasswordLabel {
                    Spacing()
                    SetCursorPosX(indentX)
                    Checkbox(savePasswordLabel, value: state.login.$savePassword)
                }
            }

            if !state.login.statusNote.isEmpty {
                Spacing()
                SetCursorPosX(indentX)
                Caption(state.login.statusNote, wrapped: true)
            }

            // Classic Mac OS 9 AppleShare Chooser layout: leading "Change Password..." when
            // server advertises SupportsChgPwd (0x0002), trailing "Cancel" & default "Connect".
            let leadingButtons: [DialogButton] = state.login.supportsChangePassword
                ? [
                    DialogButton("Change Password...", minWidth: 146, enabled: canChangePassword) { [self] in
                        state.login.openChangePassword()
                    }
                ]
                : []

            DialogButtonBar(
                leading: leadingButtons,
                trailing: [
                    DialogButton("Cancel", minWidth: 84, enabled: !state.login.changePassword.isOpen) { [self] in
                        state.login.cancel()
                    },
                    DialogButton(state.login.isConnecting ? "Connecting..." : "Connect", minWidth: 92, enabled: canConnect, isDefault: !state.login.changePassword.isOpen) { [self] in
                        state.login.connect(to: server)
                    }
                ],
                width: availW
            )
        }
        .dialogPadding()
    }
}
