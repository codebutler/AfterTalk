// LoginScreen.swift
// AfterTalkGUI
//
// AFP login dialog (Guest / Registered User)

import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct LoginScreen: Screen {
    let state: AppState
    let server: ServerSelection

    @UIBuilder var body: Void {
        SetNextWindowSize(ImVec2(340, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        Window("Connect to \(server.name)###login_dialog", flags: ImGuiWindowFlags(
            ImGuiWindowFlags_NoCollapse.rawValue |
            ImGuiWindowFlags_NoDocking.rawValue |
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .login }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                state.cancelLogin()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                if !state.isConnecting { state.connectToServer(server) }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                if !state.isConnecting { state.connectToServer(server) }
            }

            TextWrapped("Connect to the file server \"\(server.name)\" as:")
            Spacing()

            RadioButtonInt("Guest", value: state.$loginMode, buttonValue: 0)
            RadioButtonInt("Registered User", value: state.$loginMode, buttonValue: 1)

            Spacing()

            BeginDisabled(state.loginMode != 1) { [self] in
                Text("Name:")
                SameLine(offsetFromStartX: 96)
                SetNextItemWidth(-1)
                InputText("##username", text: state.$username)
                    .onSubmit { [self] in
                        if !state.isConnecting { state.connectToServer(server) }
                    }

                Text("Password:")
                SameLine(offsetFromStartX: 96)
                SetNextItemWidth(-1)
                InputText("##password", text: state.$password,
                          flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                    .onSubmit { [self] in
                        if !state.isConnecting { state.connectToServer(server) }
                    }

                Spacing()
                Checkbox("Save password in Keychain", value: state.$savePassword)
            }

            Spacing()
            Separator()
            Spacing()

            if !state.connectionError.isEmpty {
                TextWrapped(state.connectionError)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.85, 0.1, 0.1, 1))
                Spacing()
            }

            // Right-aligned buttons with Platinum default ring spacing
            Dummy(size: ImVec2(0, 0))
            SameLine(offsetFromStartX: 340 - 204)
            Button("Cancel", size: ImVec2(80, 0)) { [self] in
                state.cancelLogin()
            }
            SameLine(spacing: 12)
            BeginDisabled(state.isConnecting) { [self] in
                Button(state.isConnecting ? "Connecting..." : "Connect", size: ImVec2(96, 0)) {
                    state.connectToServer(server)
                }
                .isDefault(!state.isConnecting)
            }
            Spacing()
        }
    }
}
