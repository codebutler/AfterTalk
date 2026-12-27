// UpdateDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 8/9 Platinum "Software Update" dialog for non-Sparkle channels
// (Linux APT, Arch AUR, AppImage, source builds, and macOS dev builds where
// Sparkle EdDSA keys are not yet configured).
//
// Follows AfterTalk's Platinum HIG rules strictly:
// - Classic Mac icons + crisp black Charcoal/Geneva text on beveled Platinum chrome
// - Beveled white document well for release notes (`UI.platinumDocumentBgColor`)
// - Zero-layout-shift fixed-width `"Copy Command"` → `"Copied!"` confirmation swap
// - Standard `DialogButtonBar` bottom action bar

import Foundation
import AfterTalkClient
import SwiftImGui
import CImGui

#if !AFTERTALK_MAC_APP_STORE
@MainActor
struct UpdateDialog: Screen {
    let appState: AppState

    private let windowWidth: Float = 476

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    private var service: UpdateService { appState.updateService }

    @UIBuilder var body: Void {
        let openBinding = Binding<Bool>(
            get: { appState.showUpdateDialog },
            set: { newValue in
                appState.showUpdateDialog = newValue
                if !newValue, case .updateDialog = appState._focusedWindow {
                    appState._focusedWindow = nil
                }
            }
        )

        Window(
            "Software Update\(AfterTalkWindowID.updateDialog)",
            open: openBinding,
            size: ImVec2(windowWidth, 0),
            sizeCondition: .always,
            flags: windowFlags
        ) { [self] in
            OnWindowFocused { [self] in
                appState._focusedWindow = .updateDialog
            }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                dismiss()
            }

            let availW = max(320, UI.contentRegionAvail.x)

            renderHeader(availW: availW)
            Spacing()

            switch service.status {
            case .idle:
                Caption("Click Check Again to check GitHub Releases for a newer version of AfterTalk.", wrapped: true)

            case .checking:
                ProgressBar(fraction: -1.0, size: ImVec2(availW, 14))
                Spacing()
                Caption("Contacting GitHub Releases…", wrapped: true)

            case .updateAvailable(let result):
                renderVersionComparison(result: result, availW: availW)
                renderReleaseNotes(manifest: result.manifest, availW: availW)
                renderUpgradeInstructions(result.instructions, availW: availW)

            case .unknownCurrentVersion(let result):
                renderVersionComparison(result: result, availW: availW)
                renderReleaseNotes(manifest: result.manifest, availW: availW)
                renderUpgradeInstructions(result.instructions, availW: availW)

            case .upToDate(let result):
                renderVersionComparison(result: result, availW: availW)

            case .skipped(let reason):
                Caption(reason, wrapped: true)

            case .failed(let message):
                Text(message)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            Spacing()
            Separator()
            Spacing()

            renderButtonBar()
        }
    }

    // MARK: - Header

    @UIBuilder private func renderHeader(availW: Float) -> Void {
        let icons = SystemIconTextures.shared
        let iconSize: Float = 40
        let isError: Bool = {
            if case .failed = service.status { return true }
            return false
        }()
        let iconTex = (isError && icons.stop32 != ImTextureID_Invalid)
            ? icons.stop32
            : icons.aftertalk128(dark: UI.isDarkMode)

        Image(textureID: iconTex, size: ImVec2(iconSize, iconSize))
        SameLine(spacing: 12)
        Group { [self] in
            Text(headerTitle)
            Caption(headerSubtitle, wrapped: true)
        }
        _ = availW
    }

    private var headerTitle: String {
        switch service.status {
        case .idle:
            return "Software Update"
        case .checking:
            return "Checking for Updates…"
        case .updateAvailable(let result):
            return "AfterTalk \(result.latestVersion) Is Available"
        case .upToDate:
            return "AfterTalk Is Up to Date"
        case .unknownCurrentVersion(let result):
            return "Latest Release: AfterTalk \(result.latestVersion)"
        case .skipped:
            return "Update Check Skipped"
        case .failed:
            return "Couldn't Check for Updates"
        }
    }

    private var headerSubtitle: String {
        switch service.status {
        case .idle:
            return "Installed: \(service.currentVersion.displayString) · \(service.detection.channel.displayName)"
        case .checking:
            return "Checking \(service.detection.channel.displayName) release manifest…"
        case .updateAvailable(let result):
            return "You currently have \(result.current.displayString). A newer version is ready to install."
        case .upToDate(let result):
            return "You are running the latest version (\(result.current.displayString))."
        case .unknownCurrentVersion(let result):
            return "This binary is a development build; the latest stable release is \(result.latestVersion)."
        case .skipped:
            return "Installed: \(service.currentVersion.displayString) · \(service.detection.channel.displayName)"
        case .failed:
            return "You can try again or open GitHub Releases directly in your browser."
        }
    }

    // MARK: - Version Summary & Release Notes

    @UIBuilder private func renderVersionComparison(result: UpdateCheckResult, availW: Float) -> Void {
        Separator()
        Spacing()
        GenevaScope {
            Text("Installed Version:")
            SameLine(offsetFromStartX: 118)
            Text(result.current.displayString)

            Text("Latest Release:")
            SameLine(offsetFromStartX: 118)
            Text("\(result.latestVersion) (\(result.manifest.tag))")

            Text("Install Channel:")
            SameLine(offsetFromStartX: 118)
            Text(result.detection.channel.displayName)
        }
        _ = availW
    }

    @UIBuilder private func renderReleaseNotes(manifest: UpdateManifest, availW: Float) -> Void {
        let notes = manifest.conciseReleaseNotes(maxLines: 14)
        if !notes.isEmpty {
            Spacing()
            Text("What's New:")
            Spacing()
            Child(
                "##update_release_notes",
                size: ImVec2(availW, 118),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) {
                GenevaScope {
                    TextWrapped(notes)
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
        }
    }

    // MARK: - Channel Upgrade Instructions

    @UIBuilder private func renderUpgradeInstructions(_ instructions: UpgradeInstructions, availW: Float) -> Void {
        Spacing()
        PlatinumGroupBox(instructions.headline, width: availW) { [self] in
            Caption(instructions.detail, wrapped: true)

            if let primary = instructions.primaryCommand {
                Spacing()
                let boxInnerW = max(240, availW - 26)
                let copyBtnW: Float = 114
                let inputW = max(120, boxInnerW - copyBtnW - 8)
                let readOnlyBinding = Binding<String>(
                    get: { primary },
                    set: { _ in }
                )
                SetNextItemWidth(inputW)
                InputText(
                    "##update_command",
                    text: readOnlyBinding,
                    bufferSize: max(256, primary.utf8.count + 32),
                    flags: ImGuiInputTextFlags(ImGuiInputTextFlags_ReadOnly.rawValue)
                )
                SameLine(spacing: 8)
                // Fixed-width zero-layout-shift confirmation label (exact SettingsMCPTab pattern).
                let copyLabel = service.commandCopied ? "Copied!###copy_update_cmd" : "Copy Command###copy_update_cmd"
                Button(copyLabel, size: ImVec2(copyBtnW, 0)) { [self] in
                    service.copyPrimaryCommand()
                }

                if instructions.commands.count > 1 {
                    Spacing()
                    Caption("Or: \(instructions.commands[1])", wrapped: true)
                }
            }
        }
    }

    // MARK: - Bottom Action Bar

    @UIBuilder private func renderButtonBar() -> Void {
        let isChecking: Bool = {
            if case .checking = service.status { return true }
            return false
        }()
        let hasDownload = service.status.result?.instructions.downloadURL != nil

        var trailingButtons: [DialogButton] = []
        if hasDownload {
            trailingButtons.append(DialogButton("Download...", minWidth: 94) { [self] in
                service.openDownloadURL()
            })
        }
        trailingButtons.append(DialogButton("Open Releases...", minWidth: 122) { [self] in
            service.openReleasesPage()
        })
        trailingButtons.append(DialogButton("OK", minWidth: 76, isDefault: true) { [self] in
            dismiss()
        })

        DialogButtonBar(
            leading: [
                DialogButton("Check Again", minWidth: 96, enabled: !isChecking) { [self] in
                    service.recheckInDialog()
                }
            ],
            trailing: trailingButtons
        )
    }

    private func dismiss() {
        appState.showUpdateDialog = false
        if case .updateDialog = appState._focusedWindow {
            appState._focusedWindow = nil
        }
    }
}
#endif
