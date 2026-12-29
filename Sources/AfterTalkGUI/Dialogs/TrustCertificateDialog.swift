// TrustCertificateDialog.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 8/9 Platinum Trust-On-First-Use (TOFU) modal for
// native direct LAN `wss://` connections:
// - First connection: displays host:port and the server's leaf X.509 SHA-256
//   fingerprint so the user can click `Trust and Connect` (persisted as the
//   pinned fingerprint on `SavedRemoteHost`) or `Cancel`.
// - Certificate changed: warns loudly in Platinum error red showing BOTH the
//   previously trusted fingerprint and the new observed fingerprint.

import Foundation
import SwiftImGui
import CImGui

@MainActor
struct TrustCertificateDialog: Screen {
    let appState: AppState
    let prompt: PendingTLSTrustPrompt

    private let dialogWidth: Float = 496
    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let isChanged = prompt.isCertificateChanged
        let title = isChanged
            ? "Certificate Changed\(AfterTalkWindowID.trustCertificate)"
            : "Trust Certificate\(AfterTalkWindowID.trustCertificate)"

        let isOpenBinding = Binding<Bool>(
            get: { appState.pendingTLSTrustPrompt != nil },
            set: { if !$0 { appState.cancelPendingTLSTrustPrompt() } }
        )

        Window(
            title,
            open: isOpenBinding,
            size: ImVec2(dialogWidth, 0),
            sizeCondition: .always,
            minSize: ImVec2(dialogWidth, 0),
            maxSize: ImVec2(dialogWidth, 900),
            flags: windowFlags
        ) { [self] in
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) { [self] in
                appState.cancelPendingTLSTrustPrompt()
            }

            let innerW = dialogWidth - 28
            let iconColW: Float = 44

            let rowOrigin = UI.cursorPos
            Image(textureID: SystemIconTextures.shared.remoteManagement32, size: ImVec2(32, 32))
            SetCursorPos(ImVec2(rowOrigin.x + iconColW, rowOrigin.y))

            Group {
                if isChanged {
                    Text("Certificate changed for \(prompt.host):\(prompt.port)")
                        .wrapped()
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                    Spacing()
                    Caption(
                        "This host's certificate no longer matches the trusted fingerprint. Only continue if you regenerated its certificate.",
                        wrapped: true
                    )
                } else {
                    Text("Verify certificate for \(prompt.host):\(prompt.port)")
                        .wrapped()
                    Spacing()
                    Caption(
                        "This host uses a self-signed certificate. Compare its SHA-256 fingerprint with the host before trusting it.",
                        wrapped: true
                    )
                }
            }

            Spacing()
            Text(isChanged ? "New SHA-256 Fingerprint:" : "SHA-256 Fingerprint:").alignTextToFramePadding()
            let observedBinding = Binding<String>(
                get: { prompt.observedFingerprint },
                set: { _ in }
            )
            WithFont(AppFonts.monospace ?? AppFonts.geneva) {
                InputTextMultiline(
                    "##tofu_observed_fp",
                    text: observedBinding,
                    bufferSize: 256,
                    size: ImVec2(innerW, 46),
                    flags: ImGuiInputTextFlags(
                        ImGuiInputTextFlags_ReadOnly.rawValue |
                        ImGuiInputTextFlags_WordWrap.rawValue
                    )
                )
            }

            if isChanged, let prev = prompt.previousPinnedFingerprint {
                Spacing()
                Caption("Previously trusted: \(prev)", wrapped: true)
            }

            Spacing()
            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 82) { [self] in
                        appState.cancelPendingTLSTrustPrompt()
                    },
                    DialogButton(isChanged ? "Trust New Certificate" : "Trust and Connect", minWidth: isChanged ? 156 : 136, isDefault: true) { [self] in
                        appState.acceptPendingTLSTrustPrompt()
                    },
                ],
                width: innerW
            )
        }
    }
}
