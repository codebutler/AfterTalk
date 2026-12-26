// SettingsTimeTab.swift
// AfterTalkGUI
//
// Settings Tab 5: Network Time Server (TimeLord ATP + SNTP/NTP).

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Tab 5: Time Server

    @UIBuilder func renderTimeTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Server Name:", "Interface:", "Time Zone:", "UDP Port:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)

        // Header with icon, live summary, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if timeServer.isRunning {
                Text("Network Time Server is on.")
                Caption("\(timeServer.statusMessage) · \(PlatinumForm.plural(Int(min(timeServer.totalRequests, UInt64(Int.max))), "sync"))")
            } else if timeServer.isStarting {
                Text("Starting Network Time Server...")
                Caption("Binding TimeLord ATP and/or SNTP UDP...")
            } else {
                Text("Network Time Server is off.")
                Caption("Syncs Classic Mac clocks over TimeLord (ATP) and SNTP/NTP (UDP).")
            }
        }

        let timeInterfaces = appState.printSharingInterfaces
        let timeInterfaceItems = appState.printSharingInterfaceItems
        let effectiveTimeInterface: String = {
            if !timeServer.selectedInterface.isEmpty && timeInterfaces.contains(timeServer.selectedInterface) {
                return timeServer.selectedInterface
            }
            if !appState.selectedInterfaceName.isEmpty && timeInterfaces.contains(appState.selectedInterfaceName) {
                return appState.selectedInterfaceName
            }
            return timeInterfaces.first ?? ""
        }()

        let startBtnW: Float = 84
        SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
        if timeServer.isRunning {
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                timeServer.stop()
            }
        } else if timeServer.isStarting {
            Button("Cancel", size: ImVec2(startBtnW, 0)) { [self] in
                timeServer.stop()
            }
        } else {
            let validTimeLord = !timeServer.enableTimeLord || !timeInterfaces.isEmpty
            let validSNTP = !timeServer.enableSNTP || timeServer.parsedSNTPPort != nil
            let canStart = (timeServer.enableTimeLord || timeServer.enableSNTP) && validTimeLord && validSNTP
            BeginDisabled(!canStart) { [self] in
                Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                    timeServer.start(
                        availableInterfaces: timeInterfaces,
                        useXPC: appState.shouldUseHelper(forInterface: effectiveTimeInterface)
                    )
                }
            }
        }

        Spacing()

        let locked = timeServer.isRunning || timeServer.isStarting

        // Group 1: TimeLord over AppleTalk ATP
        PlatinumGroupBox("TimeLord (AppleTalk ATP — System 6–8.1 / Apple IIgs)", width: tabInnerWidth) { [self] in
            BeginDisabled(locked) { [self] in
                let enableTLBinding = Binding<Bool>(
                    get: { timeServer.enableTimeLord },
                    set: { timeServer.enableTimeLord = $0; timeServer.persistConfig() }
                )
                Checkbox("Enable TimeLord over AppleTalk", value: enableTLBinding)

                BeginDisabled(!timeServer.enableTimeLord) { [self] in
                    let nameBinding = Binding<String>(
                        get: { timeServer.serverName },
                        set: { timeServer.serverName = $0; timeServer.persistConfig() }
                    )
                    Text("Server Name:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(fieldWidth)
                    InputText("##time_tl_name", text: nameBinding)

                    let ifaceBinding = Binding<String>(
                        get: { effectiveTimeInterface },
                        set: { newBSD in
                            timeServer.selectedInterface = newBSD
                            timeServer.persistConfig()
                        }
                    )
                    Text("Interface:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    NetworkInterfacePicker(
                        "##time_tl_iface",
                        items: timeInterfaceItems,
                        selectedBSDName: ifaceBinding,
                        width: fieldWidth
                    )

                    let tzBinding = Binding<Int32>(
                        get: { timeServer.timeZoneModeIndex },
                        set: { timeServer.timeZoneModeIndex = $0; timeServer.persistConfig() }
                    )
                    Text("Time Zone:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Combo(
                        "##time_tl_tz",
                        currentItem: tzBinding,
                        items: ["GMT / UTC (Netatalk default)", "Local Time (System 6 / Classic)"]
                    )
                    .itemWidth(fieldWidth)
                }
            }

            if timeServer.timeLordRunning {
                Caption("Advertising \(timeServer.serverName):TimeLord@* at \(timeServer.timeLordAddress)")
            } else if !timeServer.timeLordWarning.isEmpty {
                Text(timeServer.timeLordWarning)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }
        }

        Spacing()

        // Group 2: Local SNTP / NTP responder (UDP 123)
        PlatinumGroupBox("SNTP / NTP Server (UDP — Mac OS 8.5–9 Date & Time)", width: tabInnerWidth) { [self] in
            BeginDisabled(locked) { [self] in
                let enableSNTPBinding = Binding<Bool>(
                    get: { timeServer.enableSNTP },
                    set: { timeServer.enableSNTP = $0; timeServer.persistConfig() }
                )
                Checkbox("Enable Local SNTP / NTP Responder", value: enableSNTPBinding)

                BeginDisabled(!timeServer.enableSNTP) { [self] in
                    let portBinding = Binding<String>(
                        get: { timeServer.sntpPortText },
                        set: { timeServer.sntpPortText = $0; timeServer.persistConfig() }
                    )
                    Text("UDP Port:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(76)
                    InputText("##time_sntp_port", text: portBinding)
                    SameLine(spacing: 10)
                    Caption("Standard NTP port is 123 (use e.g. 1123 without root)")
                }
            }

            if timeServer.sntpRunning, let boundPort = timeServer.sntpBoundPort {
                Caption("Listening on UDP port \(boundPort) (RFC 4330 SNTPv3/v4, Stratum 1 LOCL)")
            } else if !timeServer.sntpWarning.isEmpty {
                Text(timeServer.sntpWarning)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }
        }

        Spacing()

        // Group 3: Recent syncs table
        PlatinumGroupBox("Recent Syncs", width: tabInnerWidth) { [self] in
            ListFontScope { [self] in
                Table(
                    "##time_recent_syncs",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 104)
                ) { [self] in
                    TableSetupColumn("Protocol", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.20)
                    TableSetupColumn("Client", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.48)
                    TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.32)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let rows = timeServer.recentSyncs
                    ForEachIndex(0..<rows.count) { i in
                        let row = rows[i]
                        TableNextRow()

                        TableNextColumn()
                        Text(row.protocolLabel)

                        TableNextColumn()
                        Text(row.clientLabel)

                        TableNextColumn()
                        Text(row.detailLabel)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()
            if timeServer.isRunning {
                Caption("TimeLord: \(PlatinumForm.plural(Int(min(timeServer.timeLordRequests, UInt64(Int.max))), "request")) · SNTP: \(PlatinumForm.plural(Int(min(timeServer.sntpRequests, UInt64(Int.max))), "request"))")
            } else {
                Caption("Start the server to answer Tardis / TimeLord and Mac OS 8.5–9 Date & Time requests.")
            }
        }

        Spacing()
        ClassicSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "Tardis (System 6–8.1)", url: "https://macintoshgarden.org/apps/tardis"),
            ]
        )

        if !timeServer.errorMessage.isEmpty {
            Spacing()
            Text(timeServer.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }
    }

}
