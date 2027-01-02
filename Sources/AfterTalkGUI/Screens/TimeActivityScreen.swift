// TimeActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum live Time Server Activity monitor window showing
// live TimeLord (AppleTalk ATP) and SNTP/NTP (UDP) clock synchronization requests
// (matching NetBootActivityScreen, ProxyActivityScreen, and AppleShareActivityScreen).

import Foundation
import CImGui
import SwiftImGui

/// The Time Activity window: which computers asked for the time.
@MainActor
struct TimeActivityScreen: Screen {
    let appState: AppState

    private var timeServer: TimeServerService { appState.timeServerService }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private static let filterLabels = ["All", "TimeLord", "SNTP"]

    private var filteredRows: [UnifiedTimeSyncRow] {
        switch timeServer.activityFilterIndex {
        case 1:
            return timeServer.recentSyncs.filter { $0.protocolLabel == "TimeLord" }
        case 2:
            return timeServer.recentSyncs.filter { $0.protocolLabel == "SNTP" }
        default:
            return timeServer.recentSyncs
        }
    }

    @UIBuilder var body: Void {
        Window(timeServer.activityWindow.titleAndID,
               style: .utility,
               open: timeServer.activityWindow.$isOpen,
               size: ImVec2(680, 340),
               sizeCondition: .firstUseEver,
               minSize: ImVec2(500, 240),
               maxSize: ImVec2(1400, 1000)) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .activity(timeServer.activityWindow) }

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerTitle: String
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl

                if timeServer.isRunning {
                    headerTitle = "Time Server is on."
                    headerSubtitle = "\(timeServer.statusMessage), \(PlatinumForm.plural(Int(min(timeServer.totalRequests, UInt64(Int.max))), "sync"))"
                    headerControl = .running { [self] in timeServer.stop() }
                } else if timeServer.isStarting {
                    headerTitle = "Starting Time Server..."
                    headerSubtitle = "Binding TimeLord ATP and/or SNTP UDP..."
                    headerControl = .starting { [self] in timeServer.stop() }
                } else {
                    headerTitle = "Time Server is off."
                    headerSubtitle = "Start the time server here or in Settings > Time."
                    let effectiveSNTP = PlatformBridge.supportsSNTP && timeServer.enableSNTP
                    let validSNTP = !effectiveSNTP || timeServer.parsedSNTPPort != nil
                    let canStart = (timeServer.enableTimeLord || effectiveSNTP) && validSNTP
                    headerControl = .stopped(canStart: canStart) { [self] in
                        timeServer.start(on: appState.serviceNetworks)
                    }
                }

                ServiceHeaderBar(
                    id: "time_act",
                    icon: SystemIconTextures.shared.time32,
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open Time Settings") { [self] in
                        appState.openSettingsWindow(.time)
                    },
                    serviceControl: headerControl
                )
            }

            let rows = filteredRows

            // Main scrollable Platinum data-browser table above auto-measured footer bar
            BottomDockedLayout("##time_live_activity_layout", spacing: 8, minContentHeight: 110) { tableH in
                ListTable(
                    "##time_live_activity_table",
                    columns: 4,
                    size: ImVec2(UI.contentRegionAvail.x, tableH)
                ) {
                    TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 68)
                    TableSetupColumn("Protocol", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 86)
                    TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.54)
                    TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.46)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    ForEachIndex(0..<rows.count) { i in
                        let row = rows[i]
                        TableNextRow()

                        TableNextColumn()
                        Text(Self.timeFormatter.string(from: row.timestamp))

                        TableNextColumn()
                        Text(row.protocolLabel)

                        TableNextColumn()
                        Text(row.clientLabel)

                        TableNextColumn()
                        Text(row.detailLabel)
                    }
                }
            } footer: { [self] in
                ContentRegion { [self] avail in
                    let originX = UI.cursorPos.x
                    let filterW: Float = 96
                    let clearW: Float = 68
                    let controlsW = filterW + clearW + 8

                    let footerSummary: String = {
                        if rows.isEmpty && !timeServer.recentSyncs.isEmpty {
                            return "No requests match the filter."
                        }
                        if !timeServer.isRunning && rows.isEmpty {
                            return "Start the server to answer Tardis / TimeLord and Mac OS 8.5–9 Date & Time requests."
                        }
                        if rows.isEmpty {
                            return "No time sync requests recorded yet."
                        }
                        let tlCount = Int(min(timeServer.timeLordRequests, UInt64(Int.max)))
                        let sntpCount = Int(min(timeServer.sntpRequests, UInt64(Int.max)))
                        return "TimeLord: \(PlatinumForm.plural(tlCount, "request")), SNTP: \(PlatinumForm.plural(sntpCount, "request"))"
                    }()
                    Caption(footerSummary).alignTextToFramePadding()

                    SameLine(spacing: 0)
                    SetCursorPosX(max(originX + 240, originX + avail.x - controlsW))
                    Combo(
                        "##time_act_filter",
                        currentItem: timeServer.$activityFilterIndex,
                        items: Self.filterLabels
                    )
                    .itemWidth(filterW)

                    SameLine(spacing: 8)
                    BeginDisabled(timeServer.recentSyncs.isEmpty) { [self] in
                        Button("Clear##time_act_clear", size: ImVec2(clearW, 0)) { [self] in
                            timeServer.clearActivityLog()
                        }
                    }
                }
            }
        }
    }
}
