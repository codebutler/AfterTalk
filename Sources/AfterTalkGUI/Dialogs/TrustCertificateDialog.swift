// TrustCertificateDialog.swift
// AfterTalkGUI
//
// Authentic Classic Mac OS 8/9 Platinum Trust-On-First-Use (TOFU) modal for
// native direct LAN `wss://` connections:
// - First connection: displays host:port and the server's leaf X.509 SHA-256
//   fingerprint so the user can inspect full certificate details via
//   `View Certificate...` before clicking `Trust and Connect` or `Cancel`.
// - Certificate changed: warns loudly in Platinum error red showing BOTH the
//   previously trusted fingerprint and the new observed fingerprint.

import Foundation
import SwiftImGui
import CImGui

@MainActor
struct TrustCertificateDialog: Screen {
    let appState: AppState
    let prompt: PendingTLSTrustPrompt

    private let dialogWidth: Float = 520
    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let isChanged = prompt.isCertificateChanged
        let showDetails = appState.remoteHost.showTrustDetails
        let title = isChanged
            ? "Certificate Changed\(AfterTalkWindowID.trustCertificate)"
            : "Trust Certificate\(AfterTalkWindowID.trustCertificate)"

        let isOpenBinding = Binding<Bool>(
            get: { appState.remoteHost.trustPrompt != nil },
            set: { if !$0 { appState.remoteHost.cancelTrustPrompt() } }
        )

        Window(
            title,
            open: isOpenBinding,
            size: ImVec2(dialogWidth, 0),
            sizeCondition: .always,
            minSize: ImVec2(dialogWidth, 0),
            maxSize: ImVec2(dialogWidth, 900),
            isModal: true,
            flags: windowFlags
        ) { [self] in
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) { [self] in
                appState.remoteHost.cancelTrustPrompt()
            }

            let innerW = UI.contentRegionAvail.x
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

            if showDetails {
                Spacing()
                renderCertificateDetailsBox(width: innerW)
            }

            DialogButtonBar(
                leading: [
                    DialogButton(showDetails ? "Hide Certificate" : "View Certificate...", minWidth: 130) { [self] in
                        appState.remoteHost.showTrustDetails.toggle()
                    },
                ],
                trailing: [
                    DialogButton("Cancel", minWidth: 78) { [self] in
                        appState.remoteHost.cancelTrustPrompt()
                    },
                    DialogButton(isChanged ? "Trust New Certificate" : "Trust and Connect", minWidth: isChanged ? 156 : 136) { [self] in
                        appState.remoteHost.acceptTrustPrompt()
                    },
                ],
                width: innerW
            )
        }
        .dialogPadding()
    }

    @UIBuilder private func renderCertificateDetailsBox(width: Float) -> Void {
        let subjectText = prompt.subjectCommonName.map { "CN=\($0)" } ?? "CN=\(prompt.host)"
        let issuerBase = prompt.issuerCommonName.map { "CN=\($0)" } ?? subjectText
        let issuerText = prompt.isSelfSigned ? "\(issuerBase) (Self-Signed)" : issuerBase
        let endpointText = "\(prompt.host):\(prompt.port)"
        let algorithmText = prompt.publicKeyAlgorithm ?? "ECDSA P-384 (SHA-384)"
        let validityText: String = {
            switch (prompt.validFrom, prompt.validUntil) {
            case let (from?, until?): return "\(from) to \(until)"
            case let (nil, until?): return "Expires \(until)"
            case let (from?, nil): return "Valid from \(from)"
            case (nil, nil): return prompt.isSelfSigned ? "Self-signed host certificate" : "X.509 v3 certificate"
            }
        }()

        let labels = ["Subject:", "Issuer:", "Endpoint:", "Algorithm:", "Validity:", "Serial:"]

        PlatinumGroupBox("Certificate Details", width: width) {
            let startX = UI.cursorPos.x
            let valueX = PlatinumForm.labelColumnX(labels: labels, startX: startX, gap: 10)
            renderDetailRow(label: "Subject:", value: subjectText, startX: startX, valueX: valueX)
            renderDetailRow(label: "Issuer:", value: issuerText, startX: startX, valueX: valueX)
            renderDetailRow(label: "Endpoint:", value: endpointText, startX: startX, valueX: valueX)
            renderDetailRow(label: "Algorithm:", value: algorithmText, startX: startX, valueX: valueX)
            renderDetailRow(label: "Validity:", value: validityText, startX: startX, valueX: valueX)
            if let serial = prompt.serialNumber, !serial.isEmpty {
                renderDetailRow(label: "Serial:", value: serial, startX: startX, valueX: valueX, monospace: true)
            }
        }
    }

    @UIBuilder private func renderDetailRow(
        label: String,
        value: String,
        startX: Float,
        valueX: Float,
        monospace: Bool = false
    ) -> Void {
        let labelW = UI.calcTextSize(label).x
        SetCursorPosX(max(startX, valueX - 10 - labelW))
        Text(label)
        SameLine()
        SetCursorPosX(valueX)
        if monospace {
            WithFont(AppFonts.monospace ?? AppFonts.geneva) {
                Text(value).wrapped()
            }
        } else {
            GenevaScope {
                Text(value).wrapped()
            }
        }
    }
}
