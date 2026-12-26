// SettingsAppleShareTab.swift
// AfterTalkGUI
//
// Settings Tab 2: AppleShare (AFP 2.x local file sharing setup & shared folder editor).

import Foundation
import RetroProxy
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkCore
import AppleTalkP2P

extension SettingsScreen {
    // MARK: - Tab 2: AppleShare (Setup)

    @UIBuilder func renderAppleShareTab() -> Void {
        let boxInnerWidth: Float = tabInnerWidth - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Server Name:", "Share on:", "Network:", "Volume Name:", "Username:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

        // Header with AppleShare icon, status, Activity monitor shortcut, and Start/Stop button
        Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            if sharing.isRunning {
                Text("AppleShare is on.")
                let displayName = sharing.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
                let namePart = displayName.isEmpty ? "AppleShare" : "\"\(displayName)\""
                Caption("Sharing \(namePart) · \(PlatinumForm.plural(sharing.connectedSessions.count, "connected user")).")
            } else if sharing.isStarting {
                Text("Starting AppleShare...")
                Caption("Waiting for AppleTalk network registration...")
            } else {
                Text("AppleShare is off.")
                if !sharing.statusMessage.isEmpty && sharing.statusMessage != "AppleShare is off." {
                    Caption(sharing.statusMessage)
                } else {
                    Caption("Shares local folders over AppleTalk.")
                }
            }
        }

        let startBtnW: Float = 84
        let actBtnW: Float = 88
        if sharing.isRunning {
            SameLine(offsetFromStartX: tabInnerWidth - startBtnW - actBtnW - 8)
            Button("Activity...", size: ImVec2(actBtnW, 0)) { [self] in
                appState.openAppleShareActivityWindow()
            }
            SameLine(spacing: 8)
            Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                sharing.stop()
            }
        } else {
            SameLine(offsetFromStartX: tabInnerWidth - startBtnW)
            let canStart = !sharing.isStarting && !sharing.volumes.isEmpty && (!appState.availableInterfaces.isEmpty || sharing.enableTCP)
            if sharing.isStarting {
                Button("Cancel", size: ImVec2(startBtnW, 0)) { [self] in
                    sharing.stop()
                }
            } else {
                BeginDisabled(!canStart) { [self] in
                    Button("Start", size: ImVec2(startBtnW, 0)) { [self] in
                        let iface = sharing.selectedInterface.isEmpty ? appState.selectedInterfaceName : sharing.selectedInterface
                        sharing.start(
                            availableInterfaces: appState.availableInterfaces,
                            useXPC: appState.shouldUseHelper(forInterface: iface)
                        )
                    }
                }
            }
        }

        Spacing()

        let ifaceBinding = Binding<String>(
            get: {
                if !sharing.selectedInterface.isEmpty && appState.availableInterfaces.contains(sharing.selectedInterface) {
                    return sharing.selectedInterface
                }
                return appState.selectedInterfaceName
            },
            set: { newBSD in
                sharing.selectedInterface = newBSD
                sharing.persistConfig()
            }
        )

        PlatinumGroupBox("Network Identity", width: tabInnerWidth) { [self] in
            BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                let nameBinding = Binding<String>(
                    get: { sharing.serverName },
                    set: { sharing.serverName = $0; sharing.persistConfig() }
                )
                Text("Server Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputText("##fs_server_name", text: nameBinding)

                Text("Share on:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                NetworkInterfacePicker(
                    "##fs_iface",
                    items: appState.interfaceItems,
                    selectedBSDName: ifaceBinding,
                    width: fieldWidth
                )

                let netBinding = Binding<String>(
                    get: { sharing.networkNumber },
                    set: { sharing.networkNumber = String($0.filter(\.isNumber).prefix(5)); sharing.persistConfig() }
                )
                let nodeBinding = Binding<String>(
                    get: { sharing.localNode },
                    set: { sharing.localNode = String($0.filter(\.isNumber).prefix(3)); sharing.persistConfig() }
                )
                Text("Network:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(84)
                InputText("##fs_net", text: netBinding)
                SameLine(spacing: 12)
                Text("Node:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(56)
                InputText("##fs_node", text: nodeBinding)

                Spacing()
                let tcpBinding = Binding<Bool>(
                    get: { sharing.enableTCP },
                    set: { sharing.enableTCP = $0; sharing.persistConfig() }
                )
                let tcpPortBinding = Binding<String>(
                    get: { sharing.tcpPort },
                    set: { sharing.tcpPort = String($0.filter(\.isNumber).prefix(5)); sharing.persistConfig() }
                )
                Checkbox("Enable TCP/IP", value: tcpBinding)
                if sharing.enableTCP {
                    SameLine(spacing: 14)
                    Text("Port:").alignTextToFramePadding()
                    SameLine(spacing: 6)
                    SetNextItemWidth(64)
                    InputText("##fs_tcp_port", text: tcpPortBinding)

                    let bonjourBinding = Binding<Bool>(
                        get: { sharing.enableBonjour },
                        set: { sharing.enableBonjour = $0; sharing.persistConfig() }
                    )
                    let slpBinding = Binding<Bool>(
                        get: { sharing.enableSLP },
                        set: { sharing.enableSLP = $0; sharing.persistConfig() }
                    )
                    Checkbox("Advertise via Bonjour", value: bonjourBinding)
                    SameLine(spacing: 18)
                    Checkbox("Advertise via SLP", value: slpBinding)
                    Caption("Bonjour for Mac OS X 10.2+; SLP for Mac OS 8.5–9 Network Browser.", wrapped: true)
                }
            }
            if sharing.isRunning && !sharing.boundTCPAddress.isEmpty {
                Caption("TCP/IP active at afp://\(sharing.boundTCPAddress)")
            }
            ClassicSoftwareLinks(
                prefix: "Classic Mac TCP/IP client:",
                links: [
                    ExternalLinkItem(label: "AppleShare Client 3.x", url: "https://macintoshgarden.org/apps/appleshare-client-372"),
                ]
            )
        }

        Spacing()

        PlatinumGroupBox("Shared Folders", width: tabInnerWidth) { [self] in
            ListFontScope { [self] in
                Table(
                    "##shared_folders_table",
                    columns: 3,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 108)
                ) { [self] in
                    TableSetupColumn("Folder", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                    TableSetupColumn("Path", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.40)
                    TableSetupColumn("P2P Access", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    if sharing.volumes.isEmpty {
                        TableNextRow()
                        TableNextColumn()
                        TextDisabled("No folders added. Click Add... to share a folder.")
                        TableNextColumn()
                        TableNextColumn()
                    } else {
                        ForEachIndex(0..<sharing.volumes.count) { i in
                            let v = sharing.volumes[i]
                            let isSel = (sharing.selectedVolumeIndex == Int32(i))
                            let textCol = UI.platinumRowTextColor(selected: isSel)
                            let overrideCount = appState.p2pService.snapshot.trustedPeers.filter { $0.shareOverrides[v.name] != nil }.count
                            let shortAudience: String = {
                                switch v.p2pAudience {
                                case .localLANOnly: return "LAN Only"
                                case .trustedReadOnly: return "Read-Only"
                                case .trustedReadWrite: return "Read & Write"
                                case .publicReadOnly: return "Public"
                                }
                            }()
                            let p2pSummary = overrideCount > 0
                                ? "\(shortAudience) · +\(overrideCount)"
                                : shortAudience

                            TableNextRow()
                            if isSel {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }
                            TableNextColumn()
                            Image(textureID: SystemIconTextures.shared.folder16, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                            Selectable(
                                "\(v.name)##share_vol_\(i)",
                                selected: .constant(isSel),
                                flags: ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue |
                                    ImGuiSelectableFlags_AllowDoubleClick.rawValue
                                )
                            ) {
                                sharing.selectedVolumeIndex = Int32(i)
                            }
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            .onDoubleClicked {
                                sharing.selectedVolumeIndex = Int32(i)
                                appState.p2pService.showFolderEditModal = true
                            }

                            TableNextColumn()
                            Text(v.path)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(p2pSummary)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()

            BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                Button("Add...", size: ImVec2(76, 0)) { [self] in
                    let urls = PlatformBridge.chooseOpenURLs(
                        title: "Share Folder",
                        prompt: "Share Folder",
                        canChooseFiles: false,
                        canChooseDirectories: true,
                        allowsMultipleSelection: true
                    )
                    for url in urls {
                        sharing.addVolume(url: url)
                    }
                }
                SameLine(spacing: 8)
                BeginDisabled(!hasSelectedVolume) { [self] in
                    Button("Remove", size: ImVec2(76, 0)) { [self] in
                        sharing.removeSelectedVolume()
                    }
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(!hasSelectedVolume) { [self] in
                Button("Edit...", size: ImVec2(76, 0)) { [self] in
                    appState.p2pService.showFolderEditModal = true
                }
            }

            renderFolderEditModal()
        }

        Spacing()

        PlatinumGroupBox("Access", width: tabInnerWidth) { [self] in
            BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                let guestBinding = Binding<Bool>(
                    get: { sharing.allowGuest },
                    set: { sharing.allowGuest = $0; sharing.persistConfig() }
                )
                let roBinding = Binding<Bool>(
                    get: { sharing.readOnly },
                    set: { sharing.readOnly = $0; sharing.persistConfig() }
                )
                Checkbox("Allow guests", value: guestBinding)
                SameLine(spacing: 24)
                Checkbox("Read-only access", value: roBinding)

                Spacing()

                let halfGap: Float = 10
                let passLabelW = UI.calcTextSize("Password:").x
                let availForInputs = max(140, boxInnerWidth - labelColX - halfGap - passLabelW - 6)
                let userW = (availForInputs * 0.5).rounded(.down)
                let passW = max(70, availForInputs - userW)

                let userBinding = Binding<String>(
                    get: { sharing.authUsername },
                    set: { sharing.authUsername = $0; sharing.persistConfig() }
                )
                Text("Username:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(userW)
                InputTextWithHint("##fs_user", hint: sharing.allowGuest ? "optional" : "required", text: userBinding)
                SameLine(spacing: halfGap)
                Text("Password:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(passW)
                InputText("##fs_pass", text: sharing.$authPassword,
                          flags: Int32(ImGuiInputTextFlags_Password.rawValue))
            }
        }

        if !sharing.errorMessage.isEmpty {
            Spacing()
            Text(sharing.errorMessage)
                .wrapped()
                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
        }
    }


    // MARK: - Helpers

    @UIBuilder private func renderFolderEditModal() -> Void {
        let p2p = appState.p2pService
        OpenPopupTrigger("Shared Folder###fs_folder_edit_modal", trigger: p2p.$showFolderEditModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Shared Folder###fs_folder_edit_modal", flags: modalFlags) { [self] in
            if hasSelectedVolume {
                let idx = Int(sharing.selectedVolumeIndex)
                let vol = sharing.volumes[idx]
                let modalW: Float = 420
                let lblX = PlatinumForm.labelColumnX(
                    labels: ["Volume Name:", "Path:", "P2P Access:"],
                    startX: PlatinumForm.windowPadX,
                    gap: 10
                )
                let fldW = max(180, PlatinumForm.windowPadX + modalW - lblX)

                let volNameBinding = Binding<String>(
                    get: { sharing.volumes[idx].name },
                    set: { val in
                        guard val != sharing.volumes[idx].name else { return }
                        sharing.volumes[idx].name = val
                        sharing.persistConfig()
                    }
                )
                let audienceBinding = Binding<Int32>(
                    get: { Int32(AFPP2PAudience.allCases.firstIndex(of: sharing.volumes[idx].p2pAudience) ?? 0) },
                    set: { newVal in
                        let all = AFPP2PAudience.allCases
                        guard newVal >= 0 && Int(newVal) < all.count,
                              all[Int(newVal)] != sharing.volumes[idx].p2pAudience else { return }
                        sharing.volumes[idx].p2pAudience = all[Int(newVal)]
                        sharing.persistConfig()
                    }
                )

                BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                    Text("Volume Name:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: lblX)
                    SetNextItemWidth(fldW)
                    InputText("##fs_modal_vol_name", text: volNameBinding)
                }

                Text("Path:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                Text(vol.path).alignTextToFramePadding()

                Text("P2P Access:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                Combo(
                    "##fs_modal_p2p_audience",
                    currentItem: audienceBinding,
                    items: AFPP2PAudience.allCases.map(\.displayLabel)
                )
                .itemWidth(fldW)

                Spacing()
                let peers = p2p.snapshot.trustedPeers
                PlatinumGroupBox("Peer Overrides", width: modalW) {
                    if peers.isEmpty {
                        TextDisabled("No trusted peers yet. Add peers in the Peers window.")
                    } else {
                        let innerW = modalW - 20
                        let comboW: Float = 144
                        let comboX = innerW - comboW
                        ForEachIndex(0..<peers.count) { pi in
                            let peer = peers[pi]
                            let current = peer.shareOverrides[vol.name]
                            let preview = current?.displayLabel ?? "Default"
                            let peerIcon = SystemIconTextures.shared.peer16
                            Canvas(width: 14, height: 22) { dl, rect in
                                dl.pointee.AddImage(
                                    ImTextureRef(peerIcon),
                                    ImVec2(rect.minX, rect.minY + 4),
                                    ImVec2(rect.minX + 14, rect.minY + 18),
                                    ImVec2(0, 0),
                                    ImVec2(1, 1),
                                    0xFFFFFFFF
                                )
                            }
                            SameLine(spacing: 6)
                            Text(peer.displayName).alignTextToFramePadding()
                            SameLine(offsetFromStartX: comboX)
                            SetNextItemWidth(comboW)
                            Combo("##fs_peer_ov_\(pi)", previewValue: preview) {
                                Selectable("Default", selected: .constant(current == nil)) {
                                    p2p.setShareOverride(peerID: peer.peerID, shareName: vol.name, level: nil)
                                }
                                Separator()
                                ForEachIndex(AFPShareAccessLevel.allCases.indices) { li in
                                    let lvl = AFPShareAccessLevel.allCases[li]
                                    Selectable(lvl.displayLabel, selected: .constant(current == lvl)) {
                                        p2p.setShareOverride(peerID: peer.peerID, shareName: vol.name, level: lvl)
                                    }
                                }
                            }
                        }
                    }
                }

                Spacing()
                DialogButtonBar(
                    trailing: [
                        DialogButton("Done", minWidth: 84, isDefault: true) {
                            p2p.showFolderEditModal = false
                            CloseCurrentPopup.now()
                        },
                    ],
                    width: modalW
                )
            } else {
                TextDisabled("Select a shared folder first.")
                Spacing()
                Button("Done", size: ImVec2(84, 0)) {
                    p2p.showFolderEditModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            }
        }
    }

    private var hasSelectedVolume: Bool {
        sharing.selectedVolumeIndex >= 0 && sharing.selectedVolumeIndex < Int32(sharing.volumes.count)
    }
}
