// SettingsAppearanceTab.swift
// AfterTalkGUI
//
// Settings Tab 9: Application (General startup / login item preferences +
// Appearance Light / Dark Platinum mode and Classic Mac OS 9 Platinum color
// variation picker with unified System accent color support on macOS and Linux).

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension AppState {
    func refreshLoginItemState() {
        loginItemState = PlatformBridge.loginItemState()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        loginItemError = ""
        do {
            loginItemState = try PlatformBridge.setLaunchAtLogin(enabled)
        } catch {
            loginItemState = PlatformBridge.loginItemState()
            loginItemError = PlatinumForm.friendlyError(error.localizedDescription)
        }
    }

    // Startup preferences persisted directly on AppState
    // (`setOpenMainWindowOnLaunch`, `setMainWindowCompact`).
}

extension SettingsScreen {
    // MARK: - Pane 9: Application

    @UIBuilder func renderAppearanceHeader(width: Float) -> Void {
        let activeMode = appState.appearance.effectiveMode
        let schemeName: String = {
            if appState.appearance.usesSystemAccent {
                return appState.appearance.systemAccentScheme.name
            }
            let idx = min(max(0, appState.appearance.schemeIndex), platinumSchemes.count - 1)
            return platinumSchemes[idx].name
        }()
        let loginPart = appState.loginItemState == .enabled ? ", Launch at Login" : ""

        renderPaneHeader(
            id: "application",
            icon: SystemIconTextures.shared.controls32,
            title: "Application",
            subtitle: "\(activeMode.label) Platinum, \(schemeName)\(loginPart)",
            width: width
        )
    }

    @UIBuilder func renderAppearanceBody(width: Float) -> Void {
        let tabInnerWidth = max(320, width - 24)

        PlatinumTabView(
            "##settings_application_tabs",
            tabs: ["General", "Appearance"],
            selection: appState.$selectedApplicationSettingsTab,
            width: width,
            height: -2
        ) { [self] in
            switch appState.selectedApplicationSettingsTab {
            case 0:
                renderApplicationGeneralTab(innerWidth: tabInnerWidth)
            default:
                renderApplicationAppearanceTab(innerWidth: tabInnerWidth)
            }
        }
    }

    // MARK: - Tab 0: General (Startup & Setup Assistant)

    @UIBuilder private func renderApplicationGeneralTab(innerWidth: Float) -> Void {
        let loginState = appState.loginItemState
        let loginAvailable: Bool = {
            if case .unavailable = loginState { return false }
            return true
        }()
        let launchAtLoginBinding = Binding<Bool>(
            get: { appState.loginItemState.isEnabled },
            set: { newValue in
                guard newValue != appState.loginItemState.isEnabled else { return }
                appState.setLaunchAtLogin(newValue)
            }
        )
        let openMainWindowBinding = Binding<Bool>(
            get: { appState.openMainWindowOnLaunch },
            set: { newValue in
                guard newValue != appState.openMainWindowOnLaunch else { return }
                appState.setOpenMainWindowOnLaunch(newValue)
            }
        )
        let compactModeBinding = Binding<Bool>(
            get: { appState.isMainWindowCompact },
            set: { newValue in
                guard newValue != appState.isMainWindowCompact else { return }
                appState.setMainWindowCompact(newValue)
            }
        )
        let telemetryBinding = Binding<Bool>(
            get: { appState.telemetryEnabled },
            set: { newValue in
                guard newValue != appState.telemetryEnabled else { return }
                appState.setTelemetryEnabled(newValue)
            }
        )
        let crashReportingBinding = Binding<Bool>(
            get: { appState.crashReportingEnabled },
            set: { newValue in
                guard newValue != appState.crashReportingEnabled else { return }
                appState.setCrashReportingEnabled(newValue)
            }
        )

        PlatinumGroupBox("Startup", width: innerWidth) { [self] in
            BeginDisabled(!loginAvailable) {
                Checkbox("Launch AfterTalk automatically at login", value: launchAtLoginBinding)
            }

            switch loginState {
            case .enabled:
                Caption("AfterTalk will open automatically when you sign in, restoring any running services.", wrapped: true)
            case .disabled:
                Caption("Automatically starts AfterTalk when you log in so background services stay available.", wrapped: true)
            case .requiresApproval:
                Caption("Approval required in System Settings > General > Login Items.", wrapped: true)
                if appState.mountLabels.supportsHelperDaemon && PlatformBridge.supportsPrivilegedHelper {
                    Spacing()
                    Button("Open System Settings...", size: ImVec2(164, 0)) { [self] in
                        fskit.openSystemExtensionSettings()
                    }
                }
            case .unavailable(let reason):
                Caption(reason, wrapped: true)
            }

            if !appState.loginItemError.isEmpty {
                Spacing()
                ErrorText(appState.loginItemError)
            }

            Spacing()
            Checkbox("Open AfterTalk window on launch", value: openMainWindowBinding)
            Checkbox("Start in compact toolbar mode", value: compactModeBinding)
        }

        Spacing()

        PlatinumGroupBox("Privacy", width: innerWidth) {
            Checkbox("Send anonymous telemetry", value: telemetryBinding)
            Caption("Sends anonymous usage telemetry (such as app launches, version, OS, and CPU architecture) to TelemetryDeck. No personal data or IP addresses are stored.", wrapped: true)
            Spacing()
            Checkbox("Send anonymous crash reports", value: crashReportingBinding)
            Caption("Sends anonymized crash reports (OS version, app version, CPU architecture, and scrubbed stack traces) when AfterTalk crashes. Paths, IP addresses, server names, and personal data are removed before sending.", wrapped: true)
        }

        #if !AFTERTALK_MAC_APP_STORE
        if appState.updateService.showsUpdateUI {
            let updatesSupported = PlatformBridge.supportsSoftwareUpdates
            let automaticUpdatesBinding = Binding<Bool>(
                get: { updatesSupported && appState.updateService.automaticChecksEnabled },
                set: { newValue in
                    guard updatesSupported, newValue != appState.updateService.automaticChecksEnabled else { return }
                    appState.updateService.setAutomaticChecksEnabled(newValue)
                }
            )

            Spacing()

            PlatinumGroupBox("Software Update", width: innerWidth) { [self] in
                let boxInnerW = max(240, innerWidth - 22)
                let checkNowW: Float = 112
                BeginDisabled(!updatesSupported) { [self] in
                    Checkbox("Check for updates automatically", value: automaticUpdatesBinding)
                    SameLine(offsetFromStartX: boxInnerW - checkNowW)
                    Button("Check Now...", size: ImVec2(checkNowW, 0)) { [self] in
                        appState.checkForUpdates()
                    }
                }
                if updatesSupported {
                    Caption(appState.updateService.channelCaption, wrapped: true)
                } else {
                    Caption("Not available in the browser demo.", wrapped: true)
                }
            }
        }
        #endif

        Spacing()

        PlatinumGroupBox("Setup Assistant", width: innerWidth) { [self] in
            Caption(PlatformBridge.isBrowserHosted
                    ? "Re-run the guided First-Time Setup Assistant to configure sharing services, virtual printers, Peers, and MCP."
                    : "Re-run the guided First-Time Setup Assistant to configure system integration, sharing services, virtual printers, Peers, and MCP.", wrapped: true)
            Spacing()
            let buttonWidth: Float = 168
            SetCursorPosX(UI.cursorPos.x + max(0, innerWidth - 22 - buttonWidth))
            Button("Open Setup Assistant...", size: ImVec2(buttonWidth, 0)) { [self] in
                appState.openSetupWizard()
            }
        }
    }

    // MARK: - Tab 1: Appearance (Light/Dark Mode & Classic Platinum Variation)

    @UIBuilder private func renderApplicationAppearanceTab(innerWidth: Float) -> Void {
        let isLinuxUI = appState.mountUIPlatform == .linux
        let activeMode = appState.appearance.effectiveMode
        let appearanceBinding = Binding<Int32>(
            get: { activeMode.rawValue },
            set: { newValue in
                guard newValue != appState.appearance.effectiveMode.rawValue,
                      let mode = AppearanceMode(rawValue: newValue) else { return }
                appState.appearance.selectMode(mode)
            }
        )

        PlatinumGroupBox("Theme", width: innerWidth) {
            ForEachIndex(AppearanceMode.allCases.indices) { i in
                if i > 0 {
                    SameLine(spacing: 18)
                }
                let mode = AppearanceMode.allCases[i]
                RadioButtonInt(mode.label, value: appearanceBinding, buttonValue: mode.rawValue)
            }
            Spacing()
            Caption(activeMode.caption, wrapped: true)
        }

        Spacing()

        PlatinumGroupBox("Toolbar", width: innerWidth) { [self] in
            Button("Customize Toolbar...", size: ImVec2(148, 0)) { [self] in
                appState.openCustomizeToolbarDialog()
            }
        }

        Spacing()

        // Row 0 = System accent color (macOS accent / Omarchy or GNOME accent on Linux);
        // row 1 = divider; rows 2... = the 21 Classic Mac OS 9 schemes.
        let totalSchemeRows = platinumSchemes.count + 2
        let selectedSchemeRow: Int32 = appState.appearance.usesSystemAccent
            ? 0
            : Int32(appState.appearance.schemeIndex + 2)
        let schemeBinding = Binding<Int32>(
            get: { selectedSchemeRow },
            set: { newValue in
                let row = Int(newValue)
                if row == 0 {
                    if !appState.appearance.usesSystemAccent {
                        appState.appearance.selectSystemAccentScheme()
                    }
                } else if row >= 2 {
                    let idx = row - 2
                    if idx < platinumSchemes.count {
                        if appState.appearance.usesSystemAccent || appState.appearance.schemeIndex != idx {
                            appState.appearance.selectScheme(idx)
                        }
                    }
                }
            }
        )

        PlatinumGroupBox("Platinum Variation", width: innerWidth, height: max(180, LayoutBounds.availableHeight())) {
            Caption("Choose the Classic Mac OS 9 highlight and accent color scheme:", wrapped: true)
            Spacing()
            let boxInnerWidth = innerWidth - 20
            BottomDockedLayout(
                "##settings_schemes_box",
                spacing: 8,
                minContentHeight: 140,
                anchorFooterToBottom: false
            ) { listHeight in
                PlainList(
                    "##settings_schemes_list",
                    count: totalSchemeRows,
                    selection: schemeBinding,
                    size: ImVec2(boxInnerWidth, listHeight)
                ) { i in
                    let scheme = (i == 0) ? appState.appearance.systemAccentScheme : platinumSchemes[i - 2]
                    platinumSwatch(c0: scheme.c0, c4: scheme.c4)
                    Text(scheme.name)
                }
                .rowIsDivider { $0 == 1 }
                .typeAheadLabels { i in
                    guard i != 1 else { return nil }
                    return (i == 0) ? appState.appearance.systemAccentScheme.name : platinumSchemes[i - 2].name
                }
            } footer: {
                if isLinuxUI {
                    Caption(appState.appearance.omarchyThemeAccent.map {
                        "System accent (Omarchy): \($0.summaryDescription)"
                    } ?? "The system accent follows your Omarchy theme or desktop accent color.", wrapped: true)
                }
            }
        }
    }

    /// A classic 12×12 bordered two-tone Appearance Manager color swatch (`c0` | `c4`).
    private func platinumSwatch(c0: (UInt8, UInt8, UInt8), c4: (UInt8, UInt8, UInt8)) -> PlainListIcon {
        let border = UI.platinumSwatchBorderU32
        return PlainListIcon { dl, topLeft in
            let a = ImVec2(topLeft.x + 2, topLeft.y + 2)
            let b = ImVec2(a.x + 12, a.y + 12)
            dl.pointee.AddRectFilled(a, b, IM_COL32(c0.0, c0.1, c0.2, 255), 0, 0)
            dl.pointee.AddRectFilled(ImVec2(a.x + 6, a.y), b, IM_COL32(c4.0, c4.1, c4.2, 255), 0, 0)
            dl.pointee.AddRect(a, b, border, 0.0, Float(1.0), ImDrawFlags(0))
        }
    }
}
