// RemoteLoginDialogs.swift
// AfterTalkGUI
//
// Dialogs that ask how to log in to a remote computer, and for a Timbuktu FlashNote. They are windows of
// their own: a remote window can need them while the main window is closed or collapsed to its toolbar.

import AppleNetworkAssistant
import Foundation
import TimbuktuProtocol
import CImGui
import SwiftImGui

/// A dialog over the window that asked for it, closed by its close box or Escape.
@MainActor
private struct RemoteDialog: Screen {
    let title: String
    let onFocused: () -> Void
    let dismiss: () -> Void
    let content: () -> Void

    init(
        _ title: String, onFocused: @escaping () -> Void, dismiss: @escaping () -> Void,
        @UIBuilder content: @escaping () -> Void
    ) {
        self.title = title
        self.onFocused = onFocused
        self.dismiss = dismiss
        self.content = content
    }

    @UIBuilder var body: Void {
        Window(
            title,
            style: .dialog,
            open: Binding(get: { true }, set: { if !$0 { dismiss() } }),
            isModal: true
        ) { [self] in
            OnWindowFocused { onFocused() }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { dismiss() }
            content()
        }
    }
}

/// Asks for the Network Assistant name and password of a computer.
@MainActor
struct ANAPasswordDialog: Screen {
    let appState: AppState

    private var ana: ANAService { appState.anaService }

    @UIBuilder var body: Void {
        RemoteDialog(
            "Connect to Client\(AfterTalkWindowID.anaPassword)",
            onFocused: { appState._focusedWindow = .anaPassword },
            dismiss: { ana.cancelPasswordPrompt() }
        ) { [self] in
            let startX = UI.cursorPos.x
            let width: Float = 360
            let fieldColX = startX + 80
            let name = ana.pendingAuthMachine?.endpoint.name ?? "Classic Mac"

            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Enter the Network Assistant credentials for")
                Text("\"\(name)\":")
            }

            Spacing()
            Text("User:").alignTextToFramePadding()
            SameLine(offsetFromStartX: fieldColX)
            SetNextItemWidth(width - 80)
            InputText("##ana_user_input", text: ana.$usernameDraft)

            Text("Password:").alignTextToFramePadding()
            SameLine(offsetFromStartX: fieldColX)
            if UI.isWindowAppearing {
                SetKeyboardFocusHere()
            }
            SetNextItemWidth(width - 80)
            InputText(
                "##ana_pwd_input",
                text: ana.$passwordDraft,
                flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
            )
            Caption("Leave User blank for Classic Mac OS (default password: xyzzy).")

            if !ana.passwordPromptError.isEmpty {
                Spacing()
                ErrorText(ana.passwordPromptError)
            }

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 84) { [self] in
                        ana.cancelPasswordPrompt()
                    },
                    DialogButton("Connect", minWidth: 84, isDefault: true) { [self] in
                        ana.submitPasswordPrompt { [self] iface in
                            guard !iface.isEmpty, iface != "udp" else { return false }
                            return appState.shouldUseHelper(forInterface: iface)
                        }
                    },
                ],
                width: width
            )
        }
    }
}

/// Asks whether to log in to a Timbuktu host as a guest or with a name and password.
@MainActor
struct TimbuktuLoginDialog: Screen {
    let appState: AppState

    private var tb: TimbuktuService { appState.timbuktuService }

    @UIBuilder var body: Void {
        RemoteDialog(
            "Connect to Timbuktu Host\(AfterTalkWindowID.timbuktuLogin)",
            onFocused: { appState._focusedWindow = .timbuktuLogin },
            dismiss: { tb.showAuthModal = false }
        ) { [self] in
            let startX = UI.cursorPos.x
            let width: Float = 368
            let fieldColX = startX + 74

            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Connect to \"\(tb.authHost?.endpoint.name ?? "Timbuktu Host")\"")
                Caption("Select Guest or Registered User credentials:")
            }
            Spacing()

            let guestBinding = Binding<Int32>(
                get: { tb.authUseGuest ? 0 : 1 },
                set: { tb.authUseGuest = ($0 == 0) }
            )
            RadioButtonInt("Guest", value: guestBinding, buttonValue: 0)
            SameLine(spacing: 16)
            RadioButtonInt("Registered User", value: guestBinding, buttonValue: 1)

            Spacing()
            BeginDisabled(tb.authUseGuest) { [self] in
                Text("Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: fieldColX)
                SetNextItemWidth(width - 74)
                InputText("##tb_auth_user", text: tb.$authUsernameDraft)

                Text("Password:").alignTextToFramePadding()
                SameLine(offsetFromStartX: fieldColX)
                SetNextItemWidth(width - 74)
                InputText(
                    "##tb_auth_pass",
                    text: tb.$authPasswordDraft,
                    flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
                )
            }

            if !tb.authErrorText.isEmpty {
                Spacing()
                ErrorText(tb.authErrorText)
            }

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 84) { [self] in tb.showAuthModal = false },
                    DialogButton("Connect", minWidth: 84, isDefault: true) { [self] in tb.submitAuthModal() },
                ],
                width: width
            )
        }
    }
}

/// Asks for the text of a FlashNote to a Timbuktu host. A remote window has a dialog of its own for this.
@MainActor
struct TimbuktuFlashNoteDialog: Screen {
    let appState: AppState

    private var tb: TimbuktuService { appState.timbuktuService }

    @UIBuilder var body: Void {
        RemoteDialog(
            "Send FlashNote\(AfterTalkWindowID.timbuktuFlashNote)",
            onFocused: { appState._focusedWindow = .timbuktuFlashNote },
            dismiss: { tb.showFlashNoteModal = false }
        ) { [self] in
            let width: Float = 380

            Text("Send a FlashNote to \"\(tb.flashNoteHost?.endpoint.name ?? "Timbuktu Host")\":")
            Spacing()
            if UI.isWindowAppearing {
                SetKeyboardFocusHere()
            }
            SetNextItemWidth(width)
            InputTextWithHint("##tb_fn_body", hint: "Message text...", text: tb.$flashNoteDraft)

            if !tb.flashNoteErrorText.isEmpty {
                Spacing()
                ErrorText(tb.flashNoteErrorText)
            }

            let hasText = !tb.flashNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 84) { [self] in tb.showFlashNoteModal = false },
                    DialogButton(
                        "Send", minWidth: 84, enabled: hasText && tb.flashNoteHost != nil, isDefault: true
                    ) { [self] in
                        guard let host = tb.flashNoteHost else { return }
                        let message = tb.flashNoteDraft
                        tb.flashNoteDraft = ""
                        tb.flashNoteErrorText = ""
                        tb.showFlashNoteModal = false
                        tb.sendFlashNote(to: host, message: message)
                    },
                ],
                width: width
            )
        }
    }
}
