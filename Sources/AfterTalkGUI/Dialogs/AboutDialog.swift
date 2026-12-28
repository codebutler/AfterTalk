// AboutDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum "About AfterTalk" window featuring the AfterTalk
// Liquid Glass app icon (Light and Dark appearances).

import Foundation
import SwiftImGui
import CImGui

@MainActor
struct AboutDialog: Screen {
    let appState: AppState

    private let windowWidth: Float = 344

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    private var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        if let short, !short.isEmpty {
            return short
        }
        return "1.0"
    }

    @UIBuilder var body: Void {
        let openBinding = Binding<Bool>(
            get: { appState.showAbout },
            set: { newValue in
                appState.showAbout = newValue
                if !newValue, case .about = appState._focusedWindow {
                    appState._focusedWindow = nil
                }
            }
        )

        Window(
            "About AfterTalk\(AfterTalkWindowID.about)",
            open: openBinding,
            size: ImVec2(windowWidth, 0),
            sizeCondition: .always,
            flags: windowFlags
        ) { [self] in
            OnWindowFocused { [self] in
                appState._focusedWindow = .about
            }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), allowInTextInput: true) { [self] in
                dismiss()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), allowInTextInput: true) { [self] in
                dismiss()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                dismiss()
            }

            let availW = UI.contentRegionAvail.x
            let startX = UI.cursorPos.x

            Spacing()

            // Crisp 64x64pt (@2x+ from 256x256 Liquid Glass render) AfterTalk app icon
            let iconSize: Float = 64
            SetCursorPosX(startX + floor((availW - iconSize) * 0.5))
            Image(
                textureID: SystemIconTextures.shared.aftertalk128(dark: UI.isDarkMode),
                size: ImVec2(iconSize, iconSize)
            )

            Spacing()

            // Centered Charcoal application title
            let title = "AfterTalk"
            let titleSize = UI.calcTextSize(title)
            SetCursorPosX(startX + floor((availW - titleSize.x) * 0.5))
            Text(title)

            // Centered Geneva version, concise tagline, author credit & repository link
            WithFont(AppFonts.geneva ?? AppFonts.charcoal) {
                let versionText = "Version \(appVersion)"
                let verSize = UI.calcTextSize(versionText)
                SetCursorPosX(startX + floor((availW - verSize.x) * 0.5))
                Text(versionText)

                Spacing()

                let tagline = "Classic Mac networking for modern computers."
                let tagSize = UI.calcTextSize(tagline)
                SetCursorPosX(startX + floor((availW - tagSize.x) * 0.5))
                Text(tagline)

                Spacing()

                let author = "Written by Eric Butler"
                let authorSize = UI.calcTextSize(author)
                SetCursorPosX(startX + floor((availW - authorSize.x) * 0.5))
                Text(author)

                let repoLabel = "github.com/codebutler/AfterTalk"
                let repoSize = UI.calcTextSize(repoLabel)
                SetCursorPosX(startX + floor((availW - repoSize.x) * 0.5))
                TextLink(repoLabel) {
                    if let url = URL(string: "https://github.com/codebutler/AfterTalk") {
                        PlatformBridge.openURL(url)
                    }
                }
            }

            Spacing()
            Separator()
            Spacing()

            // Classic Mac OS 9 concise feature summary & MIT license notice in crisp Geneva
            WithFont(AppFonts.geneva ?? AppFonts.charcoal) {
                TextWrapped("AppleTalk, AFP file sharing, printing, remote control, retro web proxy & peer sharing.")
                Spacing()
                Caption("MIT License", wrapped: true)
            }

            Spacing()
            Separator()
            Spacing()

            DialogButtonBar(trailing: [
                DialogButton("OK", minWidth: 80, isDefault: true) { [self] in
                    dismiss()
                }
            ])
        }
    }

    private func dismiss() {
        appState.showAbout = false
        if case .about = appState._focusedWindow {
            appState._focusedWindow = nil
        }
    }
}
