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
    // MARK: - Pane 2: AppleShare

    @UIBuilder func renderAppleShareHeader(width: Float) -> Void {
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if sharing.isRunning {
            title = "AppleShare is on."
            let displayName = sharing.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
            let namePart = displayName.isEmpty ? "AppleShare" : "\"\(displayName)\""
            let tcpPart = sharing.boundTCPAddress.isEmpty ? "" : ", afp://\(sharing.boundTCPAddress)"
            subtitle = "Sharing \(namePart)\(tcpPart), \(PlatinumForm.plural(sharing.connectedSessions.count, "connected user"))."
            control = .running { [self] in sharing.stop() }
        } else if sharing.isStarting {
            title = "Starting AppleShare..."
            subtitle = "Waiting for AppleTalk network registration..."
            control = .starting { [self] in sharing.stop() }
        } else {
            title = "AppleShare is off."
            if !sharing.statusMessage.isEmpty && sharing.statusMessage != "AppleShare is off." {
                subtitle = sharing.statusMessage
            } else {
                subtitle = "Shares local folders, classic disk images, and remote AFP-over-TCP volumes."
            }
            let canStart = !sharing.volumes.isEmpty && (!appState.availableInterfaces.isEmpty || sharing.enableTCP)
            control = .stopped(canStart: canStart) { [self] in
                let iface = sharing.selectedInterface.isEmpty ? appState.selectedInterfaceName : sharing.selectedInterface
                sharing.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )
            }
        }

        renderPaneHeader(
            id: "appleshare",
            icon: SystemIconTextures.shared.appleShare32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open AppleShare Activity") { [self] in
                appState.openAppleShareActivityWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderAppleShareBody(width: Float) -> Void {
        let boxInnerWidth: Float = width - 20
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Server Name:", "Share on:", "Network:", "Volume Name:", "Username:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(120, boxInnerWidth - labelColX)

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

        PlatinumGroupBox("Network Identity", width: width) { [self] in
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
                        .tooltip("For Mac OS X 10.2+ Finder & Time Machine (_adisk._tcp) discovery.")
                    SameLine(spacing: 18)
                    Checkbox("Advertise via SLP", value: slpBinding)
                        .tooltip("For Mac OS 8.5–9 Network Browser discovery.")
                }
            }
        }

        Spacing()

        let shareErrorReserve: Float = sharing.errorMessage.isEmpty ? 0 : 24
        // Shared Folders box chrome + button row + selected-folder Time Machine/quota row (~96)
        // + Spacing (8) + Access box (~86) + software links (~24)
        let foldersTableH = max(72, (UI.contentRegionAvail.y - 224 - shareErrorReserve).rounded(.down))

        PlatinumGroupBox("Shared Volumes", width: width) { [self] in
            ListFontScope { [self] in
                Table(
                    "##shared_folders_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, foldersTableH)
                ) { [self] in
                    TableSetupColumn("Volume", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.27)
                    TableSetupColumn("Source / Path", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.33)
                    TableSetupColumn("Status / Backup", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.20)
                    TableSetupColumn("Peer Access", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.20)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    if sharing.volumes.isEmpty {
                        TableNextRow()
                        TableNextColumn()
                        TextDisabled("No volumes added. Click Add Folder..., Add Image..., or Remote AFP..., or drop here.")
                        TableNextColumn()
                        TableNextColumn()
                        TableNextColumn()
                    } else {
                        ForEachIndex(0..<sharing.volumes.count) { i in
                            let v = sharing.volumes[i]
                            let isSel = (sharing.selectedVolumeIndex == Int32(i))
                            let textCol = UI.platinumRowTextColor(selected: isSel)
                            let overrideCount = appState.p2pService.snapshot.trustedPeers.filter { $0.shareOverrides[v.name] != nil }.count
                            let isGlobalRO = sharing.readOnly
                            let isDiskImg = v.isDiskImage
                            let isRemoteAFP = v.isRemoteAFP
                            let isFolderRO = v.isReadOnly || isDiskImg
                            let effectiveRO = isGlobalRO || isFolderRO
                            let tmDisplay: (label: String, tooltip: String?) = {
                                if isDiskImg {
                                    return (
                                        "Read-Only",
                                        "Classic Mac disk image served read-only (CNIDs, data/resource forks, and FinderInfo preserved)."
                                    )
                                }
                                if isRemoteAFP {
                                    return (
                                        effectiveRO ? "TCP Bridge, RO" : "TCP Bridge, R/W",
                                        "Bridges an upstream AFP-over-TCP server with zero host mounting (preserves data/resource forks and FinderInfo)."
                                    )
                                }
                                if v.isTimeMachineTarget {
                                    if effectiveRO {
                                        return ("Off (RO)", "Time Machine targets require read-write access.")
                                    }
                                    if let cap = v.quotaDisplayLabel {
                                        return ("TM (\(cap))", "Advertised via Bonjour _adisk._tcp with a \(cap) size cap.")
                                    }
                                    return ("Time Machine", "Advertised via Bonjour _adisk._tcp for Mac OS X 10.5–10.7 Time Machine.")
                                }
                                if let cap = v.quotaDisplayLabel {
                                    return ("Cap: \(cap)", "Maximum volume size cap of \(cap) enforced on writes.")
                                }
                                return (isFolderRO ? "Read-Only" : "Read & Write", nil)
                            }()
                            let audienceDisplay: (label: String, tooltip: String?) = {
                                switch v.p2pAudience {
                                case .localLANOnly:
                                    if isDiskImg {
                                        return ("LAN Only (RO)", "Disk image volumes are always served read-only.")
                                    } else if isGlobalRO {
                                        return ("LAN Only (RO)", "Global Read-only access is enabled for all shared volumes.")
                                    } else if isFolderRO {
                                        return ("LAN Only (RO)", "This volume is set to read-only.")
                                    }
                                    return ("LAN Only", nil)
                                case .trustedReadOnly:
                                    return (
                                        "Read-Only",
                                        isGlobalRO ? "Global Read-only access is enabled for all shared volumes." : nil
                                    )
                                case .trustedReadWrite:
                                    if isDiskImg {
                                        return (
                                            "Read-Only (image)",
                                            "Disk image volumes are always read-only."
                                        )
                                    } else if isGlobalRO {
                                        return (
                                            "Read-Only (global)",
                                            "Peer Access is set to Read & Write, but global Read-only access clamps all shared volumes to read-only."
                                        )
                                    } else if isFolderRO {
                                        return (
                                            "Read-Only (volume)",
                                            "Peer Access is set to Read & Write, but this volume is set to read-only."
                                        )
                                    }
                                    return ("Read & Write", nil)
                                case .publicReadOnly:
                                    return (
                                        "Public",
                                        isGlobalRO ? "Global Read-only access is enabled for all shared volumes." : nil
                                    )
                                }
                            }()
                            let p2pSummary = overrideCount > 0
                                ? "\(audienceDisplay.label), +\(overrideCount)"
                                : audienceDisplay.label

                            TableNextRow()
                            if isSel {
                                TableSetBgColor(
                                    target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                    color: UI.platinumRowHighlightU32()
                                )
                            }
                            TableNextColumn()
                            let rowIcon: ImTextureID
                            if isRemoteAFP {
                                rowIcon = SystemIconTextures.shared.appleShare16
                            } else if isDiskImg {
                                rowIcon = SystemIconTextures.shared.volume16
                            } else {
                                rowIcon = SystemIconTextures.shared.folder16
                            }
                            Image(textureID: rowIcon, size: ImVec2(14, 14))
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
                                guard !sharing.isStarting else { return }
                                sharing.selectedVolumeIndex = Int32(i)
                                if v.isRemoteAFP {
                                    sharing.openEditProxyVolumeModal(at: i, compatibleServers: compatibleTCPSavedServers)
                                } else {
                                    appState.p2pService.showFolderEditModal = true
                                }
                            }

                            TableNextColumn()
                            Text(v.path)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            if let tmTip = tmDisplay.tooltip {
                                Text(tmDisplay.label)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                    .tooltip(tmTip)
                            } else {
                                Text(tmDisplay.label)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            }

                            TableNextColumn()
                            if let tip = audienceDisplay.tooltip {
                                Text(p2pSummary)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                                    .tooltip(tip)
                            } else {
                                Text(p2pSummary)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                            }
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

            let canRemoveSelected = hasSelectedVolume && (!sharing.isRunning || sharing.volumes.count > 1)
            let canAddFolder = PlatformBridge.supportsSharedFolderPicker
            let canAddImage = PlatformBridge.supportsDiskImagePicker
            #if os(WASI)
            let canAddRemoteAFP = false
            #else
            let canAddRemoteAFP = true
            #endif
            BeginDisabled(sharing.isStarting) { [self] in
                BeginDisabled(!canAddFolder) { [self] in
                    if !canAddFolder {
                        Button("Add Folder...", size: ImVec2(90, 0)) {}
                            .tooltip(
                                "Sharing local folders requires a Chromium browser with the File System Access API. Drag and drop files onto the window to share them in AfterTalk Shared.",
                                allowWhenDisabled: true
                            )
                    } else {
                        Button("Add Folder...", size: ImVec2(90, 0)) { [self] in
                            PlatformBridge.pickSharedFolders(readOnly: sharing.readOnly) { picked in
                                for folder in picked {
                                    sharing.addVolume(
                                        name: folder.name,
                                        path: folder.path,
                                        isReadOnly: folder.readOnly
                                    )
                                }
                            }
                        }
                    }
                }
                SameLine(spacing: 6)
                BeginDisabled(!canAddImage) { [self] in
                    Button("Add Image...", size: ImVec2(86, 0)) { [self] in
                        PlatformBridge.pickDiskImages { urls in
                            for url in urls {
                                _ = sharing.addDiskImage(url: url)
                            }
                        }
                    }
                    .tooltip(
                        canAddImage
                            ? "Share a classic Mac disk image (.dsk, .img, .iso, .toast, .hda, .smi) as a live read-only AFP volume, or drag and drop images here."
                            : "Disk image file picking is available in the desktop app.",
                        allowWhenDisabled: true
                    )
                }
                SameLine(spacing: 6)
                BeginDisabled(!canAddRemoteAFP) { [self] in
                    Button("Remote AFP...", size: ImVec2(98, 0)) { [self] in
                        sharing.openAddProxyVolumeModal(compatibleServers: compatibleTCPSavedServers)
                    }
                    .tooltip(
                        canAddRemoteAFP
                            ? "Bridge an AFP-over-TCP server (Mac OS X 10.6+, Netatalk, NAS) to Classic Macs and peers with zero host mounting."
                            : "Bridging remote AFP-over-TCP volumes is available in the desktop app.",
                        allowWhenDisabled: true
                    )
                }
                SameLine(spacing: 6)
                BeginDisabled(!canRemoveSelected) { [self] in
                    if sharing.isRunning && hasSelectedVolume && sharing.volumes.count <= 1 {
                        Button("Remove", size: ImVec2(66, 0)) { [self] in
                            sharing.removeSelectedVolume()
                        }
                        .tooltip("AppleShare requires at least one shared volume while running.", allowWhenDisabled: true)
                    } else {
                        Button("Remove", size: ImVec2(66, 0)) { [self] in
                            sharing.removeSelectedVolume()
                        }
                    }
                }
                SameLine(spacing: 6)
                BeginDisabled(!hasSelectedVolume) { [self] in
                    Button("Edit...", size: ImVec2(58, 0)) { [self] in
                        let idx = Int(sharing.selectedVolumeIndex)
                        if idx >= 0, idx < sharing.volumes.count, sharing.volumes[idx].isRemoteAFP {
                            sharing.openEditProxyVolumeModal(at: idx, compatibleServers: compatibleTCPSavedServers)
                        } else {
                            appState.p2pService.showFolderEditModal = true
                        }
                    }
                }
            }

            Spacing()

            // Selected-volume Time Machine target & optional Max Size (GB) quota controls
            let selectedVol: SharedVolumeConfig? = hasSelectedVolume ? sharing.volumes[Int(sharing.selectedVolumeIndex)] : nil
            let selectedIsImage = selectedVol?.isDiskImage ?? false
            let selectedIsRemote = selectedVol?.isRemoteAFP ?? false
            let selectedNonFolder = selectedIsImage || selectedIsRemote
            let effectiveSelectedRO = sharing.readOnly || (selectedVol?.isReadOnly ?? false) || selectedIsImage
            let selectedTMBinding = Binding<Bool>(
                get: {
                    guard let v = selectedVol, !effectiveSelectedRO, !selectedIsRemote else { return false }
                    return v.isTimeMachineTarget
                },
                set: { newVal in
                    guard hasSelectedVolume, !selectedNonFolder else { return }
                    sharing.updateVolume(at: Int(sharing.selectedVolumeIndex), isTimeMachineTarget: newVal)
                }
            )
            let selectedQuotaGBBinding = Binding<String>(
                get: { selectedNonFolder ? "" : (selectedVol?.quotaGigabytesText ?? "") },
                set: { raw in
                    guard hasSelectedVolume, !selectedNonFolder else { return }
                    let filtered = String(raw.filter(\.isNumber).prefix(6))
                    let mb = SharedVolumeConfig.quotaMegabytes(fromGigabytesText: filtered)
                    if mb != sharing.volumes[Int(sharing.selectedVolumeIndex)].quotaMegabytes {
                        sharing.updateVolume(at: Int(sharing.selectedVolumeIndex), quotaMegabytes: .some(mb))
                    }
                }
            )
            BeginDisabled(!hasSelectedVolume || sharing.isStarting || effectiveSelectedRO || selectedIsRemote) {
                Checkbox("Time Machine Target", value: selectedTMBinding)
                    .tooltip(
                        selectedIsImage
                            ? "Disk image volumes are read-only and cannot be Time Machine targets."
                            : (selectedIsRemote
                                ? "Bridged remote AFP volumes cannot be advertised as local Time Machine targets."
                                : (effectiveSelectedRO
                                    ? "Time Machine targets require read-write access."
                                    : "Advertise the selected folder via Bonjour (_adisk._tcp) for Mac OS X 10.5–10.7 Time Machine backups.")),
                        allowWhenDisabled: true
                    )
            }
            SameLine(spacing: 18)
            BeginDisabled(!hasSelectedVolume || sharing.isStarting || selectedNonFolder) {
                Text("Max Size (GB):").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(76)
                InputTextWithHint("##fs_vol_quota_gb", hint: selectedIsImage ? "Fixed" : (selectedIsRemote ? "Remote" : "Unlimited"), text: selectedQuotaGBBinding)
                    .tooltip(
                        selectedIsImage
                            ? "Disk image volumes report their exact HFS image size."
                            : (selectedIsRemote
                                ? "Bridged remote AFP volumes report capacity directly from the upstream server."
                                : "Optional maximum volume size cap in GB reported in FPGetVolParms and enforced on writes (blank = unlimited)."),
                        allowWhenDisabled: true
                    )
            }

            renderFolderEditModal()
            renderProxyVolumeModal()
        }

        Spacing()

        PlatinumGroupBox("Access", width: width) { [self] in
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

        renderPaneError(sharing.errorMessage)

        renderBottomSoftwareLinks(
            prefix: "Classic Mac software:",
            links: [
                ExternalLinkItem(label: "AppleShare Client 3.x", url: "https://macintoshgarden.org/apps/appleshare-client-372"),
            ]
        )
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
                let isDiskImg = vol.isDiskImage
                let modalW: Float = 420
                let lblX = PlatinumForm.labelColumnX(
                    labels: ["Volume Name:", "Path:", "Time Machine:", "Max Size (GB):", "Peer Access:"],
                    startX: PlatinumForm.windowPadX,
                    gap: 10
                )
                let fldW = max(180, PlatinumForm.windowPadX + modalW - lblX)

                let volNameBinding = Binding<String>(
                    get: { sharing.volumes[idx].name },
                    set: { val in
                        guard val != sharing.volumes[idx].name else { return }
                        sharing.updateVolume(at: idx, name: val)
                    }
                )
                let folderROBinding = Binding<Bool>(
                    get: { isDiskImg || sharing.volumes[idx].isReadOnly },
                    set: { val in
                        guard !isDiskImg, val != sharing.volumes[idx].isReadOnly else { return }
                        sharing.updateVolume(at: idx, isReadOnly: val)
                    }
                )
                let modalEffectiveRO = sharing.readOnly || vol.isReadOnly || isDiskImg
                let folderTMBinding = Binding<Bool>(
                    get: { !modalEffectiveRO && sharing.volumes[idx].isTimeMachineTarget },
                    set: { val in
                        guard !isDiskImg, val != sharing.volumes[idx].isTimeMachineTarget else { return }
                        sharing.updateVolume(at: idx, isTimeMachineTarget: val)
                    }
                )
                let folderQuotaGBBinding = Binding<String>(
                    get: { isDiskImg ? "" : sharing.volumes[idx].quotaGigabytesText },
                    set: { raw in
                        guard !isDiskImg else { return }
                        let filtered = String(raw.filter(\.isNumber).prefix(6))
                        let mb = SharedVolumeConfig.quotaMegabytes(fromGigabytesText: filtered)
                        if mb != sharing.volumes[idx].quotaMegabytes {
                            sharing.updateVolume(at: idx, quotaMegabytes: .some(mb))
                        }
                    }
                )
                let audienceBinding = Binding<Int32>(
                    get: { Int32(AFPP2PAudience.allCases.firstIndex(of: sharing.volumes[idx].p2pAudience) ?? 0) },
                    set: { newVal in
                        let all = AFPP2PAudience.allCases
                        guard newVal >= 0 && Int(newVal) < all.count,
                              all[Int(newVal)] != sharing.volumes[idx].p2pAudience else { return }
                        sharing.updateVolume(at: idx, p2pAudience: all[Int(newVal)])
                    }
                )

                BeginDisabled(sharing.isStarting) {
                    Text("Volume Name:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: lblX)
                    SetNextItemWidth(fldW)
                    InputText("##fs_modal_vol_name", text: volNameBinding)
                }

                Text("Path:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                Text(vol.path).alignTextToFramePadding()

                Text("Access:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                if isDiskImg {
                    BeginDisabled(true) {
                        Checkbox("Read-only (classic disk image volume)", value: .constant(true))
                    }
                } else if sharing.readOnly {
                    BeginDisabled(true) {
                        Checkbox("Read-only (global Read-only access is on)", value: .constant(true))
                    }
                } else {
                    BeginDisabled(sharing.isStarting) {
                        Checkbox("Read-only", value: folderROBinding)
                    }
                }

                Text("Time Machine:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                BeginDisabled(sharing.isStarting || modalEffectiveRO) {
                    Checkbox("Time Machine Target (_adisk._tcp)", value: folderTMBinding)
                        .tooltip(
                            isDiskImg
                                ? "Disk image volumes are read-only and cannot be Time Machine targets."
                                : (modalEffectiveRO
                                    ? "Time Machine targets require read-write access."
                                    : "Advertise this volume via Bonjour _adisk._tcp for Mac OS X 10.5–10.7 Time Machine."),
                            allowWhenDisabled: true
                        )
                }

                BeginDisabled(sharing.isStarting || isDiskImg) {
                    Text("Max Size (GB):").alignTextToFramePadding()
                    SameLine(offsetFromStartX: lblX)
                    SetNextItemWidth(96)
                    InputTextWithHint("##fs_modal_quota_gb", hint: isDiskImg ? "Fixed" : "Unlimited", text: folderQuotaGBBinding)
                    SameLine(spacing: 8)
                    TextDisabled(isDiskImg ? "(fixed image size)" : "(blank = unlimited)").alignTextToFramePadding()
                }

                BeginDisabled(sharing.isStarting) {
                    Text("Peer Access:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: lblX)
                    if modalEffectiveRO && vol.p2pAudience == .trustedReadWrite {
                        Combo(
                            "##fs_modal_p2p_audience",
                            currentItem: audienceBinding,
                            items: AFPP2PAudience.allCases.map(\.displayLabel)
                        )
                        .itemWidth(fldW)
                        .tooltip(isDiskImg ? "Disk image volumes are always served read-only." : "Effective peer access is clamped to Read-Only while read-only access is enabled.")
                    } else {
                        Combo(
                            "##fs_modal_p2p_audience",
                            currentItem: audienceBinding,
                            items: AFPP2PAudience.allCases.map(\.displayLabel)
                        )
                        .itemWidth(fldW)
                    }
                }

                Spacing()
                let peers = p2p.snapshot.trustedPeers
                PlatinumGroupBox("Peer Overrides", width: modalW) {
                    if peers.isEmpty {
                        TextDisabled("No trusted peers yet. Add peers in Settings → Peers.")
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
                            if sharing.volumes[idx].name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                let fallback = URL(fileURLWithPath: sharing.volumes[idx].path).lastPathComponent
                                sharing.updateVolume(at: idx, name: fallback.isEmpty ? "Shared" : fallback)
                            }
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

    /// Saved servers compatible with AFP-over-TCP (DSI) proxying (`transportType == "tcp"`).
    /// Excludes AppleTalk-only saved servers (`ethertalk`, `ltoudp`, `aurp`).
    private var compatibleTCPSavedServers: [SavedServer] {
        appState.savedServerStore.servers.filter { $0.transportType == "tcp" }
    }

    @UIBuilder private func renderProxyVolumeModal() -> Void {
        let isEditing = sharing.editingProxyVolumeID != nil
        let modalTitle = isEditing ? "Edit Remote AFP Volume###fs_remote_afp_modal" : "Add Remote AFP Volume###fs_remote_afp_modal"
        OpenPopupTrigger(modalTitle, trigger: sharing.$showProxyVolumeModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(modalTitle, flags: modalFlags) { [self] in
            let compatibleServers = compatibleTCPSavedServers
            let selectedSavedServer: SavedServer? = sharing.proxySelectedSavedServerKey.flatMap { key in
                compatibleServers.first(where: { $0.key == key })
            }
            let usingSavedServer = selectedSavedServer != nil

            let modalW: Float = 440
            let lblX = PlatinumForm.labelColumnX(
                labels: ["Server:", "Server Host:", "Remote Volume:", "Display Name:", "Access:", "Options:", "Username:", "Password:", "Peer Access:"],
                startX: PlatinumForm.windowPadX,
                gap: 10
            )
            let fldW = max(180, PlatinumForm.windowPadX + modalW - lblX)

            Image(textureID: SystemIconTextures.shared.appleShare32, size: ImVec2(32, 32))
            SameLine(spacing: 10)
            Group {
                Text("Bridge an AFP-over-TCP server to Classic Macs and peers.")
                TextDisabled("Zero host mounting, preserves resource forks and FinderInfo.")
            }

            Spacing()
            Separator()
            Spacing()

            // Saved Server picker (shown whenever at least one compatible TCP AFP saved server exists)
            if !compatibleServers.isEmpty {
                let serverPreview: String
                if let srv = selectedSavedServer {
                    serverPreview = "\(srv.name) (\(srv.connectionDescription))"
                } else {
                    serverPreview = "Add New Server..."
                }
                Text("Server:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                SetNextItemWidth(fldW)
                Combo("##fs_proxy_saved_server", previewValue: serverPreview) {
                    ForEachIndex(0..<compatibleServers.count) { si in
                        let srv = compatibleServers[si]
                        let isSel = (selectedSavedServer?.key == srv.key)
                        Selectable("\(srv.name) (\(srv.connectionDescription))##fs_proxy_srv_\(si)", selected: .constant(isSel)) {
                            sharing.applySavedServerToProxyModal(srv)
                        }
                    }
                    Separator()
                    Selectable("Add New Server...##fs_proxy_srv_new", selected: .constant(!usingSavedServer)) {
                        sharing.selectAddNewServerInProxyModal()
                    }
                }
            }

            if let srv = selectedSavedServer {
                // Compact 1-line summary for the selected saved TCP server (commas, never middots)
                let authLabel = srv.isGuest ? "Guest" : srv.username
                let summary = "\(srv.host):\(srv.port), \(authLabel)"
                Text("Address:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                TextDisabled(summary).alignTextToFramePadding()

                Text("Remote Volume:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                SetNextItemWidth(fldW)
                InputTextWithHint("##fs_proxy_remote_vol", hint: "Snow Leopard HD", text: sharing.$proxyRemoteVolume)

                Text("Display Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                SetNextItemWidth(fldW)
                InputTextWithHint("##fs_proxy_display_name", hint: "Same as remote volume", text: sharing.$proxyDisplayName)

                Text("Options:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                Checkbox("Read-only", value: sharing.$proxyIsReadOnly)
            } else {
                // Manual "Add New Server..." form (full Host, Port, Guest/Username/Password inputs)
                let portLabelW = UI.calcTextSize("Port:").x
                let portFieldW: Float = 60
                let hostFieldW = max(120, fldW - portLabelW - portFieldW - 18)

                let portBinding = Binding<String>(
                    get: { sharing.proxyPort },
                    set: { sharing.proxyPort = String($0.filter(\.isNumber).prefix(5)) }
                )

                Text("Server Host:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                SetNextItemWidth(hostFieldW)
                InputTextWithHint("##fs_proxy_host", hint: "192.168.1.50 or mac.local", text: sharing.$proxyHost)
                SameLine(spacing: 10)
                Text("Port:").alignTextToFramePadding()
                SameLine(spacing: 6)
                SetNextItemWidth(portFieldW)
                InputText("##fs_proxy_port", text: portBinding)

                Text("Remote Volume:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                SetNextItemWidth(fldW)
                InputTextWithHint("##fs_proxy_remote_vol", hint: "Snow Leopard HD", text: sharing.$proxyRemoteVolume)

                Text("Display Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                SetNextItemWidth(fldW)
                InputTextWithHint("##fs_proxy_display_name", hint: "Same as remote volume", text: sharing.$proxyDisplayName)

                Text("Access:").alignTextToFramePadding()
                SameLine(offsetFromStartX: lblX)
                Checkbox("Guest access", value: sharing.$proxyIsGuest)
                SameLine(spacing: 20)
                Checkbox("Read-only", value: sharing.$proxyIsReadOnly)

                if !sharing.proxyIsGuest {
                    Text("Username:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: lblX)
                    SetNextItemWidth(fldW)
                    InputTextWithHint("##fs_proxy_user", hint: "Registered user", text: sharing.$proxyUsername)

                    Text("Password:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: lblX)
                    SetNextItemWidth(fldW)
                    InputTextWithHint(
                        "##fs_proxy_pass",
                        hint: sharing.proxyHasSavedPassword ? "Saved in Keychain (leave blank to keep)" : "Stored in Keychain",
                        text: sharing.$proxyPassword
                    )
                    .flags(ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue))
                }
            }

            Text("Peer Access:").alignTextToFramePadding()
            SameLine(offsetFromStartX: lblX)
            Combo(
                "##fs_proxy_p2p_audience",
                currentItem: sharing.$proxyP2PAudienceIndex,
                items: AFPP2PAudience.allCases.map(\.displayLabel)
            )
            .itemWidth(fldW)

            if !sharing.proxyModalError.isEmpty {
                Spacing()
                Text(sharing.proxyModalError)
            }

            Spacing()

            let effectiveHost = (selectedSavedServer?.host ?? sharing.proxyHost).trimmingCharacters(in: .whitespacesAndNewlines)
            let effectivePort: UInt16 = selectedSavedServer?.port
                ?? (UInt16(sharing.proxyPort.trimmingCharacters(in: .whitespaces)) ?? 0)
            let effectiveIsGuest = selectedSavedServer?.isGuest ?? sharing.proxyIsGuest
            let effectiveUser = (selectedSavedServer?.username ?? sharing.proxyUsername).trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedRemote = sharing.proxyRemoteVolume.trimmingCharacters(in: .whitespacesAndNewlines)
            let canSubmit = !effectiveHost.isEmpty
                && !trimmedRemote.isEmpty
                && effectivePort > 0
                && (effectiveIsGuest || !effectiveUser.isEmpty)

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 80) {
                        sharing.showProxyVolumeModal = false
                        sharing.proxyModalError = ""
                        CloseCurrentPopup.now()
                    },
                    DialogButton(isEditing ? "Save" : "Add", minWidth: 80, enabled: canSubmit, isDefault: true) {
                        let audienceCases = AFPP2PAudience.allCases
                        let audienceIdx = Int(sharing.proxyP2PAudienceIndex)
                        let audience = (audienceIdx >= 0 && audienceIdx < audienceCases.count)
                            ? audienceCases[audienceIdx]
                            : .localLANOnly
                        let resolvedPassword: String?
                        if let srv = selectedSavedServer {
                            resolvedPassword = srv.isGuest ? nil : (
                                GUIKeychain.loadLoginPassword(account: srv.key)
                                ?? GUIKeychain.loadLoginPassword(account: srv.legacyKey)
                                ?? (sharing.proxyPassword.isEmpty ? nil : sharing.proxyPassword)
                            )
                        } else {
                            resolvedPassword = sharing.proxyIsGuest ? nil : sharing.proxyPassword
                        }
                        let cfg = RemoteAFPProxyConfig(
                            host: effectiveHost,
                            port: effectivePort,
                            remoteVolume: trimmedRemote,
                            displayName: sharing.proxyDisplayName.trimmingCharacters(in: .whitespacesAndNewlines),
                            isGuest: effectiveIsGuest,
                            username: effectiveIsGuest ? "" : effectiveUser,
                            password: nil,
                            isReadOnly: sharing.proxyIsReadOnly
                        )
                        if let editID = sharing.editingProxyVolumeID {
                            sharing.updateProxyVolume(
                                id: editID,
                                config: cfg,
                                password: resolvedPassword,
                                keepExistingPassword: sharing.proxyHasSavedPassword,
                                p2pAudience: audience
                            )
                        } else {
                            sharing.addProxyVolume(
                                config: cfg,
                                password: resolvedPassword,
                                p2pAudience: audience
                            )
                        }
                        sharing.proxyPassword = ""
                        sharing.proxyModalError = ""
                        sharing.showProxyVolumeModal = false
                        CloseCurrentPopup.now()
                    },
                ],
                width: modalW
            )
        }
    }

    private var hasSelectedVolume: Bool {
        sharing.selectedVolumeIndex >= 0 && sharing.selectedVolumeIndex < Int32(sharing.volumes.count)
    }
}
