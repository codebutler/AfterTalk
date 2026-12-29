// SettingsBackupsTab.swift
// AfterTalkGUI
//
// Settings Tab 13: Scheduled Incremental AFP Backups for vintage Macs.
// Follows Classic Mac OS 8/9 Platinum HIG: configuration only in Settings,
// compact 1-line status + "Activity..." button opening the dedicated
// Platinum Backup Activity window.

import Foundation
import AfterTalkClient
import SwiftImGui
import CImGui

extension SettingsScreen {
    // MARK: - Pane 13: Backups

    var backups: BackupService { appState.backupService }

    @UIBuilder func renderBackupsHeader(width: Float) -> Void {
        let title: String
        let control: SettingsServiceControl

        if backups.isSchedulerRunning {
            title = "Scheduled Backups are on."
            control = .running { [self] in backups.stopScheduler() }
        } else {
            title = "Scheduled Backups are off."
            let canStart = !backups.jobStatuses.isEmpty
            control = .stopped(canStart: canStart) { [self] in backups.startScheduler() }
        }

        renderPaneHeader(
            id: "backups",
            icon: SystemIconTextures.shared.volume32,
            title: title,
            subtitle: backups.headerSubtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Backup Activity") { [self] in
                appState.openBackupActivityWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderBackupsBody(width: Float) -> Void {
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Target Name:", "Transport:", "Server:", "Volume:", "Destination:", "Schedule:", "Username:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)

        // Group 1: Configured Vintage Mac Backup Targets
        PlatinumGroupBox("Vintage Mac Backup Targets", width: width) { [self] in
            ListFontScope { [self] in
                Table(
                    "##backup_targets_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 120)
                ) { [self] in
                    TableSetupColumn("Machine / Target", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.38)
                    TableSetupColumn("Endpoint", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                    TableSetupColumn("Schedule", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                    TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.22)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let rows = backups.jobStatuses
                    ForEachIndex(0..<rows.count) { i in
                        let row = rows[i]
                        let isSelected = backups.selectedJobIndex == Int32(i)
                        let rowTextCol = UI.platinumRowTextColor(selected: isSelected)
                        TableNextRow()

                        TableNextColumn()
                        Selectable(
                            "##bk_row_\(i)",
                            selected: .constant(isSelected),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue
                            )
                        ) { [self] in
                            backups.selectJob(at: Int32(i))
                        }
                        SameLine(spacing: 0)
                        let rowIcon = row.health == .overdue || row.health == .failing
                            ? SystemIconTextures.shared.stop32
                            : SystemIconTextures.shared.volume16
                        Image(textureID: rowIcon, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Text(row.job.name)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                        TableNextColumn()
                        Text(row.job.transport.endpointDescription)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                        TableNextColumn()
                        Text(row.job.interval.displayName)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                        TableNextColumn()
                        Text(row.health.displayName)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

            let savedServers = appState.savedServerStore.servers
            if savedServers.isEmpty {
                Button("Add Target##bk_add", size: ImVec2(92, 0)) { [self] in
                    backups.addBlankTarget(defaultInterface: appState.selectedInterfaceName)
                }
            } else {
                Button("Add Target...##bk_add", size: ImVec2(106, 0)) {
                    OpenPopup.now("##bk_add_target_popup")
                }
                Popup("##bk_add_target_popup") { [self] in
                    MenuItem("New Custom Target##bk_add_custom") { [self] in
                        backups.addBlankTarget(defaultInterface: appState.selectedInterfaceName)
                    }
                    Separator()
                    ForEachIndex(0..<savedServers.count) { i in
                        let srv = savedServers[i]
                        MenuItem("\(srv.name) (\(srv.connectionDescription))##bk_srv_\(i)") { [self] in
                            backups.addTarget(from: srv)
                        }
                    }
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(backups.selectedJobStatus == nil) { [self] in
                Button("Remove##bk_remove", size: ImVec2(76, 0)) { [self] in
                    backups.removeSelectedTarget()
                }
            }
        }

        Spacing()

        // Group 2: Selected Target Configuration
        PlatinumGroupBox("Selected Target Settings", width: width) { [self] in
            if backups.selectedJobStatus == nil {
                Caption("Click Add Target above to configure a vintage Mac's AFP backup schedule and snapshot folder.", wrapped: true)
            } else {
                Text("Target Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputText("##bk_name", text: backups.$draftName)

                Text("Transport:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                let txW: Float = 180
                Combo("##bk_transport", currentItem: backups.$draftTransportIndex, items: BackupService.transportLabels)
                    .itemWidth(txW)
                SameLine(spacing: 12)
                Checkbox("Enabled##bk_enabled", value: backups.$draftEnabled)
                SameLine(spacing: 12)
                Checkbox("Include System Folders##bk_sysfolders", value: backups.$draftIncludeSystemFolders)

                Text("Server:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                let isTCP = backups.draftTransportIndex == 0
                if isTCP {
                    let portLabelW: Float = 38
                    let portFieldW: Float = 62
                    let hostW = max(120, fieldWidth - portLabelW - portFieldW - 14)
                    SetNextItemWidth(hostW)
                    InputTextWithHint("##bk_host", hint: "192.168.1.50 or hostname", text: backups.$draftHost)
                    SameLine(spacing: 8)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(portFieldW)
                    InputText("##bk_port", text: backups.$draftPort)
                } else {
                    let ifaceLabelW: Float = 64
                    let ifaceFieldW: Float = 150
                    let hostW = max(120, fieldWidth - ifaceLabelW - ifaceFieldW - 14)
                    SetNextItemWidth(hostW)
                    InputTextWithHint("##bk_host_at", hint: "65280.88.250", text: backups.$draftHost)
                    SameLine(spacing: 8)
                    Text("Interface:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(ifaceFieldW)
                    InputTextWithHint("##bk_iface", hint: "en0", text: backups.$draftInterface)
                }

                Text("Volume:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                let subLabelW: Float = 56
                let subFieldW: Float = 140
                let volW = max(120, fieldWidth - subLabelW - subFieldW - 14)
                SetNextItemWidth(volW)
                InputTextWithHint("##bk_vol", hint: "Macintosh HD (blank = first volume)", text: backups.$draftVolumeName)
                SameLine(spacing: 8)
                Text("Subpath:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(subFieldW)
                InputTextWithHint("##bk_subpath", hint: "/", text: backups.$draftRemoteSubpath)

                Text("Destination:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                let chooseW: Float = 84
                SetNextItemWidth(max(120, fieldWidth - chooseW - 8))
                InputText("##bk_dest", text: backups.$draftDestinationPath)
                SameLine(spacing: 8)
                Button("Choose...##bk_choose_dest", size: ImVec2(chooseW, 0)) { [self] in
                    backups.chooseDestinationFolder()
                }

                Text("Schedule:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                Combo("##bk_schedule", currentItem: backups.$draftIntervalIndex, items: BackupService.intervalLabels)
                    .itemWidth(148)
                SameLine(spacing: 12)
                Text("Keep snapshots:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(56)
                InputTextWithHint("##bk_keep", hint: "all", text: backups.$draftKeepCount)
                SameLine(spacing: 12)
                Checkbox("Guest Access##bk_guest", value: backups.$draftIsGuest)

                if !backups.draftIsGuest {
                    Text("Username:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    let pwLabelW: Float = 66
                    let halfW = max(90, (fieldWidth - pwLabelW - 14) * 0.5)
                    SetNextItemWidth(halfW)
                    InputText("##bk_user", text: backups.$draftUsername)
                    SameLine(spacing: 8)
                    Text("Password:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(max(90, fieldWidth - halfW - pwLabelW - 14))
                    InputTextWithHint(
                        "##bk_pass",
                        hint: "Stored in Keychain",
                        text: backups.$draftPassword,
                        flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
                    )
                }

                Spacing()

                let saveW: Float = 104
                SetCursorPosX(boxInnerWidth - saveW + 10)
                Button("Save Target##bk_save", size: ImVec2(saveW, 0)) { [self] in
                    backups.saveDraftChanges()
                }
            }
        }

        renderPaneError(backups.errorMessage)
    }
}
