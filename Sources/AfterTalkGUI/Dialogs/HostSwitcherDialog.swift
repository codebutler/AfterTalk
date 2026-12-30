// HostSwitcherDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 8/9 Platinum Host Switcher & Remote Pairing dialog
// (`AfterTalk -> Switch Host...`, Setup Assistant remote-host step, and
// Browser Admin `/admin/` entrypoint inside `AfterTalkGUI.wasm`):
// - Shared 3-line wrapping CDEF 17 recessed `InputTextMultiline`
//   (`RemoteAdminKeyInputPanel`) for self-contained `aftadmin1...` or
//   `aftertalk://admin/...` links
// - Native-only collapsed-by-default Classic Mac CDEF 4 `DisclosureTriangle`
//   (`Direct LAN Connection (Advanced)`) showing only `WebSocket URL:` with
//   automatic Trust-On-First-Use (TOFU) certificate pinning (completely hidden
//   in Browser `/admin/`, which is pure P2P WebRTC)
// - Compact Saved Hosts table (`This Mac (Local)` + paired remote daemons)

import Foundation
import SwiftImGui
import CImGui
import AfterTalkDaemon

/// Reusable Classic Mac OS 8/9 Platinum single-box 3-line wrapping pairing panel
/// shared between `HostSwitcherDialog`, `SetupWizardScreen`, and Browser `/admin/`.
@MainActor
struct RemoteAdminKeyInputPanel: Screen {
    let appState: AppState
    let width: Float
    let idPrefix: String
    let showConnectButton: Bool
    let onConnected: (() -> Void)?

    init(
        appState: AppState,
        width: Float,
        idPrefix: String = "hs",
        showConnectButton: Bool = true,
        onConnected: (() -> Void)? = nil
    ) {
        self.appState = appState
        self.width = width
        self.idPrefix = idPrefix
        self.showConnectButton = showConnectButton
        self.onConnected = onConnected
    }

    @UIBuilder var body: Void {
        let multilineHeight: Float = 58
        let keyEmpty = appState.hostSwitcherKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let allowDirectLAN = !PlatformBridge.isBrowserHosted

        GenevaScope {
            Text("Run ")
            SameLine(spacing: 0)
            WithFont(AppFonts.monospace ?? AppFonts.geneva) {
                Text("aft daemon invite")
            }
            SameLine(spacing: 0)
            Text(" on your remote host and paste the key below.")
        }
        Spacing()
        Text("Admin Key or Link:").alignTextToFramePadding()

        // 3-line tall wrapping paste well so ~150-char aftadmin1.../aftertalk://admin/... keys wrap cleanly
        let boxOrigin = UI.cursorScreenPos
        InputTextMultiline(
            "##\(idPrefix)_admin_key",
            text: appState.$hostSwitcherKeyDraft,
            bufferSize: 1024,
            size: ImVec2(width, multilineHeight),
            flags: ImGuiInputTextFlags(ImGuiInputTextFlags_WordWrap.rawValue)
        )

        // Subtle Platinum placeholder text inside the 3-line well when empty
        if appState.hostSwitcherKeyDraft.isEmpty {
            let hintText = "aftadmin1... or aftertalk://admin/..."
            let dark = UI.isDarkMode
            let hintCol: ImU32 = dark ? IM_COL32(0x88, 0x88, 0x98, 255) : IM_COL32(0x88, 0x88, 0x88, 255)
            DrawList(.window) { dl in
                hintText.withCString { cstr in
                    dl.pointee.AddText(
                        AppFonts.geneva,
                        12.0,
                        ImVec2((boxOrigin.x + 7).rounded(), (boxOrigin.y + 5).rounded()),
                        hintCol,
                        cstr,
                        nil,
                        0,
                        nil
                    )
                }
            }
        }

        Spacing()

        // Row directly beneath the 3-line box:
        // - Native desktop: left = collapsed Direct LAN disclosure, right = Connect button
        // - Browser `/admin/`: pure P2P WebRTC — right-aligned Connect button only
        let rowOrigin = UI.cursorPos
        let connectBtnW: Float = 96
        if allowDirectLAN {
            SetCursorPos(ImVec2(rowOrigin.x, rowOrigin.y + 3))
            DisclosureTriangle("\(idPrefix)_adv_lan_tri", isOpen: appState.hostSwitcherShowAdvancedLAN, size: 14) { [self] in
                appState.hostSwitcherShowAdvancedLAN.toggle()
            }
            SameLine(spacing: 6)
            TapArea("##\(idPrefix)_adv_lan_lbl", size: ImVec2(220, 16)) {
                Caption("Direct LAN Connection (Advanced)")
            }
            .onTap { [self] in
                appState.hostSwitcherShowAdvancedLAN.toggle()
            }
        }

        if showConnectButton {
            SetCursorPos(ImVec2(rowOrigin.x + width - connectBtnW, rowOrigin.y))
            BeginDisabled(keyEmpty) {
                Button("Connect##\(idPrefix)_connect", size: ImVec2(connectBtnW, 0)) { [self] in
                    if appState.connectWithAdminKey(appState.hostSwitcherKeyDraft) {
                        onConnected?()
                    }
                }
            }
        }

        // Hidden-by-default native-only direct LAN WebSocket URL input (TLS uses TOFU certificate verification)
        if allowDirectLAN && appState.hostSwitcherShowAdvancedLAN {
            Spacing()
            let indentX = rowOrigin.x + 14
            let rightEdge = rowOrigin.x + width
            SetCursorPosX(indentX)
            Caption("Connect directly over your local network. Paste an Admin Key above for first-time pairing.", wrapped: true)
            Spacing()
            let lanLabelX = PlatinumForm.labelColumnX(
                labels: ["WebSocket URL:"],
                startX: indentX,
                gap: 8
            )
            let lanBtnW: Float = showConnectButton ? 96 : 0
            let urlFieldW = showConnectButton
                ? max(140, (rightEdge - lanLabelX) - lanBtnW - 8)
                : max(140, rightEdge - lanLabelX)

            SetCursorPosX(indentX)
            Text("WebSocket URL:").alignTextToFramePadding()
            SameLine()
            SetCursorPosX(lanLabelX)
            SetNextItemWidth(urlFieldW)
            InputTextWithHint(
                "##\(idPrefix)_lan_url",
                hint: "wss://192.168.1.50:8749/ws",
                text: appState.$hostSwitcherLANURLDraft
            )
            if showConnectButton {
                SameLine()
                SetCursorPosX(rightEdge - lanBtnW)
                BeginDisabled(appState.hostSwitcherLANURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    Button("Connect##\(idPrefix)_connect_lan", size: ImVec2(lanBtnW, 0)) { [self] in
                        if appState.connectViaDirectLAN(
                            urlString: appState.hostSwitcherLANURLDraft,
                            adminKey: appState.hostSwitcherKeyDraft,
                            onConnected: onConnected
                        ) {
                            onConnected?()
                        }
                    }
                }
            }
        }
    }
}

@MainActor
struct HostSwitcherDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 528
    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let isStandaloneBrowserAdmin = PlatformBridge.isBrowserHosted && !appState.showMainWindow
        let showSavedSection = !isStandaloneBrowserAdmin || !appState.savedRemoteHosts.isEmpty
        let hasError = !appState.hostSwitcherError.isEmpty

        let title = isStandaloneBrowserAdmin
            ? "Connect to Remote Host\(AfterTalkWindowID.hostSwitcher)"
            : "Switch Host\(AfterTalkWindowID.hostSwitcher)"

        let vp = ImGui.GetMainViewport()?.pointee
        let centeredPos: ImVec2? = (isStandaloneBrowserAdmin && vp != nil)
            ? ImVec2(
                (vp!.Pos.x + vp!.Size.x * 0.5).rounded(),
                (vp!.Pos.y + vp!.Size.y * 0.45).rounded()
            )
            : nil

        Window(
            title,
            open: isStandaloneBrowserAdmin ? nil : appState.$showHostSwitcher,
            size: ImVec2(dialogWidth, 0),
            sizeCondition: .always,
            position: centeredPos,
            positionCondition: .appearing,
            pivot: isStandaloneBrowserAdmin ? ImVec2(0.5, 0.5) : ImVec2(0, 0),
            minSize: ImVec2(dialogWidth, 0),
            maxSize: ImVec2(dialogWidth, 900),
            flags: windowFlags
        ) { [self] in
            if !isStandaloneBrowserAdmin {
                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) { [self] in
                    appState.showHostSwitcher = false
                }
            }

            let innerW = dialogWidth - 28

            // Group 1: Single-Box 3-Line Wrapping Primary Pairing
            PlatinumGroupBox("Connect with Admin Key", width: innerW) { [self] in
                RemoteAdminKeyInputPanel(
                    appState: appState,
                    width: innerW - 20,
                    idPrefix: "host_switcher",
                    showConnectButton: true
                )
            }

            if showSavedSection {
                Spacing()

                // Group 2: Active & Saved Hosts
                PlatinumGroupBox("Saved Hosts", width: innerW) { [self] in
                    let tableW = innerW - 20
                    let tableH: Float = 122
                    #if os(macOS)
                    let localLabel = "This Mac"
                    #else
                    let localLabel = "This Computer"
                    #endif
                    let isLocalActive = !appState.hostSessionMode.isRemote

                    ListFontScope {
                        Table(
                            "##host_switcher_table",
                            columns: 3,
                            flags: PlatinumForm.tableFlags,
                            outerSize: ImVec2(tableW, tableH)
                        ) {
                            TableSetupColumn("Host", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.48)
                            TableSetupColumn("Transport", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 110)
                            TableSetupColumn("Role", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                            TableSetupScrollFreeze(cols: 0, rows: 1)
                            TableHeadersRow()

                            if !isStandaloneBrowserAdmin {
                                // Row 0: Local machine
                                let localSelected = (appState.hostSwitcherSelectedIndex == 0)
                                let localCol = UI.platinumRowTextColor(selected: localSelected)
                                TableNextRow()
                                if localSelected {
                                    TableSetBgColor(
                                        target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                        color: UI.platinumRowHighlightU32()
                                    )
                                }
                                TableNextColumn()
                                let localDisplay = isLocalActive ? "\(localLabel) (Local, Active)" : "\(localLabel) (Local)"
                                Selectable("\(localDisplay)##host_local", selected: .constant(localSelected), flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue | ImGuiSelectableFlags_AllowDoubleClick.rawValue)) { [self] in
                                    appState.hostSwitcherSelectedIndex = 0
                                }
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), localCol)
                                .onDoubleClicked { [self] in
                                    appState.disconnectRemoteHost()
                                    appState.showHostSwitcher = false
                                }
                                TableNextColumn()
                                Text("Local").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), localCol)
                                TableNextColumn()
                                Text("Owner").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), localCol)
                            }

                            // Rows for saved remote hosts
                            let indexOffset = isStandaloneBrowserAdmin ? 0 : 1
                            ForEachIndex(0..<appState.savedRemoteHosts.count) { i in
                                let host = appState.savedRemoteHosts[i]
                                let rowIdx = Int32(i + indexOffset)
                                let isSelected = (appState.hostSwitcherSelectedIndex == rowIdx)
                                let isActive = appState.hostSessionMode.remoteSession?.savedHostID == host.id
                                let rowCol = UI.platinumRowTextColor(selected: isSelected)
                                TableNextRow()
                                if isSelected {
                                    TableSetBgColor(
                                        target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                        color: UI.platinumRowHighlightU32()
                                    )
                                }
                                TableNextColumn()
                                let title = isActive ? "\(host.hostName) (Active)" : host.hostName
                                Selectable("\(title)##host_\(host.id)", selected: .constant(isSelected), flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue | ImGuiSelectableFlags_AllowDoubleClick.rawValue)) { [self] in
                                    appState.hostSwitcherSelectedIndex = rowIdx
                                }
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                                .onDoubleClicked { [self] in
                                    appState.connectSavedRemoteHost(host)
                                }
                                TableNextColumn()
                                Text(host.preferredTransport.displayLabel).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                                TableNextColumn()
                                Text(host.role.displayName).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                            }
                        }
                    }

                    Spacing()
                    let selIdx = Int(appState.hostSwitcherSelectedIndex)
                    let remoteIdx = isStandaloneBrowserAdmin ? selIdx : (selIdx - 1)
                    let canRemove = remoteIdx >= 0 && remoteIdx < appState.savedRemoteHosts.count
                    Button("Connect Selected", size: ImVec2(132, 0)) { [self] in
                        if !isStandaloneBrowserAdmin && selIdx == 0 {
                            appState.disconnectRemoteHost()
                            appState.showHostSwitcher = false
                        } else if canRemove {
                            appState.connectSavedRemoteHost(appState.savedRemoteHosts[remoteIdx])
                        }
                    }
                    SameLine(spacing: 8)
                    BeginDisabled(!canRemove) {
                        Button("Remove", size: ImVec2(84, 0)) { [self] in
                            if canRemove {
                                let id = appState.savedRemoteHosts[remoteIdx].id
                                appState.removeSavedRemoteHost(id: id)
                                appState.hostSwitcherSelectedIndex = 0
                            }
                        }
                    }
                }
            }

            if hasError {
                Spacing()
                Text(appState.hostSwitcherError)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            if !isStandaloneBrowserAdmin {
                Spacing()
                DialogButtonBar(
                    trailing: [
                        DialogButton("Close", minWidth: 82) { [self] in
                            appState.showHostSwitcher = false
                        },
                    ],
                    width: innerW
                )
            }
        }
    }
}
