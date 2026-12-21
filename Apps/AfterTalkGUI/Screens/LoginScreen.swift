// LoginScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 AFP login dialog (Guest / Registered User + Keychain)

import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct LoginScreen: Screen {
    let state: AppState
    let server: ServerSelection

    // Outer 392pt -> usable content width = 392 - 29 = 363pt
    private let dialogWidth: Float = 392
    private let contentWidth: Float = 363

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        SetNextWindowSize(ImVec2(dialogWidth, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        Window("Connect to Server\(AfterTalkWindowID.login)", flags: windowFlags) { [self] in
            OnWindowFocused { [self] in state._focusedWindow = .login }

            let canConnect = !state.isConnecting
                && (state.loginMode == 0 || !state.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                state.cancelLogin()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                if canConnect { state.connectToServer(server) }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                if canConnect { state.connectToServer(server) }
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
            let labelColX = PlatinumForm.labelColumnX(labels: ["Name:", "Password:"], startX: indentX, gap: 10)
            let fieldWidth = max(120, rightEdgeX - labelColX)

            BeginDisabled(state.loginMode != 1) { [self] in
                SetCursorPosX(indentX)
                Text("Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                if UI.isWindowAppearing && state.loginMode == 1 && state.username.isEmpty {
                    SetKeyboardFocusHere()
                }
                SetNextItemWidth(fieldWidth)
                InputText("##username", text: state.$username)
                    .onSubmit { [self] in
                        if canConnect { state.connectToServer(server) }
                    }

                SetCursorPosX(indentX)
                Text("Password:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                if UI.isWindowAppearing && state.loginMode == 1 && !state.username.isEmpty {
                    SetKeyboardFocusHere()
                }
                SetNextItemWidth(fieldWidth)
                InputText("##password", text: state.$password,
                          flags: Int32(ImGuiInputTextFlags_Password.rawValue))
                    .onSubmit { [self] in
                        if canConnect { state.connectToServer(server) }
                    }

                Spacing()
                SetCursorPosX(indentX)
                Checkbox("Add to Keychain", value: state.$savePassword)
            }

            Spacing()
            Separator()
            Spacing()

            let cancelW: Float = 84
            let connectW: Float = 92
            let btnGap: Float = 12
            let btnStartX = (rightEdgeX - 3) - (cancelW + btnGap + connectW)

            Dummy(size: ImVec2(0, 0))
            SameLine(offsetFromStartX: btnStartX)
            Button("Cancel", size: ImVec2(cancelW, 0)) { [self] in
                state.cancelLogin()
            }
            SameLine(spacing: btnGap)
            BeginDisabled(!canConnect) { [self] in
                Button(state.isConnecting ? "Connecting..." : "Connect", size: ImVec2(connectW, 0)) {
                    state.connectToServer(server)
                }
                .isDefault(canConnect)
            }
            Spacing()
        }
    }
}
