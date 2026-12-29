// BackupActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum Backup Activity window:
// - Live status, inline Platinum progress bar, and overdue health for configured
//   vintage Mac AFP backup targets
// - Snapshot history table with Reveal Snapshot and Back Up Now controls

import Foundation
import AfterTalkClient
import CImGui
import SwiftImGui

@MainActor
struct BackupActivityScreen: Screen {
    let appState: AppState

    private var backups: BackupService { appState.backupService }

    // Outer 660pt -> usable content width = 660 - 29 = 631pt
    private let panelWidth: Float = 660
    private let contentWidth: Float = 631

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        Window("Backup Activity\(AfterTalkWindowID.backupActivity)",
               open: appState.$showBackupActivity,
               size: ImVec2(panelWidth, 0),
               sizeCondition: .always,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .backupActivity }

            let headerTitle = backups.isSchedulerRunning
                ? "Scheduled Backups are on."
                : "Scheduled Backups are off."
            let headerControl: ServiceHeaderControl = backups.isSchedulerRunning
                ? .running { [self] in backups.stopScheduler() }
                : .stopped(canStart: !backups.jobStatuses.isEmpty) { [self] in backups.startScheduler() }

            ServiceHeaderBar(
                id: "backup_act",
                icon: SystemIconTextures.shared.volume32,
                title: headerTitle,
                subtitle: backups.headerSubtitle,
                width: contentWidth,
                secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open Backups Settings") { [self] in
                    appState.openBackupsSettingsWindow()
                },
                serviceControl: headerControl
            )

            let boxInnerWidth: Float = contentWidth - 20

            // Group 1: Vintage Mac Targets & Overdue Health
            PlatinumGroupBox("Vintage Mac Targets", width: contentWidth) { [self] in
                ListFontScope { [self] in
                    Table(
                        "##backup_act_targets",
                        columns: 4,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(boxInnerWidth, 128)
                    ) { [self] in
                        TableSetupColumn("Machine / Volume", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                        TableSetupColumn("Schedule", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 74)
                        TableSetupColumn("Last Backup", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 96)
                        TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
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
                                "##bk_act_row_\(i)",
                                selected: .constant(isSelected),
                                flags: ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue
                                )
                            ) { [self] in
                                backups.selectJob(at: Int32(i))
                            }
                            SameLine(spacing: 0)
                            let iconTex = (row.health == .overdue || row.health == .failing)
                                ? SystemIconTextures.shared.stop32
                                : SystemIconTextures.shared.volume16
                            Image(textureID: iconTex, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                            Text(row.job.name)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                            TableNextColumn()
                            Text(row.job.interval.displayName)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                            TableNextColumn()
                            if let lastOK = row.lastSuccessfulAt {
                                let ago = AFPBackupHealthEvaluator.formatElapsedBrief(max(0, Date().timeIntervalSince(lastOK)))
                                Text("\(ago) ago")
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                            } else {
                                Text("Never")
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                            }

                            TableNextColumn()
                            if row.isRunning, let prog = row.activeProgress {
                                let pct = Int((prog.fraction * 100.0).rounded())
                                let pctLabel = "\(pct)%"
                                let fileDetail = prog.currentFile.isEmpty ? "Preparing..." : prog.currentFile
                                let tip = "\(prog.phase.displayName) (\(pct)%), \(fileDetail), \(prog.filesCopied) copied, \(prog.filesSkipped) unchanged, \(Formatters.formatSize(prog.bytesTransferred)) transferred"
                                let rowBaseX = UI.cursorPos.x
                                let rowBaseY = UI.cursorPos.y
                                let barH: Float = 11
                                let barOffsetY = max(1, ((UI.fontSize - barH) * 0.5).rounded())
                                let pctW = max(30, UI.calcTextSize("100%").x)
                                let barW = max(56, UI.contentRegionAvail.x - pctW - 6)
                                let barFraction: Float = (prog.phase == .connecting || prog.phase == .scanning) && prog.fraction <= 0
                                    ? -1.0
                                    : Float(prog.fraction)

                                // Draw percentage text first so it shares the exact row baseline
                                // with the other columns (avoiding ProgressBar's FramePadding offset).
                                SetCursorPosX(rowBaseX + barW + 6)
                                Text(pctLabel)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                                    .tooltip(tip)

                                SameLine(spacing: 0)
                                SetCursorPosX(rowBaseX)
                                SetCursorPosY(rowBaseY + barOffsetY)
                                ProgressBar(
                                    fraction: barFraction,
                                    size: ImVec2(barW, barH),
                                    overlay: ""
                                )
                                .tooltip(tip)
                            } else {
                                let statusText: String = {
                                    if let overdueBy = row.overdueBySeconds {
                                        let overStr = AFPBackupHealthEvaluator.formatElapsedBrief(overdueBy)
                                        return "Overdue (by \(overStr))"
                                    }
                                    if let err = row.lastError, !err.isEmpty {
                                        return "Error — \(err)"
                                    }
                                    return row.health.displayName
                                }()
                                let statusTooltip = row.overdueWarning ?? row.lastError ?? statusText
                                Text(statusText)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                                    .tooltip(statusTooltip)
                            }
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                Spacing()

                if let selected = backups.selectedJobStatus {
                    if selected.isRunning {
                        Button("Cancel Backup##bk_act_cancel", size: ImVec2(114, 0)) { [self] in
                            backups.cancelBackup(jobID: selected.job.id)
                        }
                    } else {
                        Button("Back Up Now##bk_act_now", size: ImVec2(104, 0)) { [self] in
                            backups.backUpNow(jobID: selected.job.id)
                        }
                    }
                } else {
                    BeginDisabled(true) {
                        Button("Back Up Now##bk_act_now_dis", size: ImVec2(104, 0)) {}
                    }
                }
                SameLine(spacing: 8)
                BeginDisabled(backups.jobStatuses.isEmpty || backups.hasAnyRunning) { [self] in
                    Button("Back Up All##bk_act_all", size: ImVec2(96, 0)) { [self] in
                        backups.backUpAll()
                    }
                }
                SameLine(spacing: 8)
                BeginDisabled(backups.selectedJobStatus == nil) { [self] in
                    Button("Open Folder##bk_act_open_dest", size: ImVec2(98, 0)) { [self] in
                        backups.openSelectedDestinationFolder()
                    }
                }
                SameLine(spacing: 8)
                Button("Refresh##bk_act_refresh", size: ImVec2(72, 0)) { [self] in
                    backups.refreshFromDisk()
                }
                if !backups.errorMessage.isEmpty {
                    Spacing()
                    Text(backups.errorMessage)
                        .wrapped()
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }
            }

            Spacing()

            // Group 2: Snapshot History for Selected Target
            let snapTitle: String = {
                if let sel = backups.selectedJobStatus {
                    return "Snapshot History — \(sel.job.name)"
                }
                return "Snapshot History"
            }()
            PlatinumGroupBox(snapTitle, width: contentWidth) { [self] in
                ListFontScope { [self] in
                    Table(
                        "##backup_act_snapshots",
                        columns: 6,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(boxInnerWidth, 140)
                    ) { [self] in
                        TableSetupColumn("Snapshot", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 136)
                        TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                        TableSetupColumn("Copied", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 56)
                        TableSetupColumn("Linked", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 56)
                        TableSetupColumn("Transferred", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                        TableSetupColumn("Duration", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 62)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        let snaps = backups.selectedSnapshots
                        ForEachIndex(0..<snaps.count) { i in
                            let snap = snaps[i]
                            let isSelected = backups.selectedSnapshotIndex == Int32(i)
                            let rowTextCol = UI.platinumRowTextColor(selected: isSelected)
                            TableNextRow()

                            TableNextColumn()
                            Selectable(
                                "##bk_snap_\(i)",
                                selected: .constant(isSelected),
                                flags: ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue
                                )
                            ) { [self] in
                                backups.selectedSnapshotIndex = Int32(i)
                            }
                            SameLine(spacing: 0)
                            Text(snap.id)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                            TableNextColumn()
                            Text(snap.status.displayName)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                            TableNextColumn()
                            Text("\(snap.filesCopied)")
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                            TableNextColumn()
                            Text("\(snap.filesSkipped)")
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                            TableNextColumn()
                            Text(Formatters.formatSize(snap.bytesTransferred))
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)

                            TableNextColumn()
                            Text(PlatinumForm.formatDuration(snap.durationSeconds))
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                Spacing()

                let originX = UI.cursorPos.x
                let revealW: Float = 122
                let summaryText: String = {
                    if let snap = backups.selectedSnapshot {
                        return "\(PlatinumForm.plural(snap.totalFiles, "file")), total \(Formatters.formatSize(snap.totalLogicalBytes))"
                            + (snap.errors.isEmpty ? "" : ", \(PlatinumForm.plural(snap.errors.count, "error"))")
                    }
                    return "Each snapshot preserves data forks, resource forks, FinderInfo, and timestamps."
                }()
                Caption(summaryText).alignTextToFramePadding()

                SameLine(spacing: 0)
                SetCursorPosX(max(originX + 260, originX + boxInnerWidth - revealW))
                BeginDisabled(backups.selectedSnapshot == nil) { [self] in
                    Button("Reveal Snapshot##bk_act_reveal", size: ImVec2(revealW, 0)) { [self] in
                        backups.revealSelectedSnapshot()
                    }
                }
            }

            Spacing()
        }
    }
}
