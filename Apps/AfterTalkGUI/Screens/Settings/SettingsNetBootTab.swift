// SettingsNetBootTab.swift
// AfterTalkGUI
//
// Settings Tab 7: Classic Mac NetBoot Server (ProxyDHCP BSDP + TFTP + integrated AFPServer,
// plus optional strictly-filtered NetBoot 1.0 BOOTP for 1999 B&W G3 / early iMac G3).
// Strictly follows Mac OS 8/9 Appearance Manager / Platinum HIG.

import Foundation
import NetBootServer
import SwiftImGui
import CImGui

extension SettingsScreen {
    // MARK: - Pane 7: NetBoot Server

    @UIBuilder func renderNetBootHeader(width: Float) -> Void {
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if netBoot.isRunning {
            title = "NetBoot Server is on."
            subtitle = "\(netBoot.statusMessage) · \(PlatinumForm.plural(netBoot.discoveredImages.count, "image")) · \(PlatinumForm.plural(Int(min(netBoot.tftpTransfersCompleted, UInt64(Int.max))), "boot"))"
            control = .running { [self] in netBoot.stop() }
        } else if netBoot.isStarting {
            title = "Starting NetBoot Server..."
            subtitle = "Binding BSDP/BOOTP, TFTP, and AFP-over-TCP..."
            control = .starting { [self] in netBoot.stop() }
        } else {
            title = "NetBoot Server is off."
            subtitle = "Boots New World PowerPC Macs (hold N) via ProxyDHCP BSDP, TFTP, and AFP."
            control = .stopped(canStart: netBoot.canStart) { [self] in netBoot.start() }
        }

        renderPaneHeader(
            id: "netboot",
            icon: SystemIconTextures.shared.volume32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open NetBoot Activity") { [self] in
                appState.openNetBootActivityWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderNetBootBody(width: Float) -> Void {
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Images Folder:", "Server IP:", "Ports (UDP/TCP):", "IP Range:", "MAC=IP List:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)
        let locked = netBoot.isRunning || netBoot.isStarting

        // Group 1: Boot Server configuration (ProxyDHCP BSDP + TFTP + AFP)
        PlatinumGroupBox("Boot Server (ProxyDHCP BSDP + TFTP + AFP)", width: width) { [self] in
            // Images folder row with Choose... and Rescan buttons
            let chooseW: Float = 76
            let rescanW: Float = 66
            let folderFieldW = max(120, fieldWidth - chooseW - rescanW - 12)

            BeginDisabled(locked) { [self] in
                let dirBinding = Binding<String>(
                    get: { netBoot.imagesDirectory },
                    set: { netBoot.imagesDirectory = $0; netBoot.persistConfig() }
                )
                Text("Images Folder:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(folderFieldW)
                InputText("##netboot_images_dir", text: dirBinding)
                SameLine(spacing: 6)
                Button("Choose...##netboot_choose", size: ImVec2(chooseW, 0)) { [self] in
                    appState.chooseNetBootImagesDirectory()
                }
            }
            SameLine(spacing: 6)
            Button("Rescan##netboot_rescan", size: ImVec2(rescanW, 0)) { [self] in
                netBoot.rescanImages()
            }

            BeginDisabled(locked) { [self] in
                // Server IP + Server Name row
                let nameLabelW = UI.calcTextSize("Name:").x
                let ipFieldW: Float = 128
                let nameFieldW = max(100, fieldWidth - ipFieldW - nameLabelW - 18)

                let ipBinding = Binding<String>(
                    get: { netBoot.serverIPText },
                    set: { netBoot.serverIPText = $0; netBoot.persistConfig() }
                )
                let nameBinding = Binding<String>(
                    get: { netBoot.serverName },
                    set: { netBoot.serverName = $0; netBoot.persistConfig() }
                )

                Text("Server IP:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(ipFieldW)
                InputText("##netboot_server_ip", text: ipBinding)
                SameLine(spacing: 12)
                Text("Name:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(nameFieldW)
                InputText("##netboot_server_name", text: nameBinding)

                // Ports row (BSDP UDP 67, TFTP UDP 69, AFP TCP 548 + toggle)
                let bsdpPortBinding = Binding<String>(
                    get: { netBoot.bsdpPortText },
                    set: { netBoot.bsdpPortText = String($0.filter(\.isNumber).prefix(5)); netBoot.persistConfig() }
                )
                let tftpPortBinding = Binding<String>(
                    get: { netBoot.tftpPortText },
                    set: { netBoot.tftpPortText = String($0.filter(\.isNumber).prefix(5)); netBoot.persistConfig() }
                )
                let afpPortBinding = Binding<String>(
                    get: { netBoot.afpPortText },
                    set: { netBoot.afpPortText = String($0.filter(\.isNumber).prefix(5)); netBoot.persistConfig() }
                )
                let startAFPBinding = Binding<Bool>(
                    get: { netBoot.startAFPServer },
                    set: { netBoot.startAFPServer = $0; netBoot.persistConfig() }
                )

                Text("Ports (UDP/TCP):").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                Caption("BSDP:").alignTextToFramePadding()
                SameLine(spacing: 4)
                SetNextItemWidth(52)
                InputText("##netboot_bsdp_port", text: bsdpPortBinding)
                SameLine(spacing: 10)
                Caption("TFTP:").alignTextToFramePadding()
                SameLine(spacing: 4)
                SetNextItemWidth(52)
                InputText("##netboot_tftp_port", text: tftpPortBinding)
                SameLine(spacing: 10)
                Checkbox("AFP:", value: startAFPBinding)
                SameLine(spacing: 4)
                BeginDisabled(!netBoot.startAFPServer) {
                    SetNextItemWidth(52)
                    InputText("##netboot_afp_port", text: afpPortBinding)
                }
            }

            if netBoot.hasPrivilegedPort {
                Caption(
                    "Note: UDP ports 67 & 69 require sudo/root privileges. ProxyDHCP always sets yiaddr=0.0.0.0 so your LAN DHCP server is untouched.",
                    wrapped: true
                )
            } else {
                Caption(
                    "ProxyDHCP BSDP always sets yiaddr=0.0.0.0 so your existing LAN DHCP server is never disrupted.",
                    wrapped: true
                )
            }
        }

        Spacing()

        // Group 2: Discovered NetBoot Images (.nbi / Mac OS ROM + .img)
        let nbEmptyReserve: Float = netBoot.discoveredImages.isEmpty ? 20 : 0
        let nb1Reserve: Float = netBoot.enableNetBoot1 ? 156 : 78
        let nbErrorReserve: Float = netBoot.errorMessage.isEmpty ? 0 : 24
        // NetBoot Images box chrome (~34) + NetBoot 1.0 box + summary caption (~26) + spacings (~20)
        let nbImagesTableH = max(78, (UI.contentRegionAvail.y - 80 - nbEmptyReserve - nb1Reserve - nbErrorReserve).rounded(.down))

        PlatinumGroupBox("NetBoot Images", width: width) { [self] in
            ListFontScope { [self] in
                Table(
                    "##netboot_images_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, nbImagesTableH)
                ) { [self] in
                    TableSetupColumn("Image Name", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                    TableSetupColumn("Kind / Arch", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.22)
                    TableSetupColumn("Booter / System", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                    TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.10)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let images = netBoot.discoveredImages
                    ForEachIndex(0..<images.count) { i in
                        let img = images[i]
                        TableNextRow()

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.volume16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Text(img.name)

                        TableNextColumn()
                        let kindText = img.id.kind?.displayName ?? "Mac OS 9"
                        Text("\(kindText) (\(img.architecture))")

                        TableNextColumn()
                        let sysSize = Formatters.formatSize(Int64(min(img.systemImageSizeBytes, UInt64(Int64.max))))
                        Text("\(img.folderName) · \(sysSize)")

                        TableNextColumn()
                        Text(img.isDefault ? "Default" : (img.isEnabled ? "Ready" : "Off"))
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            if netBoot.discoveredImages.isEmpty {
                Caption("No .nbi bundles or 'Mac OS ROM' + '*.img' sets found in the selected folder.")
            }
        }

        Spacing()

        // Group 3: Optional Classic NetBoot 1.0 BOOTP (macnc) — Disabled by default
        PlatinumGroupBox("Classic NetBoot 1.0 BOOTP (macnc — 1999 B&W G3 / Early iMac G3)", width: width) { [self] in
            BeginDisabled(locked) { [self] in
                let nb1Binding = Binding<Bool>(
                    get: { netBoot.enableNetBoot1 },
                    set: { netBoot.enableNetBoot1 = $0; netBoot.persistConfig() }
                )
                Checkbox("Enable filtered NetBoot 1.0 BOOTP responder (off by default)", value: nb1Binding)

                if netBoot.enableNetBoot1 {
                    let maskLabelW = UI.calcTextSize("Mask:").x
                    let maskFieldW: Float = 114
                    let rangeFieldW = max(120, fieldWidth - maskLabelW - maskFieldW - 18)

                    let rangeBinding = Binding<String>(
                        get: { netBoot.netBoot1RangeText },
                        set: { netBoot.netBoot1RangeText = $0; netBoot.persistConfig() }
                    )
                    let maskBinding = Binding<String>(
                        get: { netBoot.netBoot1MaskText },
                        set: { netBoot.netBoot1MaskText = $0; netBoot.persistConfig() }
                    )
                    let resBinding = Binding<String>(
                        get: { netBoot.netBoot1ReservationsText },
                        set: { netBoot.netBoot1ReservationsText = $0; netBoot.persistConfig() }
                    )

                    Text("IP Range:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(rangeFieldW)
                    InputTextWithHint("##netboot1_range", hint: "e.g. 192.168.1.240-192.168.1.249", text: rangeBinding)
                    SameLine(spacing: 12)
                    Text("Mask:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(maskFieldW)
                    InputText("##netboot1_mask", text: maskBinding)

                    Text("MAC=IP List:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(fieldWidth)
                    InputTextWithHint("##netboot1_reservations", hint: "00:05:02:8a:14:c2=192.168.1.241, ...", text: resBinding)
                }
            }

            if netBoot.enableNetBoot1 {
                Caption(
                    "Safety: Strictly ignores non-Apple DHCP/BOOTP traffic. Configure only a non-overlapping IP range or MAC reservations outside your router's DHCP pool.",
                    wrapped: true
                )
            } else {
                Caption(
                    "Disabled by default for LAN safety. Only needed for 1999 B&W G3 / early iMac G3 Open Firmware lacking BSDP.",
                    wrapped: true
                )
            }
        }

        Spacing()

        // Compact 1-line runtime status summary (Monitor window button lives in the consistent top header)
        let summaryText: String = {
            if netBoot.isRunning {
                let sentText = Formatters.formatSize(Int64(min(netBoot.tftpBytesSent, UInt64(Int64.max))))
                return "BSDP: \(netBoot.bsdpListCount) LIST, \(netBoot.bsdpSelectCount) SELECT · TFTP: \(PlatinumForm.plural(Int(min(netBoot.tftpTransfersCompleted, UInt64(Int.max))), "transfer")) (\(sentText)) · AFP: \(PlatinumForm.plural(netBoot.afpConnectedClients, "session"))"
            }
            return "Hold 'N' at startup on a New World PowerPC Mac to NetBoot."
        }()
        Caption(summaryText, wrapped: true)

        renderPaneError(netBoot.errorMessage)
    }
}
