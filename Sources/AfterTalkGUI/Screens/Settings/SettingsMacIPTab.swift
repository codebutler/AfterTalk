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
    // MARK: - Pane 4: MacIP Gateway

    @UIBuilder func renderMacIPHeader(width: Float) -> Void {
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if macip.isRunning {
            title = "MacIP Gateway is on."
            let totalBytes = Int64(min(macip.totalBytesRx &+ macip.totalBytesTx, UInt64(Int64.max)))
            let proxySegment = proxy.isHTTPRunning
                ? ", Proxy \(macip.gatewayIPDisplay):\(proxy.effectiveHTTPPort)"
                : ""
            subtitle = "\(NetworkInterfaceDisplay.status(of: macip.networks)), gateway \(macip.gatewayIPDisplay)\(proxySegment), \(PlatinumForm.plural(macip.leases.count, "lease")), \(PlatinumForm.plural(macip.activeConnections, "connection")), \(Formatters.formatSize(totalBytes))"
            control = .running { [self] in macip.stop() }
        } else if macip.isStarting {
            title = "Starting MacIP Gateway..."
            subtitle = "Registering IPGATEWAY on AppleTalk..."
            control = .starting { [self] in macip.stop() }
        } else {
            title = "MacIP Gateway is off."
            if !macip.statusMessage.isEmpty && macip.statusMessage != "MacIP Gateway is off." {
                subtitle = macip.statusMessage
            } else {
                subtitle = "Provides TCP/IP access to vintage Macs over AppleTalk."
            }
            control = .stopped(canStart: macip.canStart) { [self] in
                macip.start(on: appState.serviceNetworks)
            }
        }

        renderPaneHeader(
            id: "macip",
            icon: SystemIconTextures.shared.macip32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Leases...", tooltip: "Open MacIP Leases in AppleTalk Tools") { [self] in
                appState.openMacIPLeasesWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderMacIPBody(width: Float) -> Void {
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Connection:", "Addresses:", "Subnet:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

        BottomDockedLayout("##settings_macip_pane", spacing: 8) { [self] _ in
            PlatinumGroupBox("Gateway Configuration", width: width) { [self] in
                BeginDisabled(macip.isRunning || macip.isStarting) { [self] in
                    renderMacIPConnectionChoice(labelColX: labelColX)
                    if macip.connectsDirectly {
                        let rangeBinding = Binding<String>(
                            get: { macip.directRange },
                            set: { macip.directRange = $0; macip.persistConfig() }
                        )
                        Text("Addresses:").alignTextToFramePadding()
                        SameLine(offsetFromStartX: labelColX)
                        SetNextItemWidth(fieldWidth)
                        InputTextWithHint("##macip_range", hint: "Automatic (DHCP)", text: rangeBinding)
                            .tooltip(
                                "Empty: your network's DHCP server gives each Mac an address. Or give a range that nothing else uses, such as 192.168.1.200-192.168.1.220.",
                                allowWhenDisabled: true
                            )
                    } else {
                        renderMacIPSharedFields(labelColX: labelColX, fieldWidth: fieldWidth)
                    }
                }

                Spacing()
                if macip.connectsDirectly {
                    Caption("Each Mac gets an address of your network, where other computers can reach it. Some Wi-Fi networks don't allow this.")
                } else {
                    let gwIP = macip.gatewayIPDisplay
                    Caption("Gateway \(gwIP) routes to this host (Retro Proxy \(gwIP):\(proxy.effectiveHTTPPort), AFP :548, LPR :515).")
                }
            }

            renderPaneError(macip.errorMessage.isEmpty ? macip.networkWarning : macip.errorMessage)
        } footer: { [self] in
            renderPaneFooter(
                linksPrefix: "Vintage Mac software:",
                links: [
                    ExternalLinkItem(label: "MacTCP", url: "https://macintoshgarden.org/apps/mactcp-206"),
                    ExternalLinkItem(label: "Open Transport", url: "https://macintoshgarden.org/apps/open-transport"),
                ]
            )
        }
    }

    /// Two radio buttons. The browser has no local network to connect to, and so no choice.
    @UIBuilder private func renderMacIPConnectionChoice(labelColX: Float) -> Void {
        #if !os(WASI)
        let choice = Binding<Int32>(
            get: { macip.connectsDirectly ? 1 : 0 },
            set: { macip.connectsDirectly = $0 == 1; macip.persistConfig() }
        )
        Text("Connection:").alignTextToFramePadding()
        SameLine(offsetFromStartX: labelColX)
        RadioButtonInt("Share this computer's connection", value: choice, buttonValue: 0)
        Text("").alignTextToFramePadding()
        SameLine(offsetFromStartX: labelColX)
        RadioButtonInt("Connect directly to the network", value: choice, buttonValue: 1)
        #endif
    }

    /// What is only needed for a network of the gateway's own.
    @UIBuilder private func renderMacIPSharedFields(labelColX: Float, fieldWidth: Float) -> Void {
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

        let gwIP = macip.gatewayIPDisplay
        let proxyPort = proxy.effectiveHTTPPort
        let gatewayTooltip = "Host-local AfterTalk services (Retro Proxy \(gwIP):\(proxyPort), AFP \(gwIP):548, LPR \(gwIP):515) are always reachable at gateway IP \(gwIP)."

        Text("Subnet:").alignTextToFramePadding()
        SameLine(offsetFromStartX: labelColX)
        SetNextItemWidth(subnetW)
        InputText("##macip_subnet", text: subnetBinding)
            .tooltip(gatewayTooltip, allowWhenDisabled: true)
        SameLine(spacing: gap)
        Text("DNS:").alignTextToFramePadding()
        SameLine(spacing: 6)
        SetNextItemWidth(dnsW)
        InputTextWithHint("##macip_dns", hint: "Automatic", text: dnsBinding)
            .tooltip("Leave this empty to use this computer's DNS server, also when it changes.", allowWhenDisabled: true)
    }
}
