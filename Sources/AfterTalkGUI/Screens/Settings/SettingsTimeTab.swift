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
    // MARK: - Pane 5: Time Server

    private var effectiveTimeInterface: String {
        let timeInterfaces = appState.printSharingInterfaces
        if !timeServer.selectedInterface.isEmpty && timeInterfaces.contains(timeServer.selectedInterface) {
            return timeServer.selectedInterface
        }
        if !appState.selectedInterfaceName.isEmpty && timeInterfaces.contains(appState.selectedInterfaceName) {
            return appState.selectedInterfaceName
        }
        return timeInterfaces.first ?? ""
    }

    @UIBuilder func renderTimeHeader(width: Float) -> Void {
        let timeInterfaces = appState.printSharingInterfaces
        let iface = effectiveTimeInterface

        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if timeServer.isRunning {
            title = "Network Time Server is on."
            subtitle = "\(timeServer.statusMessage) · \(PlatinumForm.plural(Int(min(timeServer.totalRequests, UInt64(Int.max))), "sync"))"
            control = .running { [self] in timeServer.stop() }
        } else if timeServer.isStarting {
            title = "Starting Network Time Server..."
            subtitle = "Binding TimeLord ATP and/or SNTP UDP..."
            control = .starting { [self] in timeServer.stop() }
        } else {
            title = "Network Time Server is off."
            subtitle = "Syncs Classic Mac clocks over TimeLord (ATP) and SNTP/NTP (UDP)."
            let validTimeLord = !timeServer.enableTimeLord || !timeInterfaces.isEmpty
            let effectiveSNTP = PlatformBridge.supportsSNTP && timeServer.enableSNTP
            let validSNTP = !effectiveSNTP || timeServer.parsedSNTPPort != nil
            let canStart = (timeServer.enableTimeLord || effectiveSNTP) && validTimeLord && validSNTP
            control = .stopped(canStart: canStart) { [self] in
                timeServer.start(
                    availableInterfaces: timeInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )
            }
        }

        renderPaneHeader(
            id: "time",
            icon: SystemIconTextures.shared.time32,
            title: title,
            subtitle: subtitle,
            width: width,
            serviceControl: control
        )
    }

    @UIBuilder func renderTimeBody(width: Float) -> Void {
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Server Name:", "Interface:", "Time Zone:", "UDP Port:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)
        let timeInterfaceItems = appState.printSharingInterfaceItems
        let locked = timeServer.isRunning || timeServer.isStarting

        // Group 1: TimeLord over AppleTalk ATP
        PlatinumGroupBox("TimeLord (AppleTalk ATP — System 6–8.1 / Apple IIgs)", width: width) { [self] in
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
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }
        }

        Spacing()

        // Group 2: Local SNTP / NTP responder (UDP 123)
        PlatinumGroupBox("SNTP / NTP Server (UDP — Mac OS 8.5–9 Date & Time)", width: width) { [self] in
            let sntpSupported = PlatformBridge.supportsSNTP
            BeginDisabled(locked || !sntpSupported) { [self] in
                let enableSNTPBinding = Binding<Bool>(
                    get: { sntpSupported && timeServer.enableSNTP },
                    set: { timeServer.enableSNTP = $0; timeServer.persistConfig() }
                )
                Checkbox("Enable Local SNTP / NTP Responder", value: enableSNTPBinding)

                BeginDisabled(!sntpSupported || !timeServer.enableSNTP) { [self] in
                    let portBinding = Binding<String>(
                        get: { timeServer.sntpPortText },
                        set: { timeServer.sntpPortText = $0; timeServer.persistConfig() }
                    )
                    Text("UDP Port:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(76)
                    InputText("##time_sntp_port", text: portBinding)
                    SameLine(spacing: 10)
                    if PlatformCapabilities.isBrowserHosted {
                        Caption("Virtual LAN UDP port 123 on 10.0.2.1 (RFC 4330 SNTP)")
                    } else {
                        Caption("Standard NTP port is 123 (use e.g. 1123 without root)")
                    }
                }
            }

            if !sntpSupported {
                Caption("UDP SNTP/NTP requires the native desktop app. TimeLord over AppleTalk runs live in the browser.", wrapped: true)
            } else if timeServer.sntpRunning, let boundPort = timeServer.sntpBoundPort {
                Caption("Listening on UDP port \(boundPort) (RFC 4330 SNTPv3/v4, Stratum 1 LOCL)")
            } else if !timeServer.sntpWarning.isEmpty {
                Text(timeServer.sntpWarning)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }
        }

        Spacing()

        // Group 3: Recent syncs table (stretches to fill remaining height)
        let timeErrorReserve: Float = timeServer.errorMessage.isEmpty ? 0 : 24
        // Recent Syncs box chrome + caption (~56) + Spacing + ClassicSoftwareLinks (~22)
        let syncsTableH = max(104, (UI.contentRegionAvail.y - 78 - timeErrorReserve).rounded(.down))

        PlatinumGroupBox("Recent Syncs", width: width) { [self] in
            ListFontScope { [self] in
                Table(
                    "##time_recent_syncs",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, syncsTableH)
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
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()
            if timeServer.isRunning {
                Caption("TimeLord: \(PlatinumForm.plural(Int(min(timeServer.timeLordRequests, UInt64(Int.max))), "request")) · SNTP: \(PlatinumForm.plural(Int(min(timeServer.sntpRequests, UInt64(Int.max))), "request"))")
            } else {
                Caption("Start the server to answer Tardis / TimeLord and Mac OS 8.5–9 Date & Time requests.")
            }
        }

        renderPaneError(timeServer.errorMessage)

        renderBottomSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "Tardis (System 6–8.1)", url: "https://macintoshgarden.org/apps/tardis"),
            ]
        )
    }

}
