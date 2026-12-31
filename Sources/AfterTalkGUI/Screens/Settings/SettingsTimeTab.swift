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

    @UIBuilder func renderTimeHeader(width: Float) -> Void {
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if timeServer.isRunning {
            title = "Network Time Server is on."
            subtitle = "\(timeServer.statusMessage), \(PlatinumForm.plural(Int(min(timeServer.totalRequests, UInt64(Int.max))), "sync"))"
            control = .running { [self] in timeServer.stop() }
        } else if timeServer.isStarting {
            title = "Starting Network Time Server..."
            subtitle = "Binding TimeLord ATP and/or SNTP UDP..."
            control = .starting { [self] in timeServer.stop() }
        } else {
            title = "Network Time Server is off."
            subtitle = "Syncs Classic Mac clocks over TimeLord (ATP) and SNTP/NTP (UDP)."
            let effectiveSNTP = PlatformBridge.supportsSNTP && timeServer.enableSNTP
            let validSNTP = !effectiveSNTP || timeServer.parsedSNTPPort != nil
            let canStart = (timeServer.enableTimeLord || effectiveSNTP) && validSNTP
            control = .stopped(canStart: canStart) { [self] in
                timeServer.start(on: appState.serviceNetworks)
            }
        }

        renderPaneHeader(
            id: "time",
            icon: SystemIconTextures.shared.time32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Time Activity") { [self] in
                appState.openTimeActivityWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderTimeBody(width: Float) -> Void {
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Server Name:", "Time Zone:", "UDP Port:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)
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

            if !timeServer.timeLordWarning.isEmpty {
                ErrorText(timeServer.timeLordWarning)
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
            } else if !timeServer.sntpWarning.isEmpty {
                ErrorText(timeServer.sntpWarning)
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
