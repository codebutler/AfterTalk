// SettingsMacIPTab.swift
// AfterTalkGUI
//
// Settings Tab 4: MacIP Gateway (IP over AppleTalk + userspace NAT).

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Tab 4: MacIP Gateway

    @UIBuilder func renderMacIPTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Gateway Name:", "Interface:", "Subnet:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

        // Header with AppleTalk icon, status summary, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.appleTalk32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if macip.isRunning {
                Text("MacIP Gateway is on.")
                Caption(
                    "Gateway \(macip.gatewayIPDisplay) · \(PlatinumForm.plural(macip.leases.count, "lease")) · \(PlatinumForm.plural(macip.activeConnections, "connection"))"
                )
            } else if macip.isStarting {
                Text("Starting MacIP Gateway...")
                Caption("Registering IPGATEWAY on AppleTalk...")
            } else {
                Text("MacIP Gateway is off.")
                if !macip.statusMessage.isEmpty && macip.statusMessage != "MacIP Gateway is off." {
                    Caption(macip.statusMessage)
                } else {
                    Caption("Provides TCP/IP access to Classic Macs over AppleTalk.")
                }
            }
        }

        let macipInterfaces = appState.printSharingInterfaces
        let macipInterfaceItems = appState.printSharingInterfaceItems
        let effectiveMacIPInterface: String = {
            if !macip.selectedInterface.isEmpty && macipInterfaces.contains(macip.selectedInterface) {
                return macip.selectedInterface
            }
            if !appState.selectedInterfaceName.isEmpty && macipInterfaces.contains(appState.selectedInterfaceName) {
                return appState.selectedInterfaceName
            }
            return macipInterfaces.first ?? ""
        }()

        let startBtnW: Float = 84
        SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
        if macip.isRunning {
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                macip.stop()
            }
        } else if macip.isStarting {
            Button("Cancel", size: ImVec2(startBtnW, 0)) { [self] in
                macip.stop()
            }
        } else {
            let canStart = !macipInterfaces.isEmpty && macip.parsedSubnet != nil && macip.parsedDNS != nil
            BeginDisabled(!canStart) { [self] in
                Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                    macip.start(
                        availableInterfaces: macipInterfaces,
                        useXPC: appState.shouldUseHelper(forInterface: effectiveMacIPInterface)
                    )
                }
            }
        }

        Spacing()

        let ifaceBinding = Binding<String>(
            get: { effectiveMacIPInterface },
            set: { newBSD in
                macip.selectedInterface = newBSD
                macip.persistConfig()
            }
        )

        PlatinumGroupBox("Gateway Configuration", width: tabInnerWidth) { [self] in
            BeginDisabled(macip.isRunning || macip.isStarting) { [self] in
                let nameBinding = Binding<String>(
                    get: { macip.gatewayName },
                    set: { macip.gatewayName = $0; macip.persistConfig() }
                )
                Text("Gateway Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputText("##macip_name", text: nameBinding)

                Text("Interface:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                NetworkInterfacePicker(
                    "##macip_iface",
                    items: macipInterfaceItems,
                    selectedBSDName: ifaceBinding,
                    width: fieldWidth
                )

                let dnsLabelW = UI.calcTextSize("DNS:").x
                let gap: Float = 12
                let avail = max(140, fieldWidth - gap - dnsLabelW - 6)
                let subnetW = (avail * 0.56).rounded(.down)
                let dnsW = max(80, avail - subnetW)

                let subnetBinding = Binding<String>(
                    get: { macip.subnetCIDR },
                    set: { macip.subnetCIDR = $0; macip.persistConfig() }
                )
                let dnsBinding = Binding<String>(
                    get: { macip.dnsServer },
                    set: { macip.dnsServer = $0; macip.persistConfig() }
                )

                Text("Subnet:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(subnetW)
                InputText("##macip_subnet", text: subnetBinding)
                SameLine(spacing: gap)
                Text("DNS:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(dnsW)
                InputText("##macip_dns", text: dnsBinding)
            }
        }

        Spacing()

        PlatinumGroupBox("Active Leases", width: tabInnerWidth) { [self] in
            ListFontScope { [self] in
                Table(
                    "##macip_active_leases",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 128)
                ) { [self] in
                    TableSetupColumn("Client IP", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.32)
                    TableSetupColumn("AppleTalk", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                    TableSetupColumn("Status / Traffic", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.40)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let leases = macip.leases
                    ForEachIndex(0..<leases.count) { i in
                        let lease = leases[i]
                        TableNextRow()

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.finder16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Text(lease.ipAddress.description)

                        TableNextColumn()
                        Text(lease.appleTalkAddressString)

                        TableNextColumn()
                        let totalBytes = Int64(min(lease.bytesRx &+ lease.bytesTx, UInt64(Int64.max)))
                        let trafficText = totalBytes > 0
                            ? "\(lease.kind.displayLabel) · \(Formatters.formatSize(totalBytes))"
                            : lease.kind.displayLabel
                        Text(trafficText)
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()
            if macip.isRunning {
                let totalBytes = Int64(min(macip.totalBytesRx &+ macip.totalBytesTx, UInt64(Int64.max)))
                Caption(
                    "Active NAT: \(macip.activeTCPConnections) TCP, \(macip.activeUDPFlows) UDP · Traffic: \(Formatters.formatSize(totalBytes))"
                )
            } else {
                Caption("No active leases. Start the gateway to assign addresses to Classic Macs.")
            }
        }

        Spacing()
        ClassicSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "MacTCP", url: "https://macintoshgarden.org/apps/mactcp-206"),
                ExternalLinkItem(label: "Open Transport", url: "https://macintoshgarden.org/apps/open-transport"),
            ]
        )

        if !macip.errorMessage.isEmpty {
            Spacing()
            Text(macip.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }
    }

}
