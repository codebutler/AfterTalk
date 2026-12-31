// HostSwitcherDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 8/9 Platinum Host Switcher & Remote Pairing dialogs
// (`AfterTalk -> Switch Host...`, `Connect to Remote Host` add modal,
// Setup Assistant remote-host step, and Browser Admin `/admin/` entrypoint):
// - `RemoteAdminKeyInputPanel`: shared 3-line wrapping CDEF 17 recessed
//   `InputTextMultiline` ("Admin Key:", placeholder "aftadmin1...", silently
//   accepting pasted `aftertalk://admin/...` deep links as well) with native-only
//   collapsed-by-default Classic Mac CDEF 4 `DisclosureTriangle`
//   (`Direct LAN Connection (Advanced)`) using Trust-On-First-Use (TOFU) pinning.
// - `HostSwitcherDialog`:
//   - Native desktop: clean Saved Hosts list (`This Mac (Local)` + paired hosts)
//     with `Add...`, `Remove`, `Close`, and default `Connect` buttons (zero inline
//     key-box clutter; clicking `Add...` opens `AddRemoteHostDialog`).
//   - Standalone Browser `/admin/`: direct `Connect to Remote Host` pairing panel.
// - `AddRemoteHostDialog`: clean modal opened by `Add...` containing
//   `RemoteAdminKeyInputPanel` + `Cancel` / `Connect` button bar.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkDaemon

/// Reusable Classic Mac OS 8/9 Platinum single-box 3-line wrapping pairing panel
/// shared between `AddRemoteHostDialog`, `HostSwitcherDialog` (Browser `/admin/`),
/// and `SetupWizardScreen`.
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
        let keyEmpty = appState.remoteHost.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        Text("Admin Key:").alignTextToFramePadding()

        // 3-line tall wrapping paste well (accepts aftadmin1... keys and pasted aftertalk://admin/... links)
        let boxOrigin = UI.cursorScreenPos
        InputTextMultiline(
            "##\(idPrefix)_admin_key",
            text: appState.remoteHost.$keyDraft,
            bufferSize: 1024,
            size: ImVec2(width, multilineHeight),
            flags: ImGuiInputTextFlags(ImGuiInputTextFlags_WordWrap.rawValue)
        )

        // Subtle Platinum placeholder text inside the 3-line well when empty
        if appState.remoteHost.keyDraft.isEmpty {
            let hintText = "aftadmin1..."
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
        // - Native desktop: left = collapsed Direct LAN disclosure, right = optional inline Connect button
        // - Browser `/admin/`: pure P2P WebRTC — right-aligned Connect button only
        let rowOrigin = UI.cursorPos
        let connectBtnW: Float = 96
        if allowDirectLAN {
            SetCursorPos(ImVec2(rowOrigin.x, rowOrigin.y + 3))
            DisclosureTriangle("\(idPrefix)_adv_lan_tri", isOpen: appState.remoteHost.showAdvancedLAN, size: 14) { [self] in
                appState.remoteHost.showAdvancedLAN.toggle()
            }
            SameLine(spacing: 6)
            TapArea("##\(idPrefix)_adv_lan_lbl", size: ImVec2(220, 16)) {
                Caption("Direct LAN Connection (Advanced)")
            }
            .onTap { [self] in
                appState.remoteHost.showAdvancedLAN.toggle()
            }
        }

        if showConnectButton {
            SetCursorPos(ImVec2(rowOrigin.x + width - connectBtnW, rowOrigin.y))
            BeginDisabled(keyEmpty) {
                Button("Connect##\(idPrefix)_connect", size: ImVec2(connectBtnW, 0)) { [self] in
                    if appState.remoteHost.connectWithAdminKey(appState.remoteHost.keyDraft) {
                        onConnected?()
                    }
                }
            }
        }

        // Hidden-by-default native-only direct LAN WebSocket URL input (TLS uses TOFU certificate verification)
        if allowDirectLAN && appState.remoteHost.showAdvancedLAN {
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
                text: appState.remoteHost.$lanURLDraft
            )
            if showConnectButton {
                SameLine()
                SetCursorPosX(rightEdge - lanBtnW)
                BeginDisabled(appState.remoteHost.lanURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    Button("Connect##\(idPrefix)_connect_lan", size: ImVec2(lanBtnW, 0)) { [self] in
                        if appState.remoteHost.connectViaDirectLAN(
                            urlString: appState.remoteHost.lanURLDraft,
                            adminKey: appState.remoteHost.keyDraft,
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

/// Modal dialog opened from `Switch Host...` → `Add...` (or an incoming deep link)
/// to pair a new remote AfterTalk host via Admin Key or optional Direct LAN URL.
@MainActor
struct AddRemoteHostDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 524
    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let hasError = !appState.remoteHost.errorMessage.isEmpty
        let trimmedKey = appState.remoteHost.keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLAN = appState.remoteHost.lanURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let useDirectLAN = appState.remoteHost.showAdvancedLAN && !trimmedLAN.isEmpty
        let canConnect = !trimmedKey.isEmpty || useDirectLAN

        Window(
            "Connect to Remote Host\(AfterTalkWindowID.addRemoteHost)",
            open: Binding(get: { appState.remoteHost.showAddHost }, set: { appState.remoteHost.showAddHost = $0 }),
            size: ImVec2(dialogWidth, 0),
            sizeCondition: .always,
            minSize: ImVec2(dialogWidth, 0),
            maxSize: ImVec2(dialogWidth, 900),
            isModal: true,
            flags: windowFlags
        ) { [self] in
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                appState.remoteHost.showAddHost = false
            }

            let innerW = UI.contentRegionAvail.x

            RemoteAdminKeyInputPanel(
                appState: appState,
                width: innerW,
                idPrefix: "add_remote_host",
                showConnectButton: false
            )

            if !appState.remoteHost.pairingStatus.isEmpty {
                Caption(appState.remoteHost.pairingStatus, wrapped: true)
            }

            if hasError {
                Spacing()
                Text(appState.remoteHost.errorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 82) { [self] in
                        appState.remoteHost.showAddHost = false
                    },
                    DialogButton("Connect", minWidth: 96, enabled: canConnect, isDefault: true) { [self] in
                        if useDirectLAN {
                            _ = appState.remoteHost.connectViaDirectLAN(
                                urlString: appState.remoteHost.lanURLDraft,
                                adminKey: appState.remoteHost.keyDraft
                            )
                        } else {
                            _ = appState.remoteHost.connectWithAdminKey(appState.remoteHost.keyDraft)
                        }
                    },
                ],
                width: innerW
            )
        }
        .dialogPadding()
    }
}

@MainActor
struct HostSwitcherDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 536
    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let isStandaloneBrowserAdmin = PlatformBridge.isBrowserHosted && !appState.showMainWindow
        let hasError = !appState.remoteHost.errorMessage.isEmpty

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
            open: isStandaloneBrowserAdmin ? nil : Binding(
                get: { appState.remoteHost.showSwitcher }, set: { appState.remoteHost.showSwitcher = $0 }
            ),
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
                    appState.remoteHost.showSwitcher = false
                }
            }

            let innerW = UI.contentRegionAvail.x

            if isStandaloneBrowserAdmin {
                // Standalone Browser `/admin/` entry screen: direct pairing panel
                PlatinumGroupBox("Connect with Admin Key", width: innerW) { [self] in
                    RemoteAdminKeyInputPanel(
                        appState: appState,
                        width: innerW - 20,
                        idPrefix: "host_switcher",
                        showConnectButton: true
                    )
                }

                if !appState.remoteHost.savedHosts.isEmpty {
                    Spacing()
                    PlatinumGroupBox("Saved Hosts", width: innerW) { [self] in
                        renderSavedHostsTable(width: innerW - 20, height: 122, isStandaloneBrowserAdmin: true)
                        Spacing()
                        let selIdx = Int(appState.remoteHost.selectedIndex)
                        let canConnectOrRemove = selIdx >= 0 && selIdx < appState.remoteHost.savedHosts.count
                        BeginDisabled(!canConnectOrRemove) {
                            Button("Connect", size: ImVec2(96, 0)) { [self] in
                                if canConnectOrRemove {
                                    appState.remoteHost.connectSavedHost(appState.remoteHost.savedHosts[selIdx])
                                }
                            }
                        }
                        SameLine(spacing: 8)
                        BeginDisabled(!canConnectOrRemove) {
                            Button("Remove", size: ImVec2(84, 0)) { [self] in
                                if canConnectOrRemove {
                                    let id = appState.remoteHost.savedHosts[selIdx].id
                                    appState.remoteHost.removeSavedHost(id: id)
                                    appState.remoteHost.selectedIndex = 0
                                }
                            }
                        }
                    }
                }

                if hasError {
                    Spacing()
                    Text(appState.remoteHost.errorMessage)
                        .wrapped()
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }
            } else {
                // Native desktop Switch Host dialog: clean Saved Hosts list + Add... modal trigger
                let selIdx = Int(appState.remoteHost.selectedIndex)
                let remoteIdx = selIdx - 1
                let canRemove = remoteIdx >= 0 && remoteIdx < appState.remoteHost.savedHosts.count
                let canConnect = (selIdx == 0) || canRemove

                KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue)) { [self] in
                    connectSelectedHost(selIdx: selIdx, remoteIdx: remoteIdx)
                }
                KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue)) { [self] in
                    connectSelectedHost(selIdx: selIdx, remoteIdx: remoteIdx)
                }

                renderSavedHostsTable(width: innerW, height: 156, isStandaloneBrowserAdmin: false)

                if !appState.remoteHost.pairingStatus.isEmpty {
                    Caption(appState.remoteHost.pairingStatus, wrapped: true)
                }

                if hasError {
                    Spacing()
                    Text(appState.remoteHost.errorMessage)
                        .wrapped()
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }

                DialogButtonBar(
                    leading: [
                        DialogButton("Add...", minWidth: 82) { [self] in
                            appState.remoteHost.openAddHost()
                        },
                        DialogButton("Remove", minWidth: 82, enabled: canRemove) { [self] in
                            if canRemove {
                                let id = appState.remoteHost.savedHosts[remoteIdx].id
                                appState.remoteHost.removeSavedHost(id: id)
                                appState.remoteHost.selectedIndex = 0
                            }
                        },
                    ],
                    trailing: [
                        DialogButton("Close", minWidth: 82) { [self] in
                            appState.remoteHost.showSwitcher = false
                        },
                        DialogButton("Connect", minWidth: 92, enabled: canConnect, isDefault: true) { [self] in
                            connectSelectedHost(selIdx: selIdx, remoteIdx: remoteIdx)
                        },
                    ],
                    width: innerW
                )
            }
        }
        .dialogPadding()
    }

    private func connectSelectedHost(selIdx: Int, remoteIdx: Int) {
        if selIdx == 0 {
            appState.remoteHost.disconnect()
            appState.remoteHost.showSwitcher = false
        } else if remoteIdx >= 0 && remoteIdx < appState.remoteHost.savedHosts.count {
            appState.remoteHost.connectSavedHost(appState.remoteHost.savedHosts[remoteIdx])
        }
    }

    @UIBuilder private func renderSavedHostsTable(
        width tableW: Float,
        height tableH: Float,
        isStandaloneBrowserAdmin: Bool
    ) -> Void {
        #if os(macOS)
        let localLabel = "This Mac"
        #else
        let localLabel = "This Computer"
        #endif
        let isLocalActive = !appState.remoteHost.sessionMode.isRemote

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
                    let localSelected = (appState.remoteHost.selectedIndex == 0)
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
                        appState.remoteHost.selectedIndex = 0
                    }
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), localCol)
                    .onDoubleClicked { [self] in
                        appState.remoteHost.disconnect()
                        appState.remoteHost.showSwitcher = false
                    }
                    TableNextColumn()
                    Text("Local").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), localCol)
                    TableNextColumn()
                    Text("Owner").styleColor(ImGuiCol(ImGuiCol_Text.rawValue), localCol)
                }

                // Rows for saved remote hosts
                let indexOffset = isStandaloneBrowserAdmin ? 0 : 1
                ForEachIndex(0..<appState.remoteHost.savedHosts.count) { i in
                    let host = appState.remoteHost.savedHosts[i]
                    let rowIdx = Int32(i + indexOffset)
                    let isSelected = (appState.remoteHost.selectedIndex == rowIdx)
                    let isActive = appState.remoteHost.sessionMode.remoteSession?.savedHostID == host.id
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
                        appState.remoteHost.selectedIndex = rowIdx
                    }
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                    .onDoubleClicked { [self] in
                        appState.remoteHost.connectSavedHost(host)
                    }
                    TableNextColumn()
                    Text(host.preferredTransport.displayLabel).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                    TableNextColumn()
                    Text(host.role.displayName).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowCol)
                }
            }
        }
    }
}
