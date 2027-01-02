// SettingsARAPTab.swift
// AfterTalkGUI
//
// Settings Tab 8: Unified Dial-In Server (ARAP 1.0/2.0 & PPP RFC 1661/1662/1332).
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG conventions
// (Mac OS 9 Remote Access / PPP / AppleTalk Control Panel layout).

import Foundation
import SwiftImGui
import CImGui
import AppleTalkCore
import ARAPServer

extension SettingsScreen {
    // MARK: - Pane 8: Dial-In Server (ARAP & PPP)

    @UIBuilder func renderARAPHeader(width: Float) -> Void {
        let arap = appState.arapService
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if arap.isRunning {
            title = "Dial-In Server is on."
            subtitle = "\(arap.statusMessage), \(PlatinumForm.plural(arap.snapshot.clients.count, "client"))"
            control = .running { arap.stop() }
        } else if arap.isStarting {
            title = "Starting Dial-In Server..."
            subtitle = "Opening serial / TCP dial-in listeners..."
            control = .starting { arap.stop() }
        } else {
            title = "Dial-In Server is off."
            subtitle = "Accepts ARAP & PPP dial-in sessions of vintage Macs over serial, modem, or TCP."
            control = .stopped(canStart: arap.canStart) {
                arap.start()
            }
        }

        renderPaneHeader(
            id: "arap",
            icon: SystemIconTextures.shared.modem32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Dial-In Activity") { [self] in
                appState.openARAPActivityWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderARAPBody(width: Float) -> Void {
        let arap = appState.arapService
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Protocol:", "Serial Port:", "Device Path:", "Baud Rate:", "TCP Port:", "Network:", "PPP Subnet:", "User Name:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)
        let locked = arap.isRunning || arap.isStarting
        let mode = arap.selectedProtocolMode

        BottomDockedLayout("##settings_arap_pane", spacing: 8) { [self] _ in
            // Group 1: Protocol Mode & Serial/TCP Transports
            PlatinumGroupBox("Dial-In Transports", width: width) { [self] in
                BeginDisabled(locked) { [self] in
                    let protocolBinding = Binding<Int32>(
                        get: { arap.protocolModeIndex },
                        set: { newIdx in
                            guard arap.protocolModeIndex != newIdx else { return }
                            arap.protocolModeIndex = newIdx
                            arap.persistConfig()
                        }
                    )
                    Text("Protocol:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Combo(
                        "##arap_protocol_mode",
                        currentItem: protocolBinding,
                        items: DialInProtocolMode.allCases.map(\.displayLabel)
                    )
                    .itemWidth(186)
                    SameLine(spacing: 10)
                    Caption("Auto-detects ARAP (MNP4/AR2) vs PPP (0x7E)").alignTextToFramePadding()

                    Spacing()
                    Separator()
                    Spacing()

                    let serialEnableBinding = Binding<Bool>(
                        get: { arap.enableSerial },
                        set: { val in
                            guard arap.enableSerial != val else { return }
                            arap.enableSerial = val
                            arap.persistConfig()
                        }
                    )
                    Checkbox("Enable Async Serial / Modem Port", value: serialEnableBinding)

                    BeginDisabled(!arap.enableSerial) { [self] in
                        let pathBinding = Binding<String>(
                            get: { arap.serialDevicePath },
                            set: { val in
                                guard arap.serialDevicePath != val else { return }
                                arap.serialDevicePath = val
                                arap.persistConfig()
                            }
                        )
                        SerialDevicePicker(
                            id: "arap_serial",
                            fieldLabel: "Serial Port:",
                            emptyPlaceholder: "No serial ports detected",
                            unselectedPlaceholder: "Select serial port...",
                            devices: appState.links.serialDevices,
                            devicePath: pathBinding,
                            useCustomPath: arap.$useCustomSerialPath,
                            labelColX: labelColX,
                            fieldWidth: fieldWidth,
                            refreshWidth: 72,
                            onRefresh: { [self] in
                                appState.refreshSerialDevices()
                                return appState.links.serialDevices
                            }
                        )

                        let baudBinding = Binding<Int32>(
                            get: { arap.baudRateIndex },
                            set: { val in
                                guard arap.baudRateIndex != val else { return }
                                arap.baudRateIndex = val
                                arap.persistConfig()
                            }
                        )
                        let flowBinding = Binding<Bool>(
                            get: { arap.hardwareFlowControl },
                            set: { val in
                                guard arap.hardwareFlowControl != val else { return }
                                arap.hardwareFlowControl = val
                                arap.persistConfig()
                            }
                        )
                        let modemBinding = Binding<Bool>(
                            get: { arap.physicalModemAnswer },
                            set: { val in
                                guard arap.physicalModemAnswer != val else { return }
                                arap.physicalModemAnswer = val
                                arap.persistConfig()
                            }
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
                        set: { val in
                            guard arap.enableTCP != val else { return }
                            arap.enableTCP = val
                            arap.persistConfig()
                        }
                    )
                    Checkbox("Enable TCP Listener (WiModem232 / Emulators)", value: tcpEnableBinding)

                    BeginDisabled(!arap.enableTCP) {
                        let portBinding = Binding<String>(
                            get: { arap.tcpPortText },
                            set: { val in
                                let filtered = String(val.filter(\.isNumber).prefix(5))
                                guard arap.tcpPortText != filtered else { return }
                                arap.tcpPortText = filtered
                                arap.persistConfig()
                            }
                        )
                        Text("TCP Port:").alignTextToFramePadding()
                        SameLine(offsetFromStartX: labelColX)
                        SetNextItemWidth(76)
                        InputText("##arap_tcp_port", text: portBinding)
                        SameLine(spacing: 10)
                        Caption("Default 2323 (emulates ATDT / direct ARAP & PPP over TCP)").alignTextToFramePadding()

                        let otherComputersBinding = Binding<Bool>(
                            get: { arap.acceptsOtherComputers },
                            set: { val in
                                guard arap.acceptsOtherComputers != val else { return }
                                arap.acceptsOtherComputers = val
                                arap.persistConfig()
                            }
                        )
                        SetCursorPosX(UI.cursorPos.x + labelColX)
                        Checkbox("Allow connections from other computers", value: otherComputersBinding)
                    }
                }
            }

            Spacing()

            // Group 2: AppleTalk / PPP Network & Authentication
            PlatinumGroupBox("Network & Authentication", width: width) {
                BeginDisabled(locked) {
                    BeginDisabled(mode == .ppp) {
                        let netBinding = Binding<String>(
                            get: { arap.networkText },
                            set: { val in
                                let filtered = String(val.filter(\.isNumber).prefix(5))
                                guard arap.networkText != filtered else { return }
                                arap.networkText = filtered
                                arap.persistConfig()
                            }
                        )
                        let zoneBinding = Binding<String>(
                            get: { arap.zoneName },
                            set: { val in
                                guard arap.zoneName != val else { return }
                                arap.zoneName = val
                                arap.persistConfig()
                            }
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
                    }

                    BeginDisabled(mode == .arap) {
                        let subnetBinding = Binding<String>(
                            get: { arap.pppSubnetCIDR },
                            set: { val in
                                guard arap.pppSubnetCIDR != val else { return }
                                arap.pppSubnetCIDR = val
                                arap.persistConfig()
                            }
                        )
                        let dnsBinding = Binding<String>(
                            get: { arap.pppPrimaryDNS },
                            set: { val in
                                guard arap.pppPrimaryDNS != val else { return }
                                arap.pppPrimaryDNS = val
                                arap.persistConfig()
                            }
                        )
                        let secDNSBinding = Binding<String>(
                            get: { arap.pppSecondaryDNS },
                            set: { val in
                                guard arap.pppSecondaryDNS != val else { return }
                                arap.pppSecondaryDNS = val
                                arap.persistConfig()
                            }
                        )
                        let dnsLabelW = UI.calcTextSize("DNS:").x
                        let altLabelW = UI.calcTextSize("Alt:").x
                        let spacingTotal: Float = 10 + 6 + 10 + 6
                        let remainingW = max(210, fieldWidth - dnsLabelW - altLabelW - spacingTotal)
                        let subnetW = (remainingW * 0.40).rounded(.down)
                        let dnsW = (remainingW * 0.30).rounded(.down)
                        let secW = max(72, remainingW - subnetW - dnsW)

                        let pppGW = arap.pppGatewayIPDisplay
                        let proxyPort = proxy.effectiveHTTPPort
                        let pppGatewayTooltip = "Host-local AfterTalk services (Retro Proxy \(pppGW):\(proxyPort), AFP \(pppGW):548, LPR \(pppGW):515) are always reachable at PPP gateway \(pppGW)."

                        Text("PPP Subnet:").alignTextToFramePadding()
                        SameLine(offsetFromStartX: labelColX)
                        SetNextItemWidth(subnetW)
                        InputText("##arap_ppp_subnet", text: subnetBinding)
                            .tooltip(pppGatewayTooltip, allowWhenDisabled: true)
                        SameLine(spacing: 10)
                        Text("DNS:").alignTextToFramePadding()
                        SameLine(spacing: 6)
                        SetNextItemWidth(dnsW)
                        InputText("##arap_ppp_dns", text: dnsBinding)
                        SameLine(spacing: 10)
                        Text("Alt:").alignTextToFramePadding()
                        SameLine(spacing: 6)
                        SetNextItemWidth(secW)
                        InputTextWithHint("##arap_ppp_sec_dns", hint: "Optional", text: secDNSBinding)
                    }

                    let guestBinding = Binding<Bool>(
                        get: { arap.allowGuest },
                        set: { val in
                            guard arap.allowGuest != val else { return }
                            arap.allowGuest = val
                            arap.persistConfig()
                        }
                    )
                    Checkbox("Allow Guest Dial-In Access", value: guestBinding)

                    let userBinding = Binding<String>(
                        get: { arap.registeredUsername },
                        set: { val in
                            guard arap.registeredUsername != val else { return }
                            arap.registeredUsername = val
                            arap.persistConfig()
                        }
                    )
                    let passBinding = Binding<String>(
                        get: { arap.registeredPassword },
                        set: { arap.registeredPassword = $0 }
                    )
                    let passLabelW = UI.calcTextSize("Password:").x
                    let availUserPass = max(160, fieldWidth - passLabelW - 20)
                    let userW = (availUserPass * 0.48).rounded(.down)
                    let passW = max(80, availUserPass - userW)

                    Text("User Name:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(userW)
                    InputTextWithHint("##arap_user", hint: "Optional ARAP / PPP user", text: userBinding)
                    SameLine(spacing: 12)
                    Text("Password:").alignTextToFramePadding()
                    SameLine(spacing: 8)
                    SetNextItemWidth(passW)
                    InputText(
                        "##arap_pass",
                        text: passBinding,
                        flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
                    )
                    .onDeactivatedAfterEdit { arap.persistConfig() }
                }

                Spacing()
                BeginDisabled(mode == .arap) {
                    let pppGW = arap.pppGatewayIPDisplay
                    let proxyPort = proxy.effectiveHTTPPort
                    Caption("PPP gateway \(pppGW) routes to this host (Retro Proxy \(pppGW):\(proxyPort), AFP :548, LPR :515).")
                }
            }

            let problems = [arap.snapshot.serialProblem, arap.snapshot.routerProblem].compactMap { $0 }
            renderPaneError(arap.errorMessage.isEmpty ? problems.joined(separator: "\n") : arap.errorMessage)
        } footer: { [self] in
            renderPaneFooter(
                linksPrefix: "Vintage Mac software:",
                links: [
                    ExternalLinkItem(label: "Apple Remote Access 2.1", url: "https://macintoshgarden.org/apps/apple-remote-access"),
                    ExternalLinkItem(label: "FreePPP / Open Transport PPP", url: "https://macintoshgarden.org/apps/freeppp"),
                ]
            )
        }
    }
}
