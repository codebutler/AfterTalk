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

    private var effectiveMacIPInterface: String {
        let macipInterfaces = appState.printSharingInterfaces
        if !macip.selectedInterface.isEmpty && macipInterfaces.contains(macip.selectedInterface) {
            return macip.selectedInterface
        }
        if !appState.selectedInterfaceName.isEmpty && macipInterfaces.contains(appState.selectedInterfaceName) {
            return appState.selectedInterfaceName
        }
        return macipInterfaces.first ?? ""
    }

    @UIBuilder func renderMacIPHeader(width: Float) -> Void {
        let macipInterfaces = appState.printSharingInterfaces
        let iface = effectiveMacIPInterface

        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if macip.isRunning {
            title = "MacIP Gateway is on."
            let totalBytes = Int64(min(macip.totalBytesRx &+ macip.totalBytesTx, UInt64(Int64.max)))
            let proxySegment = proxy.isHTTPRunning
                ? " · Proxy \(macip.gatewayIPDisplay):\(proxy.effectiveHTTPPort)"
                : ""
            subtitle = "Gateway \(macip.gatewayIPDisplay)\(proxySegment) · \(PlatinumForm.plural(macip.leases.count, "lease")) · \(PlatinumForm.plural(macip.activeConnections, "connection")) · \(Formatters.formatSize(totalBytes))"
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
                subtitle = "Provides TCP/IP access to Classic Macs over AppleTalk."
            }
            let canStart = !macipInterfaces.isEmpty && macip.parsedSubnet != nil && macip.parsedDNS != nil
            control = .stopped(canStart: canStart) { [self] in
                macip.start(
                    availableInterfaces: macipInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )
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
            labels: ["Gateway Name:", "Interface:", "Subnet:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)
        let macipInterfaceItems = appState.printSharingInterfaceItems

        let ifaceBinding = Binding<String>(
            get: { effectiveMacIPInterface },
            set: { newBSD in
                macip.selectedInterface = newBSD
                macip.persistConfig()
            }
        )

        PlatinumGroupBox("Gateway Configuration", width: width) { [self] in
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
                InputText("##macip_dns", text: dnsBinding)
            }

            Spacing()
            let gwIP = macip.gatewayIPDisplay
            let proxyPort = proxy.effectiveHTTPPort
            let hostServicesCaption = proxy.isHTTPRunning
                ? "Gateway \(gwIP) routes to this host · Retro Proxy active at \(gwIP):\(proxyPort) (AFP :548, LPR :515)."
                : "Gateway \(gwIP) routes to this host (Retro Proxy \(gwIP):\(proxyPort), AFP :548, LPR :515)."
            Caption(hostServicesCaption)

            if macip.isRunning {
                Spacing()
                let totalBytes = Int64(min(macip.totalBytesRx &+ macip.totalBytesTx, UInt64(Int64.max)))
                Caption(
                    "Active NAT: \(macip.activeTCPConnections) TCP, \(macip.activeUDPFlows) UDP · Traffic: \(Formatters.formatSize(totalBytes))"
                )
            }
        }

        renderPaneError(macip.errorMessage)

        renderBottomSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "MacTCP", url: "https://macintoshgarden.org/apps/mactcp-206"),
                ExternalLinkItem(label: "Open Transport", url: "https://macintoshgarden.org/apps/open-transport"),
            ]
        )
    }

}
