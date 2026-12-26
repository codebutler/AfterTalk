// SettingsARAPTab.swift
// AfterTalkGUI
//
// Settings Tab 7: AppleTalk Remote Access Protocol (ARAP 1.0/2.0) Dial-In Server.
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG conventions
// (Mac OS 9 Remote Access / AppleTalk Control Panel layout).

import Foundation
import SwiftImGui
import CImGui
import AppleTalkCore
import ARAPServer

extension SettingsScreen {
    // MARK: - Tab 7: ARAP Dial-In Server

    @UIBuilder func renderARAPTab() -> Void {
        let arap = appState.arapService
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Serial Port:", "Device Path:", "Baud Rate:", "TCP Port:", "Server Name:", "Network:", "Username:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)

        // Header row: Classic Mac 32x32 AppleTalk icon, status summary, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if arap.isRunning {
                Text("ARAP Dial-In Server is on.")
                Caption("\(arap.statusMessage) · \(PlatinumForm.plural(arap.snapshot.clients.count, "client"))")
            } else if arap.isStarting {
                Text("Starting ARAP Dial-In Server...")
                Caption("Opening serial / TCP dial-in listeners...")
            } else {
                Text("ARAP Dial-In Server is off.")
                Caption("Accepts Classic Mac ARAP 1.0/2.0 dial-in sessions over serial, modem, or WiModem232 TCP.")
            }
        }

        let startBtnW: Float = 84
        SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
        if arap.isRunning {
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                arap.stop()
            }
        } else if arap.isStarting {
            Button("Cancel", size: ImVec2(startBtnW, 0)) { [self] in
                arap.stop()
            }
        } else {
            BeginDisabled(!arap.canStart) { [self] in
                Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                    arap.start(attachedRouter: appState.routerService.activeRouter)
                }
            }
        }

        Spacing()

        let locked = arap.isRunning || arap.isStarting

        // Group 1: Serial Port & TCP Transports
        PlatinumGroupBox("Dial-In Transports (MNP4 Async Framing)", width: tabInnerWidth) { [self] in
            BeginDisabled(locked) { [self] in
                let serialEnableBinding = Binding<Bool>(
                    get: { arap.enableSerial },
                    set: { arap.enableSerial = $0; arap.persistConfig() }
                )
                Checkbox("Enable Async Serial / Modem Port", value: serialEnableBinding)

                BeginDisabled(!arap.enableSerial) { [self] in
                    let refreshW: Float = 72
                    let pickerW = max(120, fieldWidth - refreshW - 8)
                    let devices = appState.availableSerialDevices
                    let currentPath = arap.serialDevicePath

                    let pickerPreview: String = {
                        if let match = devices.first(where: { $0.path == currentPath }) {
                            return match.displayLabel
                        }
                        if !currentPath.isEmpty {
                            return currentPath
                        }
                        return devices.isEmpty ? "No USB serial devices detected" : "Select serial device..."
                    }()

                    Text("Serial Port:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(pickerW)
                    Combo("##arap_serial_picker", previewValue: pickerPreview) { [self] in
                        if devices.isEmpty {
                            Selectable(
                                "No USB serial devices detected",
                                selected: .constant(false),
                                flags: ImGuiSelectableFlags(ImGuiSelectableFlags_Disabled.rawValue)
                            ) {}
                        } else {
                            ForEachIndex(devices.indices) { i in
                                let dev = devices[i]
                                let selected = (dev.path == currentPath)
                                Selectable(dev.displayLabel, selected: .constant(selected)) {
                                    arap.serialDevicePath = dev.path
                                    arap.persistConfig()
                                }
                            }
                        }
                    }
                    SameLine(spacing: 8)
                    Button("Refresh", size: ImVec2(refreshW, 0)) { [self] in
                        appState.refreshSerialDevices()
                    }

                    let pathBinding = Binding<String>(
                        get: { arap.serialDevicePath },
                        set: { arap.serialDevicePath = $0; arap.persistConfig() }
                    )
                    let pathHint: String = {
                        #if os(Linux)
                        return "/dev/ttyUSB0 or /dev/ttyACM0"
                        #else
                        return "/dev/cu.usbserial-... or /dev/cu.usbmodem..."
                        #endif
                    }()
                    Text("Device Path:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##arap_serial_path", hint: pathHint, text: pathBinding)

                    let baudBinding = Binding<Int32>(
                        get: { arap.baudRateIndex },
                        set: { arap.baudRateIndex = $0; arap.persistConfig() }
                    )
                    let flowBinding = Binding<Bool>(
                        get: { arap.hardwareFlowControl },
                        set: { arap.hardwareFlowControl = $0; arap.persistConfig() }
                    )
                    let modemBinding = Binding<Bool>(
                        get: { arap.physicalModemAnswer },
                        set: { arap.physicalModemAnswer = $0; arap.persistConfig() }
                    )
                    Text("Baud Rate:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Combo(
                        "##arap_baud",
                        currentItem: baudBinding,
                        items: ARAPBaudRatePreset.allCases.map(\.label)
                    )
                    .itemWidth(130)
                    SameLine(spacing: 12)
                    Checkbox("RTS/CTS", value: flowBinding)
                    SameLine(spacing: 12)
                    Checkbox("Answer Real Modem (ATA)", value: modemBinding)
                }

                Spacing()
                Separator()
                Spacing()

                let tcpEnableBinding = Binding<Bool>(
                    get: { arap.enableTCP },
                    set: { arap.enableTCP = $0; arap.persistConfig() }
                )
                Checkbox("Enable TCP Listener (WiModem232 / Emulators)", value: tcpEnableBinding)

                BeginDisabled(!arap.enableTCP) { [self] in
                    let portBinding = Binding<String>(
                        get: { arap.tcpPortText },
                        set: { val in
                            arap.tcpPortText = String(val.filter(\.isNumber).prefix(5))
                            arap.persistConfig()
                        }
                    )
                    Text("TCP Port:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(76)
                    InputText("##arap_tcp_port", text: portBinding)
                    SameLine(spacing: 10)
                    Caption("Default 2323 (emulates ATDT / direct MNP4 over TCP)").alignTextToFramePadding()
                }
            }
        }

        Spacing()

        // Group 2: AppleTalk Network & DES Authentication
        PlatinumGroupBox("AppleTalk Network & Authentication", width: tabInnerWidth) { [self] in
            BeginDisabled(locked) { [self] in
                let nameBinding = Binding<String>(
                    get: { arap.serverName },
                    set: { arap.serverName = $0; arap.persistConfig() }
                )
                Text("Server Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputText("##arap_server_name", text: nameBinding)

                let netBinding = Binding<String>(
                    get: { arap.networkText },
                    set: { val in
                        arap.networkText = String(val.filter(\.isNumber).prefix(5))
                        arap.persistConfig()
                    }
                )
                let zoneBinding = Binding<String>(
                    get: { arap.zoneName },
                    set: { arap.zoneName = $0; arap.persistConfig() }
                )
                let zoneLabelW = UI.calcTextSize("Zone:").x
                let netW: Float = 84
                let zoneW = max(120, fieldWidth - netW - zoneLabelW - 22)

                Text("Network:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(netW)
                InputText("##arap_net", text: netBinding)
                SameLine(spacing: 14)
                Text("Zone:").alignTextToFramePadding()
                SameLine(spacing: 8)
                SetNextItemWidth(zoneW)
                InputText("##arap_zone", text: zoneBinding)

                let guestBinding = Binding<Bool>(
                    get: { arap.allowGuest },
                    set: { arap.allowGuest = $0; arap.persistConfig() }
                )
                Checkbox("Allow Guest Dial-In Access", value: guestBinding)

                let userBinding = Binding<String>(
                    get: { arap.registeredUsername },
                    set: { arap.registeredUsername = $0; arap.persistConfig() }
                )
                let passBinding = Binding<String>(
                    get: { arap.registeredPassword },
                    set: { arap.registeredPassword = $0 }
                )
                let passLabelW = UI.calcTextSize("Password:").x
                let availUserPass = max(160, fieldWidth - passLabelW - 20)
                let userW = (availUserPass * 0.48).rounded(.down)
                let passW = max(80, availUserPass - userW)

                Text("Username:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(userW)
                InputTextWithHint("##arap_user", hint: "Optional DES user", text: userBinding)
                SameLine(spacing: 12)
                Text("Password:").alignTextToFramePadding()
                SameLine(spacing: 8)
                SetNextItemWidth(passW)
                InputText(
                    "##arap_pass",
                    text: passBinding,
                    flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
                )
            }
        }

        Spacing()

        // Group 3: Connected Dial-In Clients
        PlatinumGroupBox("Connected Dial-In Clients", width: tabInnerWidth) { [self] in
            ListFontScope { [self] in
                Table(
                    "##arap_connected_clients",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 96)
                ) { [self] in
                    TableSetupColumn("User", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.22)
                    TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.16)
                    TableSetupColumn("Link", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.36)
                    TableSetupColumn("Traffic", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.26)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let rows = arap.snapshot.clients
                    ForEachIndex(0..<rows.count) { i in
                        let row = rows[i]
                        TableNextRow()

                        TableNextColumn()
                        let ver = row.arapVersion?.displayName ?? row.phase.rawValue
                        Text("\(row.userDisplay) (\(ver))")

                        TableNextColumn()
                        Text(row.addressDisplay)

                        TableNextColumn()
                        Text(row.transportDescription)

                        TableNextColumn()
                        Text("\(row.rxPackets) rx / \(row.txPackets) tx")
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()
            if arap.isRunning {
                Caption("Total sessions served: \(arap.snapshot.totalSessionsServed) · Routed into AppleTalk Router when active.")
            } else {
                Caption("Start the ARAP server to accept dial-in connections from PowerBooks and Classic Macs.")
            }
        }

        Spacing()
        ClassicSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "Apple Remote Access Client 2.1", url: "https://macintoshgarden.org/apps/apple-remote-access"),
            ]
        )

        if !arap.errorMessage.isEmpty {
            Spacing()
            Text(arap.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }
    }
}
