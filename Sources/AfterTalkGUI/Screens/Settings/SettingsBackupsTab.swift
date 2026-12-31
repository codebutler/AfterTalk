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
        let errorReserve: Float = backups.errorMessage.isEmpty ? 0 : 24
        let tableH = max(140, (UI.contentRegionAvail.y - 68 - errorReserve).rounded(.down))

        // Configured Vintage Mac Backup Targets (List -> Double-Click / Edit... -> Modal)
        PlatinumGroupBox("Vintage Mac Backup Targets", width: width) { [self] in
            ListFontScope { [self] in
                Table(
                    "##backup_targets_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, tableH)
                ) { [self] in
                    TableSetupColumn("Machine / Target", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.38)
                    TableSetupColumn("Endpoint", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                    TableSetupColumn("Schedule", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                    TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.22)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let rows = backups.jobStatuses
                    if rows.isEmpty {
                        TableNextRow()
                        TableNextColumn()
                        TextDisabled("No backup targets configured. Click Add Target... to schedule vintage Mac backups.")
                        TableNextColumn()
                        TableNextColumn()
                        TableNextColumn()
                    } else {
                        ForEachIndex(0..<rows.count) { i in
                            let row = rows[i]
                            let isSelected = backups.selectedJobIndex == Int32(i)
                            let rowTextCol = UI.platinumRowTextColor(selected: isSelected)
                            TableNextRow()
                            if isSelected {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }

                            TableNextColumn()
                            Selectable(
                                "##bk_row_\(i)",
                                selected: .constant(isSelected),
                                flags: ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue |
                                    ImGuiSelectableFlags_AllowDoubleClick.rawValue
                                )
                            ) { [self] in
                                backups.selectJob(at: Int32(i))
                            }
                            .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                            .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))
                            .onDoubleClicked { [self] in
                                backups.openEditTargetModal(at: Int32(i))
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
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

            Button("Add Target...##bk_add", size: ImVec2(106, 0)) { [self] in
                backups.openAddTargetModal(
                    savedServers: appState.savedServerStore.servers,
                    defaultInterface: appState.links.defaultInterface
                )
            }
            SameLine(spacing: 8)
            BeginDisabled(backups.selectedJobStatus == nil) { [self] in
                Button("Edit...##bk_edit", size: ImVec2(68, 0)) { [self] in
                    backups.openEditTargetModal()
                }
                SameLine(spacing: 8)
                Button("Remove##bk_remove", size: ImVec2(76, 0)) { [self] in
                    backups.removeSelectedTarget()
                }
            }

            renderBackupTargetModal()
        }

        renderPaneError(backups.errorMessage)
    }

    // MARK: - Add / Edit Backup Target Modal

    @UIBuilder private func renderBackupTargetModal() -> Void {
        let isEditing = backups.isEditingTargetModal
        let modalTitle = isEditing ? "Edit Backup Target###bk_target_modal" : "Add Backup Target###bk_target_modal"
        OpenPopupTrigger(modalTitle, trigger: backups.$showTargetModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(modalTitle, flags: modalFlags) { [self] in
            let savedServers = appState.savedServerStore.servers
            let selectedSaved: SavedServer? = backups.draftSavedServerKey.flatMap { key in
                savedServers.first(where: { $0.key == key })
            }
            let usingSaved = selectedSaved != nil

            let startX = UI.cursorPos.x
            let modalW: Float = 456
            let lblX = PlatinumForm.labelColumnX(
                labels: ["Server:", "Target Name:", "Transport:", "Address:", "Volume:", "Destination:", "Schedule:", "Username:", "Subpath:"],
                startX: startX,
                gap: 10
            )
            let fldW = max(180, startX + modalW - lblX)

            // Saved Mac / Server picker (when any saved servers exist)
            if !savedServers.isEmpty {
                let preview = selectedSaved.map { "\($0.name) (\($0.connectionDescription))" } ?? "Custom Server..."
                Text("Server:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                SetNextItemWidth(fldW)
                Combo("##bk_modal_saved_srv", previewValue: preview) { [self] in
                    ForEachIndex(0..<savedServers.count) { si in
                        let srv = savedServers[si]
                        let isSel = (selectedSaved?.key == srv.key)
                        Selectable("\(srv.name) (\(srv.connectionDescription))##bk_srv_opt_\(si)", selected: .constant(isSel)) { [self] in
                            backups.applySavedServerToTargetModal(srv)
                        }
                    }
                    Separator()
                    Selectable("Custom Server...##bk_srv_custom", selected: .constant(!usingSaved)) { [self] in
                        backups.selectCustomServerInTargetModal(defaultInterface: appState.links.defaultInterface)
                    }
                }
            }

            Text("Target Name:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            SetNextItemWidth(fldW)
            InputTextWithHint("##bk_modal_name", hint: "Quadra 800 — Macintosh HD", text: backups.$draftName)

            if !usingSaved {
                Text("Transport:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                Combo("##bk_modal_transport", currentItem: backups.$draftTransportIndex, items: BackupService.transportLabels)
                    .itemWidth(fldW)

                Text("Address:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                let isTCP = backups.draftTransportIndex == 0
                if isTCP {
                    let portLabelW = UI.calcTextSize("Port:").x
                    let portFieldW: Float = 60
                    let hostW = max(110, fldW - portLabelW - portFieldW - 16)
                    SetNextItemWidth(hostW)
                    InputTextWithHint("##bk_modal_host", hint: "192.168.1.50 or hostname", text: backups.$draftHost)
                    SameLine(spacing: 10)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(portFieldW)
                    InputText("##bk_modal_port", text: backups.$draftPort)
                } else {
                    let ifaceLabelW = UI.calcTextSize("Interface:").x
                    let ifaceFieldW: Float = 110
                    let hostW = max(110, fldW - ifaceLabelW - ifaceFieldW - 16)
                    SetNextItemWidth(hostW)
                    InputTextWithHint("##bk_modal_host_at", hint: "65280.88.250", text: backups.$draftHost)
                    SameLine(spacing: 10)
                    Text("Interface:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(ifaceFieldW)
                    InputTextWithHint("##bk_modal_iface", hint: "en0", text: backups.$draftInterface)
                }
            }

            Text("Volume:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            SetNextItemWidth(fldW)
            InputTextWithHint("##bk_modal_vol", hint: "Macintosh HD (blank = first volume)", text: backups.$draftVolumeName)

            Text("Destination:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            let chooseW: Float = 82
            SetNextItemWidth(max(120, fldW - chooseW - 8))
            InputText("##bk_modal_dest", text: backups.$draftDestinationPath)
            SameLine(spacing: 8)
            Button("Choose...##bk_modal_choose_dest", size: ImVec2(chooseW, 0)) { [self] in
                backups.chooseDestinationFolder()
            }

            Text("Schedule:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            let keepLabelW = UI.calcTextSize("Keep:").x
            let keepFieldW: Float = 54
            let schedW = max(110, fldW - keepLabelW - keepFieldW - 18)
            Combo("##bk_modal_schedule", currentItem: backups.$draftIntervalIndex, items: BackupService.intervalLabels)
                .itemWidth(schedW)
            SameLine(spacing: 12)
            Text("Keep:").alignTextToFramePadding()
            SameLine(spacing: 6)
            SetNextItemWidth(keepFieldW)
            InputTextWithHint("##bk_modal_keep", hint: "all", text: backups.$draftKeepCount)
                .tooltip("Maximum number of snapshots to keep (blank = keep all).")

            if !usingSaved {
                Text("Access:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                Checkbox("Guest Access##bk_modal_guest", value: backups.$draftIsGuest)

                if !backups.draftIsGuest {
                    Text("Username:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: lblX)
                    SetNextItemWidth(fldW)
                    InputText("##bk_modal_user", text: backups.$draftUsername)

                    Text("Password:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: lblX)
                    SetNextItemWidth(fldW)
                    InputTextWithHint(
                        "##bk_modal_pass",
                        hint: appState.mountLabels.storedPasswordHint(),
                        text: backups.$draftPassword,
                        flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
                    )
                }
            }

            Spacing()

            // Collapsed-by-default Classic Mac DisclosureTriangle for advanced options
            let advOrigin = UI.cursorPos
            SetCursorPos(ImVec2(advOrigin.x, advOrigin.y + 2))
            DisclosureTriangle("bk_modal_adv_tri", isOpen: backups.showAdvancedTargetOptions, size: 14) { [self] in
                backups.showAdvancedTargetOptions.toggle()
            }
            SameLine(spacing: 6)
            TapArea("##bk_modal_adv_lbl", size: ImVec2(160, 16)) {
                Caption("Advanced Options")
            }
            .onTap { [self] in
                backups.showAdvancedTargetOptions.toggle()
            }

            if backups.showAdvancedTargetOptions {
                Spacing()
                Text("Subpath:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                SetNextItemWidth(fldW)
                InputTextWithHint("##bk_modal_subpath", hint: "/", text: backups.$draftRemoteSubpath)

                SetCursorPosX(lblX)
                Checkbox("Enabled##bk_modal_enabled", value: backups.$draftEnabled)
                SameLine(spacing: 18)
                Checkbox("Include System Folders##bk_modal_sysfolders", value: backups.$draftIncludeSystemFolders)
            }

            if !backups.targetModalError.isEmpty {
                Spacing()
                Text(backups.targetModalError)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            let canSubmit = !backups.draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !backups.draftHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !backups.draftDestinationPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 80) { [self] in
                        backups.showTargetModal = false
                        backups.targetModalError = ""
                        CloseCurrentPopup.now()
                    },
                    DialogButton(isEditing ? "Save" : "Add", minWidth: 80, enabled: canSubmit, isDefault: true) { [self] in
                        if backups.saveTargetModal() {
                            CloseCurrentPopup.now()
                        }
                    },
                ],
                width: modalW
            )
        }
    }
}
