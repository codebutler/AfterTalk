// SettingsRemoteManagementTab.swift
// AfterTalkGUI
//
// Settings Pane 14: Remote Management (host-side configuration for headless and
// desktop AfterTalk instances). Strictly follows Classic Mac OS 8/9 Platinum HIG:
// - Standard `ServiceHeaderBar` (`Remote Management is on / off.` + Switch Host... / Start/Stop)
// - Group 1: Remote Access (`Allow Remote Management over P2P`,
//   `Allow MCP Tunneling`, optional direct LAN HTTPS/WSS connections)
// - Bottom Platinum CDEF 8 `PlatinumTabView` stretching to fill remaining height:
//   - Tab 0: `Authorized Keys` (multi-column Geneva table + `Add...` / `Revoke`)
//   - Tab 1: `Allowed Folders` (folder allow-list table + `Add...` folder picker / `Remove`)

import Foundation
import SwiftImGui
import CImGui
import AfterTalkDaemon

extension SettingsScreen {
    private static let remoteAdminDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MMM d, HH:mm"
        return df
    }()

    // MARK: - Pane 14: Remote Management

    @UIBuilder func renderRemoteManagementHeader(width: Float) -> Void {
        let rm = appState.remoteManagementService
        let title = rm.isRunning ? "Remote Management is on." : "Remote Management is off."
        let control: SettingsServiceControl = rm.isRunning
            ? .running { rm.stop() }
            : .stopped(canStart: true) { rm.start() }

        renderPaneHeader(
            id: "remote_management",
            icon: SystemIconTextures.shared.remoteManagement32,
            title: title,
            subtitle: rm.statusSubtitle,
            width: width,
            monitor: SettingsMonitorAction("Switch Host...", tooltip: "Switch between this computer and remote hosts") { [self] in
                appState.remoteHost.openSwitcher()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderRemoteManagementBody(width: Float) -> Void {
        let rm = appState.remoteManagementService
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["LAN Port:"],
            startX: 0,
            gap: 10
        )

        // Group 1: Compact Remote Access settings
        PlatinumGroupBox("Remote Access", width: width) {
            let allowP2PBinding = Binding<Bool>(
                get: { rm.allowP2P },
                set: { val in
                    guard val != rm.allowP2P else { return }
                    rm.allowP2P = val
                    rm.persistConfig()
                }
            )
            Checkbox("Allow Remote Management over P2P", value: allowP2PBinding)
                .tooltip("Connect over encrypted peer-to-peer without router port forwarding.")

            let allowMCPBinding = Binding<Bool>(
                get: { rm.allowMCPTunneling },
                set: { val in
                    guard val != rm.allowMCPTunneling else { return }
                    rm.allowMCPTunneling = val
                    rm.persistConfig()
                }
            )
            Checkbox("Allow MCP Tunneling", value: allowMCPBinding)
                .tooltip("Allow remote AI assistants to connect via aft mcp --remote")

            let lanBinding = Binding<Bool>(
                get: { rm.lanFallbackEnabled },
                set: { val in
                    guard val != rm.lanFallbackEnabled else { return }
                    rm.lanFallbackEnabled = val
                    rm.persistConfig()
                }
            )
            Checkbox("Allow Direct LAN Connections", value: lanBinding)
                .tooltip("Accept direct HTTPS and WebSocket connections on your local network.")

            if rm.lanFallbackEnabled {
                Text("LAN Port:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(76)
                let portBinding = Binding<String>(
                    get: { rm.lanPort },
                    set: { val in
                        guard val != rm.lanPort else { return }
                        rm.lanPort = val
                        rm.persistConfig()
                    }
                )
                InputText("##rm_lan_port", text: portBinding)
                SameLine(spacing: 10)
                SetNextItemWidth(138)
                let bindBinding = Binding<Int32>(
                    get: { rm.lanBindScopeIndex },
                    set: { val in
                        guard val != rm.lanBindScopeIndex else { return }
                        rm.lanBindScopeIndex = val
                        rm.persistConfig()
                    }
                )
                Combo("##rm_lan_bind", currentItem: bindBinding, items: ["Localhost only", "LAN (0.0.0.0)"])
                SameLine(spacing: 10)
                SetNextItemWidth(158)
                let tlsBinding = Binding<Int32>(
                    get: { rm.lanTLSModeIndex },
                    set: { val in
                        guard val != rm.lanTLSModeIndex else { return }
                        rm.lanTLSModeIndex = val
                        rm.persistConfig()
                    }
                )
                Combo("##rm_lan_tls", currentItem: tlsBinding, items: ["Auto Self-Signed", "Custom Certificate", "Reverse Proxy"])
            }
        }

        Spacing()

        // Classic Mac OS 9 CDEF 8 Tabbed Folder stretching cleanly to fill the remaining pane height
        let tabInnerWidth = max(320, width - 24)
        PlatinumTabView(
            "##settings_rm_tabs",
            tabs: ["Authorized Keys", "Allowed Folders"],
            selection: rm.$selectedSubTab,
            width: width,
            height: -2
        ) { [self] in
            switch rm.selectedSubTab {
            case 0:
                renderRemoteManagementKeysTab(innerWidth: tabInnerWidth)
            default:
                renderRemoteManagementFoldersTab(innerWidth: tabInnerWidth)
            }
        }
    }

    // MARK: - Tab 0: Authorized Keys

    @UIBuilder private func renderRemoteManagementKeysTab(innerWidth: Float) -> Void {
        let rm = appState.remoteManagementService
        let errorReserve: Float = rm.errorMessage.isEmpty ? 0 : 24
        let tableH = max(112, (UI.contentRegionAvail.y - 34 - errorReserve).rounded(.down))

        ListFontScope {
            Table(
                "##rm_authorized_admins_table",
                columns: 4,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(innerWidth, tableH)
            ) {
                TableSetupColumn("Label", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                TableSetupColumn("Fingerprint", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 104)
                TableSetupColumn("Role", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                TableSetupColumn("Last Seen", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 112)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if rm.authorizedAdmins.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("No authorized keys yet. Click Add... to pair a client.")
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<rm.authorizedAdmins.count) { i in
                        let admin = rm.authorizedAdmins[i]
                        let isSelected = (rm.selectedAdminIndex == Int32(i))
                        let textCol = UI.platinumRowTextColor(selected: isSelected)
                        TableNextRow()
                        if isSelected {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }
                        TableNextColumn()
                        Selectable(
                            "\(admin.label)##rm_admin_\(admin.id)",
                            selected: .constant(isSelected),
                            flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue)
                        ) {
                            rm.selectedAdminIndex = Int32(i)
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        TableNextColumn()
                        Text(admin.fingerprint).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        TableNextColumn()
                        Text(admin.role.displayName).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        TableNextColumn()
                        let seenStr = admin.lastSeenAt.map { Self.remoteAdminDateFormatter.string(from: $0) } ?? "Never"
                        Text(seenStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }
                }
            }
        }

        Spacing()
        Button("Add...", size: ImVec2(82, 0)) {
            rm.generatedAdminKey = ""
            rm.adminKeyCopied = false
            rm.errorMessage = ""
            rm.showAddAdminKeyModal = true
            SetWindowFocus.now(AfterTalkWindowID.addAdminKey)
        }
        SameLine(spacing: 8)
        let canRevoke = rm.selectedAdminIndex >= 0 && Int(rm.selectedAdminIndex) < rm.authorizedAdmins.count
        BeginDisabled(!canRevoke) {
            Button("Revoke", size: ImVec2(82, 0)) {
                rm.revokeSelectedAdmin()
            }
        }

        renderPaneError(rm.errorMessage)
    }

    // MARK: - Tab 1: Allowed Folders

    @UIBuilder private func renderRemoteManagementFoldersTab(innerWidth: Float) -> Void {
        let rm = appState.remoteManagementService
        let errorReserve: Float = rm.errorMessage.isEmpty ? 0 : 24
        let tableH = max(112, (UI.contentRegionAvail.y - 34 - errorReserve).rounded(.down))

        ListFontScope {
            Table(
                "##rm_browse_roots_table",
                columns: 1,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(innerWidth, tableH)
            ) {
                TableSetupColumn("Allowed Folder Path", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 1.0)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if rm.allowedBrowseRoots.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("Default (Home and Shared Folders)")
                } else {
                    ForEachIndex(0..<rm.allowedBrowseRoots.count) { i in
                        let rootPath = rm.allowedBrowseRoots[i]
                        let isSelected = (rm.selectedRootIndex == Int32(i))
                        let textCol = UI.platinumRowTextColor(selected: isSelected)
                        TableNextRow()
                        if isSelected {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }
                        TableNextColumn()
                        Selectable("\(rootPath)##rm_root_\(i)", selected: .constant(isSelected)) {
                            rm.selectedRootIndex = Int32(i)
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }
                }
            }
        }

        Spacing()
        Button("Add...", size: ImVec2(82, 0)) {
            PlatformBridge.chooseOpenURLsAsync(
                title: "Add Allowed Browse Folder",
                prompt: "Allow Folder",
                canChooseFiles: false,
                canChooseDirectories: true,
                allowsMultipleSelection: false
            ) { urls in
                if let url = urls.first {
                    rm.addAllowedBrowseRoot(url.path)
                }
            }
        }
        SameLine(spacing: 8)
        let canRemoveRoot = rm.selectedRootIndex >= 0 && Int(rm.selectedRootIndex) < rm.allowedBrowseRoots.count
        BeginDisabled(!canRemoveRoot) {
            Button("Remove", size: ImVec2(82, 0)) {
                rm.removeSelectedBrowseRoot()
            }
        }

        renderPaneError(rm.errorMessage)
    }
}
