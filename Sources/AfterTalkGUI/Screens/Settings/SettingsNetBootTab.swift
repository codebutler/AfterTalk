// SettingsNetBootTab.swift
// AfterTalkGUI
//
// Settings Tab 7: Classic Mac & Apple II NetBoot Server:
// - PowerPC Macs: ProxyDHCP BSDP + TFTP + integrated AFP-over-TCP + optional NetBoot 1.0 BOOTP
// - Apple IIgs / IIe: `a2boot` AppleTalk NBP/ATP Stage 0–2 boot-block responder + AFP 1.1/2.0
// Strictly follows Mac OS 8/9 Appearance Manager / Platinum HIG.

import Foundation
import NetBootServer
import SwiftImGui
import CImGui

extension SettingsScreen {
    // MARK: - Pane 7: NetBoot Server

    private var effectiveNetBootApple2Interface: String {
        let interfaces = appState.printSharingInterfaces
        if !netBoot.apple2Interface.isEmpty && interfaces.contains(netBoot.apple2Interface) {
            return netBoot.apple2Interface
        }
        if !appState.selectedInterfaceName.isEmpty && interfaces.contains(appState.selectedInterfaceName) {
            return appState.selectedInterfaceName
        }
        return interfaces.first ?? ""
    }

    @UIBuilder func renderNetBootHeader(width: Float) -> Void {
        let interfaces = appState.printSharingInterfaces
        let a2Iface = effectiveNetBootApple2Interface

        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if netBoot.isRunning {
            title = "NetBoot Server is on."
            let totalBoots = Int(min(netBoot.tftpTransfersCompleted &+ netBoot.apple2CompletedBoots, UInt64(Int.max)))
            subtitle = "\(netBoot.statusMessage) · \(PlatinumForm.plural(totalBoots, "boot"))"
            control = .running { [self] in netBoot.stop() }
        } else if netBoot.isStarting {
            title = "Starting NetBoot Server..."
            subtitle = "Binding enabled PowerPC BSDP/TFTP and/or Apple II a2boot responders..."
            control = .starting { [self] in netBoot.stop() }
        } else {
            title = "NetBoot Server is off."
            subtitle = "Boots New World PowerPC Macs (BSDP/TFTP) and Apple IIgs/IIe (a2boot ATP + AFP)."
            control = .stopped(canStart: netBoot.canStart) { [self] in
                netBoot.start(
                    availableInterfaces: interfaces,
                    useXPC: appState.shouldUseHelper(forInterface: a2Iface)
                )
            }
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
        let tabInnerWidth = max(320, width - 24)
        let locked = netBoot.isRunning || netBoot.isStarting

        PlatinumTabView(
            "##settings_netboot_tabs",
            tabs: ["PowerPC Macs", "Apple IIgs / IIe"],
            selection: netBoot.$selectedModeTab,
            width: width,
            height: -2
        ) { [self] in
            switch netBoot.selectedModeTab {
            case 0:
                renderNetBootPowerPCTab(innerWidth: tabInnerWidth, locked: locked)
            default:
                renderNetBootApple2Tab(innerWidth: tabInnerWidth, locked: locked)
            }
        }
    }

    // MARK: - Sub-Tab 0: PowerPC Macs (BSDP ProxyDHCP + TFTP + AFP-TCP + Optional NetBoot 1.0)

    @UIBuilder private func renderNetBootPowerPCTab(innerWidth: Float, locked: Bool) -> Void {
        let boxInnerWidth: Float = innerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Images Folder:", "Server IP:", "Ports (UDP/TCP):", "IP Range:", "MAC=IP List:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)

        BeginDisabled(locked) { [self] in
            let enablePPCBinding = Binding<Bool>(
                get: { netBoot.enablePowerPCNetBoot },
                set: { netBoot.enablePowerPCNetBoot = $0; netBoot.persistConfig() }
            )
            Checkbox("Enable PowerPC NetBoot (ProxyDHCP BSDP + TFTP + AFP)", value: enablePPCBinding)
        }
        Spacing()

        let ppcDisabled = locked || !netBoot.enablePowerPCNetBoot

        // Group 1: Boot Server configuration (ProxyDHCP BSDP + TFTP + AFP)
        PlatinumGroupBox("Boot Server (ProxyDHCP BSDP + TFTP + AFP)", width: innerWidth) { [self] in
            let chooseW: Float = 76
            let rescanW: Float = 66
            let folderFieldW = max(120, fieldWidth - chooseW - rescanW - 12)

            BeginDisabled(ppcDisabled) { [self] in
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

            BeginDisabled(ppcDisabled) { [self] in
                let nameLabelW = UI.calcTextSize("Name:").x
                let ipFieldW: Float = 124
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
                SetNextItemWidth(50)
                InputText("##netboot_bsdp_port", text: bsdpPortBinding)
                SameLine(spacing: 10)
                Caption("TFTP:").alignTextToFramePadding()
                SameLine(spacing: 4)
                SetNextItemWidth(50)
                InputText("##netboot_tftp_port", text: tftpPortBinding)
                SameLine(spacing: 10)
                Checkbox("AFP:", value: startAFPBinding)
                SameLine(spacing: 4)
                BeginDisabled(!netBoot.startAFPServer) {
                    SetNextItemWidth(50)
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
        let nbEmptyReserve: Float = netBoot.discoveredImages.isEmpty ? 18 : 0
        let nb1Reserve: Float = netBoot.enableNetBoot1 ? 142 : 70
        let nbErrorReserve: Float = netBoot.errorMessage.isEmpty ? 0 : 24
        let nbImagesTableH = max(68, (UI.contentRegionAvail.y - 60 - nbEmptyReserve - nb1Reserve - nbErrorReserve).rounded(.down))

        PlatinumGroupBox("NetBoot Images", width: innerWidth) { [self] in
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
        PlatinumGroupBox("Classic NetBoot 1.0 BOOTP (macnc — 1999 B&W G3 / Early iMac G3)", width: innerWidth) { [self] in
            BeginDisabled(ppcDisabled) { [self] in
                let nb1Binding = Binding<Bool>(
                    get: { netBoot.enableNetBoot1 },
                    set: { netBoot.enableNetBoot1 = $0; netBoot.persistConfig() }
                )
                Checkbox("Enable filtered NetBoot 1.0 BOOTP responder (off by default)", value: nb1Binding)

                if netBoot.enableNetBoot1 {
                    let maskLabelW = UI.calcTextSize("Mask:").x
                    let maskFieldW: Float = 110
                    let rangeFieldW = max(110, fieldWidth - maskLabelW - maskFieldW - 18)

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

        let summaryText: String = {
            if netBoot.isRunning && netBoot.enablePowerPCNetBoot {
                let sentText = Formatters.formatSize(Int64(min(netBoot.tftpBytesSent, UInt64(Int64.max))))
                return "BSDP: \(netBoot.bsdpListCount) LIST, \(netBoot.bsdpSelectCount) SELECT · TFTP: \(PlatinumForm.plural(Int(min(netBoot.tftpTransfersCompleted, UInt64(Int.max))), "transfer")) (\(sentText)) · AFP: \(PlatinumForm.plural(netBoot.afpConnectedClients, "session"))"
            }
            return "Hold 'N' at startup on a New World PowerPC Mac to NetBoot."
        }()
        Caption(summaryText, wrapped: true)

        renderPaneError(netBoot.errorMessage)
    }

    // MARK: - Sub-Tab 1: Apple IIgs / Apple IIe (a2boot over AppleTalk ATP + AFP 1.1/2.0)

    @UIBuilder private func renderNetBootApple2Tab(innerWidth: Float, locked: Bool) -> Void {
        let boxInnerWidth: Float = innerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Boot Folder:", "Interface:", "NBP Name:", "AFP Volume:", "Volume Folder:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)
        let interfaceItems = appState.printSharingInterfaceItems

        BeginDisabled(locked) { [self] in
            let enableA2Binding = Binding<Bool>(
                get: { netBoot.enableApple2 },
                set: { netBoot.enableApple2 = $0; netBoot.persistConfig() }
            )
            Checkbox("Enable Apple IIgs / Apple IIe NetBoot (a2boot over AppleTalk ATP)", value: enableA2Binding)
        }
        Spacing()

        let a2Disabled = locked || !netBoot.enableApple2

        // Group 1: a2boot AppleTalk Boot Responder & AFP 1.1/2.0 ProDOS Volume
        PlatinumGroupBox("Apple II Boot Server (a2boot NBP/ATP + AFP 1.1/2.0)", width: innerWidth) { [self] in
            let chooseW: Float = 76
            let rescanW: Float = 66
            let folderFieldW = max(120, fieldWidth - chooseW - rescanW - 12)

            BeginDisabled(a2Disabled) { [self] in
                let bootDirBinding = Binding<String>(
                    get: { netBoot.apple2BootDirectory },
                    set: { netBoot.apple2BootDirectory = $0; netBoot.persistConfig() }
                )
                Text("Boot Folder:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(folderFieldW)
                InputText("##netboot_a2_dir", text: bootDirBinding)
                SameLine(spacing: 6)
                Button("Choose...##netboot_a2_choose", size: ImVec2(chooseW, 0)) { [self] in
                    appState.chooseNetBootApple2BootDirectory()
                }
            }
            SameLine(spacing: 6)
            Button("Rescan##netboot_a2_rescan", size: ImVec2(rescanW, 0)) { [self] in
                netBoot.rescanImages()
            }

            BeginDisabled(a2Disabled) { [self] in
                // AppleTalk Interface picker (EtherTalk, LToUDP, TashTalk LocalTalk)
                let ifaceBinding = Binding<String>(
                    get: { effectiveNetBootApple2Interface },
                    set: { newBSD in
                        netBoot.apple2Interface = newBSD
                        netBoot.persistConfig()
                    }
                )
                Text("Interface:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                NetworkInterfacePicker(
                    "##netboot_a2_iface",
                    items: interfaceItems,
                    selectedBSDName: ifaceBinding,
                    width: fieldWidth
                )

                // NBP Server Name + Zone + Socket
                let zoneLabelW = UI.calcTextSize("Zone:").x
                let sockLabelW = UI.calcTextSize("Socket:").x
                let zoneW: Float = 84
                let sockW: Float = 42
                let nameW = max(110, fieldWidth - zoneLabelW - sockLabelW - zoneW - sockW - 36)

                let nameBinding = Binding<String>(
                    get: { netBoot.serverName },
                    set: { netBoot.serverName = $0; netBoot.persistConfig() }
                )
                let zoneBinding = Binding<String>(
                    get: { netBoot.apple2Zone },
                    set: { netBoot.apple2Zone = $0; netBoot.persistConfig() }
                )
                let sockBinding = Binding<String>(
                    get: { netBoot.apple2SocketText },
                    set: { netBoot.apple2SocketText = String($0.filter(\.isNumber).prefix(3)); netBoot.persistConfig() }
                )

                Text("NBP Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(nameW)
                InputText("##netboot_a2_name", text: nameBinding)
                SameLine(spacing: 10)
                Text("Zone:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(zoneW)
                InputText("##netboot_a2_zone", text: zoneBinding)
                SameLine(spacing: 10)
                Text("Socket:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(sockW)
                InputText("##netboot_a2_socket", text: sockBinding)

                // Paired AppleTalk AFP 1.1/2.0 server with ProDOS metadata & HasConfigInfo
                let enableAFPBinding = Binding<Bool>(
                    get: { netBoot.apple2EnableAFP },
                    set: { netBoot.apple2EnableAFP = $0; netBoot.persistConfig() }
                )
                Checkbox("Pair AppleTalk AFP 1.1/2.0 startup volume (ProDOS Info + HasConfigInfo)", value: enableAFPBinding)

                BeginDisabled(!netBoot.apple2EnableAFP) { [self] in
                    let volNameBinding = Binding<String>(
                        get: { netBoot.apple2AFPVolumeName },
                        set: { netBoot.apple2AFPVolumeName = String($0.prefix(27)); netBoot.persistConfig() }
                    )
                    let guestBinding = Binding<Bool>(
                        get: { netBoot.apple2AFPAllowGuest },
                        set: { netBoot.apple2AFPAllowGuest = $0; netBoot.persistConfig() }
                    )
                    let volDirBinding = Binding<String>(
                        get: { netBoot.apple2AFPVolumeDirectory },
                        set: { netBoot.apple2AFPVolumeDirectory = $0; netBoot.persistConfig() }
                    )

                    Text("AFP Volume:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    let guestW = UI.calcTextSize("Allow Guest").x + 30
                    SetNextItemWidth(max(130, fieldWidth - guestW - 10))
                    InputText("##netboot_a2_volname", text: volNameBinding)
                    SameLine(spacing: 10)
                    Checkbox("Allow Guest", value: guestBinding)

                    let volFieldW = max(120, fieldWidth - chooseW - 6)
                    Text("Volume Folder:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(volFieldW)
                    InputTextWithHint("##netboot_a2_voldir", hint: "Default: <Boot Folder>/A2FILES or <Boot Folder>", text: volDirBinding)
                    SameLine(spacing: 6)
                    Button("Choose...##netboot_a2_volchoose", size: ImVec2(chooseW, 0)) { [self] in
                        appState.chooseNetBootApple2VolumeDirectory()
                    }
                }
            }
        }

        Spacing()

        // Group 2: Discovered Stage 0–2 Apple II Boot Files
        let a2ErrorReserve: Float = netBoot.errorMessage.isEmpty ? 0 : 24
        let a2TableH = max(86, (UI.contentRegionAvail.y - 68 - a2ErrorReserve).rounded(.down))
        let filesByKind = Dictionary(uniqueKeysWithValues: netBoot.apple2BootFiles.map { ($0.kind, $0) })

        PlatinumGroupBox("Stage 0–2 Boot Block Files (NBP Types)", width: innerWidth) {
            ListFontScope {
                Table(
                    "##netboot_a2_files_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, a2TableH)
                ) {
                    TableSetupColumn("Boot Stage", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.25)
                    TableSetupColumn("NBP Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.23)
                    TableSetupColumn("File", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                    TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.18)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let allKinds = A2BootFileKind.allCases
                    ForEachIndex(0..<allKinds.count) { i in
                        let kind = allKinds[i]
                        let found = filesByKind[kind]
                        TableNextRow()

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.document16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Text(kind.stageLabel)

                        TableNextColumn()
                        Text(kind.nbpType)

                        TableNextColumn()
                        Text(found?.fileName ?? kind.displayName)

                        TableNextColumn()
                        if let found {
                            let sz = Formatters.formatSize(Int64(min(found.sizeBytes, UInt64(Int64.max))))
                            Text("\(found.blockCount) blk · \(sz)")
                        } else {
                            TextDisabled("Missing")
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Caption(
                "Place 'ProDOS16 Boot Blocks', 'Apple //e Boot Blocks' (or 'Apple :2f:2fe Boot Blocks'), and 'ProDOS16 Image' in the Boot Folder.",
                wrapped: true
            )
        }

        Spacing()

        let a2SummaryText: String = {
            if netBoot.apple2Running {
                let nbpText = netBoot.apple2RegisteredNBPTypes.isEmpty
                    ? "no NBP names"
                    : netBoot.apple2RegisteredNBPTypes.joined(separator: ", ")
                let sentText = Formatters.formatSize(Int64(min(netBoot.apple2BytesServed, UInt64(Int64.max))))
                return "a2boot \(netBoot.apple2BoundAddress) (\(nbpText)) · \(netBoot.apple2BlocksServed) blocks (\(sentText)) · AFP: \(PlatinumForm.plural(netBoot.apple2AFPConnectedClients, "session"))"
            }
            return "Set Startup Slot to AppleTalk on an Apple IIgs or Apple IIe Workstation Card to NetBoot."
        }()
        Caption(a2SummaryText, wrapped: true)

        renderPaneError(netBoot.errorMessage)
    }
}
