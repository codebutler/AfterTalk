// SettingsScreen.swift
// AfterTalkGUI
//
// Unified AfterTalk Settings window (Cmd+,) with authentic Mac OS 9 Platinum CDEF 8 tabs:
// - AppleTalk: automatic multi-interface discovery, live interface status with inline Helper setup,
//              and Advanced options (Network Access routing, Local Node with validation).
// - Finder:    AfterTalk File System (FSKit) extension and AfterTalk Helper status (auto-refreshed
//              on app activation when returning from System Settings).
// - Appearance: Classic Mac OS 9 Platinum color variation picker with live color swatches.

import SwiftImGui
import CImGui

@MainActor
struct SettingsScreen: Screen {
    let appState: AppState

    private var fskit: FSKitMountService { appState.fskitService }

    // Outer 488pt -> usable content width = 488 - 29 = 459pt
    private let panelWidth: Float = 488
    private let contentWidth: Float = 459
    // Inside PlatinumTabView (panePadX = 12 each side): 459 - 24 = 435pt
    private let tabInnerWidth: Float = 435

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        SetNextWindowSize(ImVec2(panelWidth, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))

        Window("Settings\(AfterTalkWindowID.settings)", open: appState.$showSettings, flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .settings }

            let tabBinding = Binding<Int32>(
                get: { appState.selectedSettingsTab },
                set: { newValue in
                    appState.selectedSettingsTab = newValue
                    if newValue == 0 && appState.availableInterfaces.isEmpty {
                        appState.refreshInterfaces()
                    } else if newValue == 1 {
                        appState.fskitService.refreshAll()
                    }
                }
            )

            PlatinumTabView(
                "##aftertalk_settings_tabs",
                tabs: ["AppleTalk", "Finder", "Appearance"],
                selection: tabBinding,
                width: contentWidth
            ) { [self] in
                switch appState.selectedSettingsTab {
                case 0:
                    renderAppleTalkTab()
                case 1:
                    renderFinderTab()
                default:
                    renderAppearanceTab()
                }
            }
            Spacing()
        }
    }

    // MARK: - Tab 0: AppleTalk

    @UIBuilder private func renderAppleTalkTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Connect via:", "Network Access:", "Local Node:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)
        let isAutomaticScope = (appState.browseScope == .automatic)

        PlatinumGroupBox("Setup", width: tabInnerWidth) { [self] in
            Text("Connect via:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            let scopePreview: String = {
                switch appState.browseScope {
                case .automatic:
                    return "Automatic (All Active)"
                case .interface(let bsd):
                    return NetworkInterfaceDisplay.label(for: bsd)
                }
            }()
            SetNextItemWidth(fieldWidth)
            Combo("##at_panel_scope", previewValue: scopePreview) { [self] in
                Selectable("Automatic (All Active)", selected: .constant(isAutomaticScope)) {
                    appState.setBrowseScope(.automatic)
                }
                if !appState.interfaceItems.isEmpty {
                    Separator()
                    ForEachIndex(appState.interfaceItems.indices) { i in
                        let item = appState.interfaceItems[i]
                        let sel = (appState.browseScope == .interface(item.bsdName))
                        Selectable(item.label, selected: .constant(sel)) {
                            appState.setBrowseScope(.interface(item.bsdName))
                        }
                    }
                }
            }

            let statuses = appState.nbpBrowser.interfaceStatuses
            if !statuses.isEmpty {
                Spacing()
                GenevaScope {
                    let statusLabels = statuses.map { "\(NetworkInterfaceDisplay.label(for: $0.interface)):" }
                    let statusColX = max(labelColX, PlatinumForm.labelColumnX(labels: statusLabels, startX: 0, gap: 10))
                    ForEachIndex(statuses.indices) { i in
                        let st = statuses[i]
                        let ifaceLabel = NetworkInterfaceDisplay.label(for: st.interface)
                        let detail: String = {
                            switch st.state {
                            case .browsing:
                                return st.serverCount > 0
                                    ? "Browsing (\(PlatinumForm.plural(st.serverCount, "server")))"
                                    : "Browsing"
                            case .starting:
                                return "Starting..."
                            case .needsHelper:
                                return "Needs AfterTalk Helper"
                            case .failed(let msg):
                                return PlatinumForm.friendlyError(msg)
                            }
                        }()
                        Text("\(ifaceLabel):")
                        SameLine(offsetFromStartX: statusColX)
                        if st.state == .needsHelper {
                            Text(detail).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.55, 0.25, 0.05, 1.0))
                        } else {
                            Text(detail)
                        }
                    }
                }

                // Inline Helper action directly where needed (no cross-tab jump button)
                if statuses.contains(where: { $0.state == .needsHelper }) {
                    Spacing()
                    if fskit.helperStatus == .notRegistered {
                        let btnW: Float = 132
                        Dummy(size: ImVec2(0, 0))
                        SameLine(offsetFromStartX: boxInnerWidth - btnW)
                        Button("Enable Helper", size: ImVec2(btnW, 0)) { [self] in
                            fskit.registerHelperDaemon()
                        }
                    } else if fskit.helperStatus == .requiresApproval {
                        let btnW: Float = 164
                        Dummy(size: ImVec2(0, 0))
                        SameLine(offsetFromStartX: boxInnerWidth - btnW)
                        Button("Open System Settings...", size: ImVec2(btnW, 0)) { [self] in
                            fskit.openSystemExtensionSettings()
                        }
                    }
                }
            }
        }

        Spacing()

        PlatinumGroupBox("Advanced", width: tabInnerWidth) { [self] in
            let accessBinding = Binding<Int32>(
                get: { appState.networkAccessMode },
                set: { newValue in
                    appState.setNetworkAccessMode(newValue)
                }
            )
            Text("Network Access:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            Combo(
                "##at_panel_access",
                currentItem: accessBinding,
                items: NetworkAccessMode.allCases.map(\.label)
            )
            .itemWidth(fieldWidth)

            Spacing()
            Caption(accessModeDescription, wrapped: true)
            Spacing()

            let localNodeBinding = Binding<String>(
                get: { appState.globalLocalNode },
                set: { newValue in
                    let digitsOnly = String(newValue.filter(\.isNumber).prefix(3))
                    appState.globalLocalNode = digitsOnly
                    if appState.isGlobalLocalNodeValid {
                        appState.persistAppleTalkPreferences()
                    }
                }
            )
            Text("Local Node:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            SetNextItemWidth(72)
            InputText("##at_panel_node", text: localNodeBinding)
            SameLine(spacing: 8)
            if appState.isGlobalLocalNodeValid {
                Caption("1–254 (default 1)").alignTextToFramePadding()
            } else {
                Text("Enter 1–254")
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
                    .alignTextToFramePadding()
            }
        }
    }

    // MARK: - Tab 1: Finder

    @UIBuilder private func renderFinderTab() -> Void {
        let boxInnerWidth = tabInnerWidth - 20

        PlatinumGroupBox("AfterTalk File System", width: tabInnerWidth) { [self] in
            Image(textureID: SystemIconTextures.shared.finder32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Status: \(extensionStatusCopy)")
                Caption("Allows AFP volumes to mount natively in macOS Finder.", wrapped: true)
                if let hint = extensionGuidanceCopy {
                    Caption(hint, wrapped: true)
                }
            }

            if fskit.extensionStatus == .disabled {
                Spacing()
                let settingsW: Float = 164
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - settingsW)
                Button("Open System Settings...", size: ImVec2(settingsW, 0)) { [self] in
                    fskit.openSystemExtensionSettings()
                }
            }
        }

        Spacing()

        PlatinumGroupBox("AfterTalk Helper", width: tabInnerWidth) { [self] in
            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Status: \(helperStatusCopy)")
                Caption("Provides background network access for Finder mounts and EtherTalk.", wrapped: true)
                if let hint = helperGuidanceCopy {
                    Caption(hint, wrapped: true)
                }
            }

            if fskit.helperStatus == .notRegistered {
                Spacing()
                let actionW: Float = 132
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionW)
                Button("Enable Helper", size: ImVec2(actionW, 0)) { [self] in
                    fskit.registerHelperDaemon()
                }
            } else if fskit.helperStatus == .requiresApproval {
                Spacing()
                let actionW: Float = 164
                Dummy(size: ImVec2(0, 0))
                SameLine(offsetFromStartX: boxInnerWidth - actionW)
                Button("Open System Settings...", size: ImVec2(actionW, 0)) { [self] in
                    fskit.openSystemExtensionSettings()
                }
            }
        }
    }

    // MARK: - Tab 2: Appearance

    @UIBuilder private func renderAppearanceTab() -> Void {
        let schemeBinding = Binding<Int32>(
            get: { Int32(appState.currentSchemeIndex) },
            set: { newValue in
                let idx = Int(newValue)
                if idx >= 0 && idx < platinumSchemes.count {
                    appState.selectScheme(idx)
                }
            }
        )

        PlatinumGroupBox("Platinum Variation", width: tabInnerWidth) {
            Caption("Choose the Classic Mac OS 9 highlight and accent color scheme:", wrapped: true)
            Spacing()
            let boxInnerWidth = tabInnerWidth - 20
            Child(
                "##settings_schemes_list",
                size: ImVec2(boxInnerWidth, 210),
                childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
            ) {
                ListFontScope {
                    SelectableList(count: platinumSchemes.count, selection: schemeBinding) { i in
                        let scheme = platinumSchemes[i]
                        let cursor = UI.cursorScreenPos
                        let swatchSize: Float = 12
                        let sy = (cursor.y + 2).rounded()
                        let sx = (cursor.x + 2).rounded()
                        DrawList(.window) { dl in
                            let fillCol = IM_COL32(scheme.c0.0, scheme.c0.1, scheme.c0.2, 255)
                            let accentCol = IM_COL32(scheme.c4.0, scheme.c4.1, scheme.c4.2, 255)
                            let borderCol = IM_COL32(0x00, 0x00, 0x00, 255)
                            dl.pointee.AddRectFilled(
                                ImVec2(sx, sy),
                                ImVec2(sx + swatchSize, sy + swatchSize),
                                fillCol, 0, 0
                            )
                            dl.pointee.AddRectFilled(
                                ImVec2(sx + swatchSize * 0.5, sy),
                                ImVec2(sx + swatchSize, sy + swatchSize),
                                accentCol, 0, 0
                            )
                            dl.pointee.AddRect(
                                ImVec2(sx, sy),
                                ImVec2(sx + swatchSize, sy + swatchSize),
                                borderCol, 0, 0, 1.0
                            )
                        }
                        Dummy(size: ImVec2(swatchSize + 4, swatchSize))
                        SameLine(spacing: 6)
                        Text(scheme.name)
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        }
    }

    // MARK: - Copy Helpers

    private var accessModeDescription: String {
        switch NetworkAccessMode(rawValue: appState.networkAccessMode) ?? .automatic {
        case .automatic:
            return "Automatically routes physical Ethernet through AfterTalk Helper and virtual interfaces directly."
        case .direct:
            return "Connects directly without routing through AfterTalk Helper."
        case .helper:
            return "Routes all AppleTalk and TCP/IP traffic through AfterTalk Helper."
        }
    }

    private var extensionStatusCopy: String {
        switch fskit.extensionStatus {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .disabled: return "Disabled"
        case .notInstalled: return "Not Installed"
        case .unavailable: return "Requires macOS 15.4+"
        case .error: return "Unavailable"
        }
    }

    private var extensionGuidanceCopy: String? {
        switch fskit.extensionStatus {
        case .disabled:
            return "Enable AfterTalk in System Settings → Login Items & Extensions."
        case .notInstalled:
            return fskit.isRunningFromApplications
                ? "Reopen AfterTalk from /Applications to finish registering the Finder extension."
                : "Move AfterTalk.app into /Applications to register the Finder extension."
        case .unavailable:
            return "Native Finder mounting requires macOS 15.4 or later."
        case .error(let msg):
            return PlatinumForm.friendlyError(msg)
        case .checking, .enabled:
            return nil
        }
    }

    private var helperStatusCopy: String {
        switch fskit.helperStatus {
        case .checking: return "Checking..."
        case .enabled: return "Enabled"
        case .requiresApproval: return "Approval Required"
        case .notRegistered: return "Disabled"
        case .notFound: return "Not Installed"
        case .error: return "Unavailable"
        }
    }

    private var helperGuidanceCopy: String? {
        switch fskit.helperStatus {
        case .requiresApproval:
            return "Approve AfterTalk Helper in System Settings → Login Items & Extensions."
        case .notRegistered:
            return "Click Enable Helper to register the background service."
        case .notFound:
            return fskit.isRunningFromApplications
                ? "The helper service is missing from this build."
                : "Move AfterTalk.app into /Applications to enable the helper service."
        case .error(let msg):
            return PlatinumForm.friendlyError(msg)
        case .checking, .enabled:
            return nil
        }
    }
}
