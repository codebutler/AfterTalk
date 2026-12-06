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
        SetNextWindowSize(ImVec2(320, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        Window("Connect to \(server.name)", flags: ImGuiWindowFlags(
            ImGuiWindowFlags_NoCollapse.rawValue |
            ImGuiWindowFlags_NoDocking.rawValue |
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )) {
            Text("Connect to the file server \"\(server.name)\" as:")
            Spacing()

            RadioButtonInt("Guest", value: state.$loginMode, buttonValue: 0)
            RadioButtonInt("Registered User", value: state.$loginMode, buttonValue: 1)

            Spacing()

            BeginDisabled(state.loginMode != 1) {
                Text("Name:")
                SameLine(offsetFromStartX: 100)
                SetNextItemWidth(-1)
                InputText("##username", text: state.$username)

                Text("Password:")
                SameLine(offsetFromStartX: 100)
                SetNextItemWidth(-1)
                InputText("##password", text: state.$password,
                          flags: Int32(ImGuiInputTextFlags_Password.rawValue))

                Spacing()
                Checkbox("Save password in Keychain", value: state.$savePassword)
            }

            Spacing()
            Separator()
            Spacing()

            if !state.connectionError.isEmpty {
                TextWrapped(state.connectionError)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1, 0.2, 0.2, 1))
                Spacing()
            }

            // Right-aligned buttons
            Dummy(size: ImVec2(0, 0))
            SameLine(offsetFromStartX: 320 - 188 - 16)
            Button("Cancel", size: ImVec2(80, 0)) { [self] in
                state.goBackToChooser()
            }
            SameLine(spacing: 8)
            BeginDisabled(state.isConnecting) { [self] in
                Button(state.isConnecting ? "Connecting..." : "Connect", size: ImVec2(100, 0)) {
                    state.connectToServer(server)
                }
            }
        }
    }
}
