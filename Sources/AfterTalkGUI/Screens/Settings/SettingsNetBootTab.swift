// SettingsNetBootTab.swift
// AfterTalkGUI
//
// Settings Tab 7: Classic Mac & Apple II NetBoot Server:
// - PowerPC Macs: ProxyDHCP BSDP + TFTP + integrated AFP-over-TCP + optional NetBoot 1.0 BOOTP
// - Apple IIgs / IIe: `a2boot` AppleTalk NBP/ATP Stage 0–2 boot-block responder + AFP 1.1/2.0
// Strictly follows Mac OS 8/9 Appearance Manager / Platinum HIG.

import Foundation
import NetBootServer
import Utilities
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
            let totalBoots = Int(min(netBoot.tftpTransfersCompleted &+ netBoot.apple2CompletedBoots, UInt64(Int.max)))
            subtitle = "\(netBoot.statusMessage), \(PlatinumForm.plural(totalBoots, "boot"))"
            control = .running { [self] in netBoot.stop() }
        } else if netBoot.isStarting {
            title = "Starting NetBoot Server..."
            subtitle = "Binding enabled PowerPC BSDP/TFTP and/or Apple II a2boot responders..."
            control = .starting { [self] in netBoot.stop() }
        } else {
            title = "NetBoot Server is off."
            subtitle = "Boots New World PowerPC Macs (BSDP/TFTP) and Apple IIgs/IIe (a2boot ATP + AFP)."
            control = .stopped(canStart: netBoot.canStart) { [self] in
                netBoot.start(on: appState.serviceNetworks)
            }
        }

        renderPaneHeader(
            id: "netboot",
            icon: SystemIconTextures.shared.volume32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open NetBoot Activity") { [self] in
                appState.openActivityWindow(of: appState.netBootService)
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
            labels: ["Server IP:", "Ports (UDP/TCP):", "IP Range:", "Reservations:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)
        let imgLabelColX = PlatinumForm.labelColumnX(
            labels: ["Images Folder:"],
            startX: 0,
            gap: 10
        )
        let imgFieldWidth = max(140, boxInnerWidth - imgLabelColX)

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
        renderNetBootServer(width: innerWidth, labelColX: labelColX, disabled: ppcDisabled)

        Spacing()

        // Group 2: Optional Classic NetBoot 1.0 BOOTP (macnc) — Disabled by default
        renderNetBoot1(width: innerWidth, labelColX: labelColX, fieldWidth: fieldWidth, disabled: ppcDisabled)

        Spacing()

        // Group 3: Discovered NetBoot Images (.nbi / Mac OS ROM + .img) — stretches cleanly to fill remaining height
        let nbEmptyCaption = "No .nbi bundles or 'Mac OS ROM' + '*.img' sets found in the selected folder."

        BottomDockedLayout("##netboot_ppc_pane", spacing: 8, minContentHeight: 120) { [self] boxAvailH in
            PlatinumGroupBox("NetBoot Images", width: innerWidth, height: boxAvailH) { [self] in
                let chooseW: Float = 76
                let rescanW: Float = 66
                let folderFieldW = max(120, imgFieldWidth - chooseW - rescanW - 12)

                BeginDisabled(ppcDisabled) { [self] in
                    let dirBinding = Binding<String>(
                        get: { netBoot.imagesDirectory },
                        set: { netBoot.imagesDirectory = $0; netBoot.persistConfig() }
                    )
                    Text("Images Folder:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: imgLabelColX)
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

                Spacing()

                BottomDockedLayout(
                    "##netboot_ppc_images",
                    spacing: 4,
                    minContentHeight: 68,
                    anchorFooterToBottom: false
                ) { [self] nbImagesTableH in
                    ListTable(
                        "##netboot_images_table",
                        columns: 4,
                        size: ImVec2(boxInnerWidth, nbImagesTableH)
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
                            Text("\(img.folderName), \(sysSize)")

                            TableNextColumn()
                            Text(img.isDefault ? "Default" : (img.isEnabled ? "Ready" : "Off"))
                        }
                    }
                } footer: { [self] in
                    if netBoot.discoveredImages.isEmpty {
                        Caption(nbEmptyCaption, wrapped: true)
                    }
                }
            }
        } footer: { [self] in
            renderPaneFooter(
                error: netBoot.errorMessage,
                linksPrefix: "NetBoot images:",
                links: [
                    ExternalLinkItem(
                        label: "NetBoot for Mac OS 9",
                        url: "https://macintoshgarden.org/apps/mac-os-x-netinstall-images-and-software-updates"
                    ),
                    ExternalLinkItem(
                        label: "Mac OS X Server 1.x (NetBoot 1.0)",
                        url: "https://macintoshgarden.org/apps/mac-os-x-server-12v3"
                    ),
                ]
            )
        }

        renderNetBootReservationsModal(locked: ppcDisabled)
    }

    @UIBuilder private func renderNetBootServer(width innerWidth: Float, labelColX: Float, disabled ppcDisabled: Bool) -> Void {
        PlatinumGroupBox("Boot Server (ProxyDHCP BSDP + TFTP + AFP)", width: innerWidth) { [self] in
            BeginDisabled(ppcDisabled) { [self] in
                let ipFieldW: Float = 124

                let ipBinding = Binding<String>(
                    get: { netBoot.serverIPText },
                    set: { netBoot.serverIPText = $0; netBoot.persistConfig() }
                )

                Text("Server IP:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(ipFieldW)
                InputText("##netboot_server_ip", text: ipBinding)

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
    }

    @UIBuilder private func renderNetBoot1(width innerWidth: Float, labelColX: Float, fieldWidth: Float, disabled ppcDisabled: Bool) -> Void {
        let nb1Caption = netBoot.enableNetBoot1
            ? "Strictly ignores non-Apple DHCP/BOOTP traffic. Configure only a non-overlapping IP range or MAC reservations outside your router's DHCP pool."
            : "Disabled by default for LAN safety. Only needed for 1999 B&W G3 / early iMac G3 Open Firmware lacking BSDP."

        PlatinumGroupBox("Classic NetBoot 1.0 BOOTP (macnc — 1999 B&W G3 / Early iMac G3)", width: innerWidth) { [self] in
            BeginDisabled(ppcDisabled) { [self] in
                let nb1Binding = Binding<Bool>(
                    get: { netBoot.enableNetBoot1 },
                    set: { netBoot.enableNetBoot1 = $0; netBoot.persistConfig() }
                )
                Checkbox("Enable filtered NetBoot 1.0 BOOTP responder (off by default)", value: nb1Binding)

                if netBoot.enableNetBoot1 {
                    let rangeParts = NetBoot1IPRange.splitRangeText(netBoot.netBoot1RangeText)
                    let startIPBinding = Binding<String>(
                        get: { rangeParts.start },
                        set: { newStart in
                            netBoot.netBoot1RangeText = NetBoot1IPRange.joinRangeText(start: newStart, end: rangeParts.end)
                            netBoot.persistConfig()
                        }
                    )
                    let endIPBinding = Binding<String>(
                        get: { rangeParts.end },
                        set: { newEnd in
                            netBoot.netBoot1RangeText = NetBoot1IPRange.joinRangeText(start: rangeParts.start, end: newEnd)
                            netBoot.persistConfig()
                        }
                    )

                    let cidrPrefixes = Array(8...30)
                    let cidrItems = cidrPrefixes.map { "/\($0)" }
                    let currentPrefix = NetBootIPv4(string: netBoot.netBoot1MaskText)?.cidrPrefixLength ?? 24
                    let clampedPrefix = min(max(currentPrefix, 8), 30)
                    let maskCIDRBinding = Binding<Int32>(
                        get: { Int32(clampedPrefix - 8) },
                        set: { newIdx in
                            let idx = min(max(Int(newIdx), 0), cidrPrefixes.count - 1)
                            if let maskIP = NetBootIPv4(cidrPrefixLength: cidrPrefixes[idx]) {
                                netBoot.netBoot1MaskText = maskIP.description
                                netBoot.persistConfig()
                            }
                        }
                    )

                    let maskLabelW = UI.calcTextSize("Mask:").x
                    let maskComboW: Float = 66
                    let dashW = UI.calcTextSize("–").x
                    let ipFieldW = max(96, ((fieldWidth - maskLabelW - maskComboW - dashW - 28) * 0.5).rounded(.down))

                    Text("IP Range:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(ipFieldW)
                    InputTextWithHint("##netboot1_range_start", hint: "172.29.84.200", text: startIPBinding)
                    SameLine(spacing: 5)
                    Text("–").alignTextToFramePadding()
                    SameLine(spacing: 5)
                    SetNextItemWidth(ipFieldW)
                    InputTextWithHint("##netboot1_range_end", hint: "172.29.84.219", text: endIPBinding)
                    SameLine(spacing: 12)
                    Text("Mask:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    Combo("##netboot1_mask_cidr", currentItem: maskCIDRBinding, items: cidrItems)
                        .itemWidth(maskComboW)

                    let resCount = netBoot.staticReservationsList.count
                    let resSummary = resCount == 0 ? "None" : PlatinumForm.plural(resCount, "static reservation")
                    Text("Reservations:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    Text(resSummary).alignTextToFramePadding()
                    SameLine(spacing: 12)
                    Button("Edit...##netboot1_res_edit", size: ImVec2(72, 0)) { [self] in
                        netBoot.openReservationsModal()
                    }
                }
            }

            Caption(nb1Caption, wrapped: true)
        }
    }

    // MARK: - NetBoot 1.0 Static Reservations Modal

    @UIBuilder private func renderNetBootReservationsModal(locked: Bool) -> Void {
        OpenPopupTrigger("NetBoot Static Reservations###netboot1_reservations_modal", trigger: netBoot.$showReservationsModal)
        PopupModal(
            "NetBoot Static Reservations###netboot1_reservations_modal",
            onDismiss: { [self] in
                netBoot.showReservationsModal = false
                netBoot.reservationModalError = ""
            }
        ) { [self] in
            let modalW: Float = 440
            let entries = netBoot.staticReservationsList

            ListTable(
                "##netboot1_res_table",
                columns: 2,
                size: ImVec2(modalW, 136)
            ) { [self] in
                TableSetupColumn("MAC Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.54)
                TableSetupColumn("IP Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.46)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                ForEachIndex(0..<entries.count) { i in
                    let entry = entries[i]
                    let isSelected = (netBoot.selectedReservationIndex == Int32(i))
                    let rowTextCol = UI.platinumRowTextColor(selected: isSelected)
                    ListTableRow(selected: isSelected)

                    TableNextColumn()
                    Selectable(
                        "\(entry.mac)##nb1_res_row_\(i)",
                        selected: .constant(isSelected),
                        flags: ImGuiSelectableFlags(
                            ImGuiSelectableFlags_SpanAllColumns.rawValue |
                            ImGuiSelectableFlags_AllowOverlap.rawValue |
                            ImGuiSelectableFlags_NoAutoClosePopups.rawValue
                        )
                    ) {
                        netBoot.selectedReservationIndex = Int32(i)
                    }
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                    .styleColor(ImGuiCol(ImGuiCol_Header.rawValue), ImVec4(0, 0, 0, 0))
                    .styleColor(ImGuiCol(ImGuiCol_HeaderHovered.rawValue), ImVec4(0, 0, 0, 0))
                    .styleColor(ImGuiCol(ImGuiCol_HeaderActive.rawValue), ImVec4(0, 0, 0, 0))

                    TableNextColumn()
                    Text(entry.ip)
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), rowTextCol)
                }
            }

            Spacing()

            BeginDisabled(locked) { [self] in
                let macLabelW = UI.calcTextSize("MAC:").x
                let ipLabelW = UI.calcTextSize("IP:").x
                let addBtnW: Float = 66
                let remW = max(180, modalW - macLabelW - ipLabelW - addBtnW - 26)
                let macFieldW = (remW * 0.54).rounded(.down)
                let ipFieldW = max(84, remW - macFieldW)

                Text("MAC:").alignTextToFramePadding()
                SameLine(spacing: 4)
                SetNextItemWidth(macFieldW)
                InputTextWithHint("##nb1_res_draft_mac", hint: "00:05:02:8a:14:c2", text: netBoot.$draftReservationMAC)
                SameLine(spacing: 10)
                Text("IP:").alignTextToFramePadding()
                SameLine(spacing: 4)
                SetNextItemWidth(ipFieldW)
                InputTextWithHint("##nb1_res_draft_ip", hint: "172.29.84.201", text: netBoot.$draftReservationIP)
                SameLine(spacing: 8)
                BeginDisabled(!netBoot.canAddDraftReservation) { [self] in
                    Button("Add##nb1_res_add", size: ImVec2(addBtnW, 0)) { [self] in
                        netBoot.addDraftReservation()
                    }
                }
            }

            if !netBoot.reservationModalError.isEmpty {
                Spacing()
                ErrorText(netBoot.reservationModalError)
            }

            let canRemove = !locked
                && netBoot.selectedReservationIndex >= 0
                && Int(netBoot.selectedReservationIndex) < entries.count
            DialogButtonBar(
                leading: [
                    DialogButton("Remove", minWidth: 76, enabled: canRemove) { [self] in
                        netBoot.removeSelectedReservation()
                    },
                ],
                trailing: [
                    DialogButton("Done", minWidth: 76, isDefault: true) { [self] in
                        netBoot.showReservationsModal = false
                        CloseCurrentPopup.now()
                    },
                ],
                width: modalW
            )
        }
    }

    // MARK: - Sub-Tab 1: Apple IIgs / Apple IIe (a2boot over AppleTalk ATP + AFP 1.1/2.0)

    @UIBuilder private func renderNetBootApple2Tab(innerWidth: Float, locked: Bool) -> Void {
        let boxInnerWidth: Float = innerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Zone:", "AFP Volume:", "User Name:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(140, boxInnerWidth - labelColX)
        let bootFolderLabelColX = PlatinumForm.labelColumnX(
            labels: ["Boot Folder:"],
            startX: 0,
            gap: 10
        )
        let bootFolderFieldWidth = max(140, boxInnerWidth - bootFolderLabelColX)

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
        renderApple2BootServer(
            width: innerWidth, labelColX: labelColX, fieldWidth: fieldWidth, locked: locked, disabled: a2Disabled
        )

        Spacing()

        // Group 2: Discovered Stage 0–2 Apple II Boot Files
        let a2Caption = "Place 'ProDOS16 Boot Blocks', 'Apple //e Boot Blocks', and 'ProDOS16 Image' in the Boot Folder. Paired AFP startup files are served from an A2FILES subfolder if present."
        let filesByKind = Dictionary(uniqueKeysWithValues: netBoot.apple2BootFiles.map { ($0.kind, $0) })

        BottomDockedLayout("##netboot_a2_pane", spacing: 8, minContentHeight: 140) { [self] boxAvailH in
            PlatinumGroupBox("Stage 0–2 Boot Block Files (NBP Types)", width: innerWidth, height: boxAvailH) { [self] in
                let chooseW: Float = 76
                let rescanW: Float = 66
                let folderFieldW = max(120, bootFolderFieldWidth - chooseW - rescanW - 12)

                BeginDisabled(a2Disabled) { [self] in
                    let bootDirBinding = Binding<String>(
                        get: { netBoot.apple2BootDirectory },
                        set: { netBoot.apple2BootDirectory = $0; netBoot.persistConfig() }
                    )
                    Text("Boot Folder:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: bootFolderLabelColX)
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

                Spacing()

                BottomDockedLayout(
                    "##netboot_a2_files",
                    spacing: 4,
                    minContentHeight: 78,
                    anchorFooterToBottom: false
                ) { a2TableH in
                    ListTable(
                        "##netboot_a2_files_table",
                        columns: 4,
                        size: ImVec2(boxInnerWidth, a2TableH)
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
                                Text("\(found.blockCount) blk, \(sz)")
                            } else {
                                TextDisabled("Missing")
                            }
                        }
                    }
                } footer: {
                    Caption(a2Caption, wrapped: true)
                }
            }
        } footer: { [self] in
            renderPaneFooter(
                error: netBoot.errorMessage.isEmpty ? netBoot.networkWarning : netBoot.errorMessage,
                linksPrefix: "Boot files & system software:",
                links: [
                    ExternalLinkItem(
                        label: "AppleShare 3.0",
                        url: "https://macintoshgarden.org/apps/appleshare-30"
                    ),
                    ExternalLinkItem(
                        label: "GS/OS System 6.0.1",
                        url: "https://macintoshgarden.org/apps/gsos-v402-system-601"
                    ),
                    ExternalLinkItem(
                        label: "ProDOS 8",
                        url: "https://prodos8.com/"
                    ),
                ]
            )
        }
    }

    @UIBuilder private func renderApple2BootServer(
        width innerWidth: Float, labelColX: Float, fieldWidth: Float, locked: Bool, disabled a2Disabled: Bool
    ) -> Void {
        PlatinumGroupBox("Apple II Boot Server (a2boot NBP/ATP + AFP 1.1/2.0)", width: innerWidth) { [self] in
            BeginDisabled(a2Disabled) { [self] in
                // Zone + Socket
                let sockLabelW = UI.calcTextSize("Socket:").x
                let sockW: Float = 42
                let zoneW = max(84, fieldWidth - sockLabelW - sockW - 16)

                let zoneBinding = Binding<String>(
                    get: { netBoot.apple2Zone },
                    set: { netBoot.apple2Zone = $0; netBoot.persistConfig() }
                )
                let sockBinding = Binding<String>(
                    get: { netBoot.apple2SocketText },
                    set: { netBoot.apple2SocketText = String($0.filter(\.isNumber).prefix(3)); netBoot.persistConfig() }
                )

                Text("Zone:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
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
                    .tooltip("Serves startup files automatically from <Boot Folder>/A2FILES (falling back to <Boot Folder>).", allowWhenDisabled: true)

                BeginDisabled(!netBoot.apple2EnableAFP) { [self] in
                    let volNameBinding = Binding<String>(
                        get: { netBoot.apple2AFPVolumeName },
                        set: { netBoot.apple2AFPVolumeName = String($0.prefix(27)); netBoot.persistConfig() }
                    )
                    let guestBinding = Binding<Bool>(
                        get: { netBoot.apple2AFPAllowGuest },
                        set: { netBoot.apple2AFPAllowGuest = $0; netBoot.persistConfig() }
                    )

                    Text("AFP Volume:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    let guestW = UI.calcTextSize("Allow Guest").x + 30
                    SetNextItemWidth(max(130, fieldWidth - guestW - 10))
                    InputText("##netboot_a2_volname", text: volNameBinding)
                        .tooltip("Startup volume served from <Boot Folder>/A2FILES (or <Boot Folder> if A2FILES is absent). ProDOS 8 needs a name of up to 15 letters, digits and periods.", allowWhenDisabled: true)
                    SameLine(spacing: 10)
                    Checkbox("Allow Guest", value: guestBinding)

                    let userBinding = Binding<String>(
                        get: { netBoot.apple2AFPUsername },
                        set: { netBoot.apple2AFPUsername = $0; netBoot.persistConfig() }
                    )
                    let passBinding = Binding<String>(
                        get: { netBoot.apple2AFPPassword },
                        set: { netBoot.apple2AFPPassword = String($0.prefix(8)) }
                    )
                    let halfGap: Float = 10
                    let passLabelW = UI.calcTextSize("Password:").x
                    let availUserPass = max(140, fieldWidth - halfGap - passLabelW - 6)
                    let userW = (availUserPass * 0.5).rounded(.down)
                    let passW = max(70, availUserPass - userW)

                    Text("User Name:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: labelColX)
                    SetNextItemWidth(userW)
                    InputTextWithHint(
                        "##netboot_a2_user",
                        hint: netBoot.apple2AFPAllowGuest ? "optional" : "required",
                        text: userBinding
                    )
                    .tooltip("Custom AFP user name for the Apple II startup volume. Leave blank for Guest-only when Allow Guest is checked.", allowWhenDisabled: true)
                    SameLine(spacing: halfGap)
                    Text("Password:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(passW)
                    InputTextWithHint(
                        "##netboot_a2_pass",
                        hint: netBoot.apple2AFPAllowGuest ? "optional" : "required (max 8)",
                        text: passBinding,
                        flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
                    )
                    .onDeactivatedAfterEdit { [self] in
                        netBoot.persistConfig()
                    }
                    .tooltip("AFP 1.1/2.0 password (up to 8 ASCII characters, stored in Keychain). Built-in default 'netboot' is not allowed.", allowWhenDisabled: true)
                }
            }

            if !locked, let validation = netBoot.apple2AFPCredentialValidationMessage {
                ErrorText(validation)
            }
        }
    }
}
