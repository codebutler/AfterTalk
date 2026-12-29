// SettingsP2PTab.swift
// AfterTalkGUI
//
// Settings Tab 11: Serverless Peer-to-Peer (P2P) Networking configuration & Trusted Peers management.
// Consolidates the former standalone Peers window and AppleTalk P2P settings under the unified
// Platinum Services layout:
// - Common ServiceHeaderBar with 32x32 Peers icon, live status subtitle, Activity... button, Start/Stop
// - Trusted / Requests (N) / Directory (N) tabs using the Classic Mac OS 9 List -> Double-Click -> Modal pattern
// - Persistent peer actions (Copy My Peer Code, Create Invite Link..., Add Peer...)
// - Identity, Visibility, Backup/Restore, and TURN Relay configuration

import Foundation
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkP2P
import AppleTalkCore

extension SettingsScreen {
    // MARK: - Pane 11: P2P

    @UIBuilder func renderP2PHeader(width: Float) -> Void {
        let snap = p2p.snapshot
        let title: String
        let subtitle: String
        let control: SettingsServiceControl

        if snap.isRunning {
            title = "Peer Sharing is on."
            let vis = snap.visibility.displayLabel
            subtitle = p2p.statusFeedback.isEmpty
                ? "ID \(snap.fingerprint) · \(vis) · \(PlatinumForm.plural(snap.onlinePeerCount, "peer")) online · \(PlatinumForm.plural(snap.connectedRelayCount, "relay")) connected"
                : p2p.statusFeedback
            control = .running { [self] in p2p.stop() }
        } else if p2p.isStarting {
            title = "Starting Peer Sharing..."
            subtitle = p2p.statusFeedback.isEmpty
                ? "ID \(snap.fingerprint) · Connecting to signaling relays..."
                : p2p.statusFeedback
            control = .starting { [self] in p2p.stop() }
        } else {
            title = "Peer Sharing is off."
            subtitle = p2p.statusFeedback.isEmpty
                ? "ID \(snap.fingerprint) · Connect with Trusted Peers over the Internet."
                : p2p.statusFeedback
            control = .stopped(canStart: true) { [self] in p2p.start() }
        }

        renderPaneHeader(
            id: "peers",
            icon: SystemIconTextures.shared.peers32,
            title: title,
            subtitle: subtitle,
            width: width,
            monitor: SettingsMonitorAction("Activity...", tooltip: "Open Peers Activity") { [self] in
                appState.openP2PActivityWindow()
            },
            serviceControl: control
        )
    }

    @UIBuilder func renderP2PBody(width: Float) -> Void {
        let snap = p2p.snapshot
        let reqTabTitle = snap.pendingRequestCount > 0 ? "Requests (\(snap.pendingRequestCount))" : "Requests"
        let dirTabTitle = snap.directoryCount > 0 ? "Directory (\(snap.directoryCount))" : "Directory"
        let tabInnerW = max(320, width - 24)
        let boxInnerWidth = max(320, width - 20)

        // 1. Peers management tabs (Trusted / Requests / Directory) stretched to fill available height
        let availY = UI.contentRegionAvail.y
        let errorReserve: Float = p2p.errorMessage.isEmpty ? 0 : 24
        // Action button bar (~32) + Identity & Network group box (~138) + spacing (10)
        let bottomReserve: Float = 180 + errorReserve
        let tabHeight = max(210, (availY - bottomReserve).rounded(.down))

        PlatinumTabView(
            "##settings_p2p_peers_tabs",
            tabs: ["Trusted", reqTabTitle, dirTabTitle],
            selection: p2p.$selectedPeersTab,
            width: width,
            height: tabHeight
        ) { [self] in
            switch p2p.selectedPeersTab {
            case 0:
                renderP2PTrustedTab(snap: snap, innerWidth: tabInnerW)
            case 1:
                renderP2PRequestsTab(snap: snap, innerWidth: tabInnerW)
            default:
                renderP2PDirectoryTab(snap: snap, innerWidth: tabInnerW)
            }
        }

        Spacing()

        // Peer quick-action bar
        let actionOriginX = UI.cursorPos.x
        let copyPeerCodeLabel = p2p.peerCodeCopied ? "Copied!###copy_peer_code" : "Copy My Peer Code###copy_peer_code"
        Button(copyPeerCodeLabel, size: ImVec2(148, 0)) { [self] in
            p2p.copyMyPeerCode()
        }
        SameLine(spacing: 8)
        Button("Create Invite Link...", size: ImVec2(152, 0)) { [self] in
            p2p.openCreateInviteModal()
        }
        let selectedTrustedPeer: TrustedPeerRecord? = {
            guard p2p.selectedPeersTab == 0 else { return nil }
            let idx = Int(p2p.selectedTrustedIndex)
            return (idx >= 0 && idx < snap.trustedPeers.count) ? snap.trustedPeers[idx] : nil
        }()
        let peerBtnW: Float = 104
        let rightGroupW = peerBtnW * 2 + 8
        SameLine(spacing: 0)
        SetCursorPosX(max(UI.cursorPos.x + 8, actionOriginX + width - rightGroupW))
        Button("Add Peer...", size: ImVec2(peerBtnW, 0)) { [self] in
            p2p.errorMessage = ""
            p2p.showAddPeerModal = true
        }
        SameLine(spacing: 8)
        BeginDisabled(selectedTrustedPeer == nil) { [self] in
            Button("Remove Peer", size: ImVec2(peerBtnW, 0)) { [self] in
                if let peer = selectedTrustedPeer {
                    p2p.revokePeer(peer)
                    let remaining = snap.trustedPeers.count - 1
                    if remaining <= 0 {
                        p2p.selectedTrustedIndex = -1
                    } else if Int(p2p.selectedTrustedIndex) >= remaining {
                        p2p.selectedTrustedIndex = Int32(remaining - 1)
                    }
                }
            }
        }

        Spacing()

        // 2. Identity & Discovery configuration
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Visibility:", "Display Name:", "Zone Name:", "TURN Relay:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(160, boxInnerWidth - labelColX)

        PlatinumGroupBox("Identity & Network", width: width) { [self] in
            let visBinding = Binding<Int32>(
                get: { p2p.visibilityIndex },
                set: { idx in
                    guard idx != p2p.visibilityIndex else { return }
                    let all = PeerVisibility.allCases
                    if idx >= 0 && Int(idx) < all.count {
                        p2p.setVisibility(all[Int(idx)])
                    }
                }
            )
            let idBtnW: Float = 92
            let visComboW = max(140, fieldWidth - idBtnW * 2 - 16)
            Text("Visibility:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            Combo(
                "##p2p_visibility_combo",
                currentItem: visBinding,
                items: PeerVisibility.allCases.map(\.displayLabel)
            )
            .itemWidth(visComboW)
            SameLine(spacing: 8)
            Button("Export ID...", size: ImVec2(idBtnW, 0)) { [self] in
                p2p.beginExportIdentity()
            }
            SameLine(spacing: 8)
            Button("Import ID...", size: ImVec2(idBtnW, 0)) { [self] in
                p2p.beginImportIdentity()
            }

            let nameBinding = Binding<String>(
                get: { p2p.displayName },
                set: { val in
                    guard val != p2p.displayName else { return }
                    p2p.displayName = val
                    p2p.applySettingsChanges()
                }
            )
            let zoneBinding = Binding<String>(
                get: { p2p.zoneName },
                set: { val in
                    guard val != p2p.zoneName else { return }
                    p2p.zoneName = val
                    p2p.applySettingsChanges()
                }
            )
            let rowOriginX = UI.cursorPos.x
            let halfFieldW = max(120, floor((fieldWidth - 62) * 0.5))
            Text("Display Name:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            SetNextItemWidth(halfFieldW)
            InputTextWithHint("##p2p_display_name", hint: "AfterTalk Mac", text: nameBinding)
            SameLine(spacing: 12)
            Text("Zone:").alignTextToFramePadding()
            SameLine(spacing: 8)
            let zoneInputW = max(100, boxInnerWidth - (UI.cursorPos.x - rowOriginX))
            SetNextItemWidth(zoneInputW)
            InputTextWithHint("##p2p_zone_name", hint: "AfterTalk", text: zoneBinding)

            let turnHostBinding = Binding<String>(
                get: { p2p.turnHost },
                set: { val in
                    guard val != p2p.turnHost else { return }
                    p2p.turnHost = val
                    p2p.applySettingsChanges()
                }
            )
            let relayOnlyBinding = Binding<Bool>(
                get: { p2p.turnRelayOnly },
                set: { val in
                    guard val != p2p.turnRelayOnly else { return }
                    p2p.turnRelayOnly = val
                    p2p.applySettingsChanges()
                }
            )
            Text("TURN Relay:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            SetNextItemWidth(max(120, fieldWidth - 110))
            InputTextWithHint("##p2p_turn_host", hint: "Optional TURN server host", text: turnHostBinding)
            SameLine(spacing: 8)
            Checkbox("Relay Only", value: relayOnlyBinding)

            let gameModeBinding = Binding<Bool>(
                get: { p2p.gameModeEnabled },
                set: { val in
                    guard val != p2p.gameModeEnabled else { return }
                    p2p.setGameMode(val)
                }
            )
            let gameModeLabel = (!p2p.gameModeEnabled && snap.gameModeAutoEngaged)
                ? "Game Mode (Low-Latency DDP Priority — Auto-Active)"
                : "Game Mode (Low-Latency DDP Priority)"
            SetCursorPosX(UI.cursorPos.x + labelColX)
            Checkbox(gameModeLabel, value: gameModeBinding)
        }

        renderPaneError(p2p.errorMessage)

        // Detail & action modals
        renderP2PTrustedDetailModal(snap: snap)
        renderP2PRequestDetailModal(snap: snap)
        renderP2PDirectoryDetailModal(snap: snap)
        renderP2PCreateInviteModal()
        renderP2PAddPeerModal()
        renderP2PBackupPassphraseModal()
    }

    // MARK: - Tab 0: Trusted (Clean List Only -> Double-Click for Details Dialog)

    @UIBuilder private func renderP2PTrustedTab(snap: P2PSnapshot, innerWidth: Float) -> Void {
        let tableHeight = max(120, UI.contentRegionAvail.y)
        ListFontScope { [self] in
            Table(
                "##p2p_trusted_table",
                columns: 3,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(innerWidth, tableHeight)
            ) { [self] in
                TableSetupColumn("Peer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.38)
                TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.24)
                TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.38)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if snap.trustedPeers.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("No trusted peers yet. Click Add Peer... or browse Directory.")
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<snap.trustedPeers.count) { i in
                        let peer = snap.trustedPeers[i]
                        let connState = snap.connectionStates[peer.peerID] ?? .offline
                        let isSel = (p2p.selectedTrustedIndex == Int32(i))
                        let textCol = UI.platinumRowTextColor(selected: isSel)
                        TableNextRow()
                        if isSel {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }
                        TableNextColumn()
                        let dotColor = p2pStatusColor(for: connState)
                        let peerIcon = SystemIconTextures.shared.peer16
                        Canvas(width: 26, height: 14) { dl, rect in
                            dl.pointee.AddCircleFilled(
                                ImVec2(rect.minX + 4, rect.minY + 7),
                                3.5,
                                dotColor,
                                12
                            )
                            dl.pointee.AddImage(
                                ImTextureRef(peerIcon),
                                ImVec2(rect.minX + 12, rect.minY),
                                ImVec2(rect.minX + 26, rect.minY + 14),
                                ImVec2(0, 0),
                                ImVec2(1, 1),
                                0xFFFFFFFF
                            )
                        }
                        SameLine(spacing: 5)
                        Selectable(
                            "\(peer.displayName)##trusted_\(i)",
                            selected: .constant(isSel),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue |
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                        ) {
                            p2p.selectedTrustedIndex = Int32(i)
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        .onDoubleClicked {
                            p2p.selectedTrustedIndex = Int32(i)
                            p2p.detailTrustedPeerID = peer.peerID
                            p2p.showTrustedDetailModal = true
                        }

                        TableNextColumn()
                        Text(peer.zoneName.isEmpty ? "—" : peer.zoneName)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(connState.displayLabel)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    // MARK: - Tab 1: Requests (N) (Clean List Only -> Double-Click for Verification Dialog)

    @UIBuilder private func renderP2PRequestsTab(snap: P2PSnapshot, innerWidth: Float) -> Void {
        let allRequests = snap.incomingRequests + snap.outgoingRequests
        let tableHeight = max(120, UI.contentRegionAvail.y)

        ListFontScope { [self] in
            Table(
                "##p2p_requests_table",
                columns: 4,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(innerWidth, tableHeight)
            ) { [self] in
                TableSetupColumn("Peer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.22)
                TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 74)
                TableSetupColumn("Note", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if allRequests.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("No pending trust requests.")
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<allRequests.count) { i in
                        let req = allRequests[i]
                        let isSel = (p2p.selectedRequestIndex == Int32(i))
                        let textCol = UI.platinumRowTextColor(selected: isSel)
                        TableNextRow()
                        if isSel {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.peer16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Selectable(
                            "\(req.displayName)##req_\(i)",
                            selected: .constant(isSel),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue |
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                        ) {
                            p2p.selectedRequestIndex = Int32(i)
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        .onDoubleClicked {
                            p2p.selectedRequestIndex = Int32(i)
                            p2p.detailRequestPeerID = req.peerID
                            p2p.detailRequestDirection = req.direction
                            p2p.showRequestDetailModal = true
                        }

                        TableNextColumn()
                        Text(req.zoneName.isEmpty ? "—" : req.zoneName)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(req.direction == .incoming ? "Incoming" : "Outgoing")
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(req.note.isEmpty ? "—" : req.note)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    // MARK: - Tab 2: Directory (N) (Clean List Only -> Double-Click for Connect/Request Dialog)

    @UIBuilder private func renderP2PDirectoryTab(snap: P2PSnapshot, innerWidth: Float) -> Void {
        let query = p2p.directorySearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = snap.directoryPeers.filter { card in
            if query.isEmpty { return true }
            return card.displayName.lowercased().contains(query)
                || card.zoneName.lowercased().contains(query)
                || card.note.lowercased().contains(query)
                || card.fingerprint.lowercased().contains(query)
        }

        Text("Search:").alignTextToFramePadding()
        SameLine(spacing: 8)
        SetNextItemWidth(max(160, innerWidth - 62))
        InputTextWithHint("##p2p_dir_search", hint: "Filter by name, zone, or note...", text: p2p.$directorySearch)

        Spacing()

        let dirTableHeight = max(110, UI.contentRegionAvail.y)
        ListFontScope { [self] in
            Table(
                "##p2p_directory_table",
                columns: 4,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(innerWidth, dirTableHeight)
            ) { [self] in
                TableSetupColumn("Peer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.36)
                TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.24)
                TableSetupColumn("Access", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 80)
                TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 88)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if filtered.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled(snap.isRunning ? "No peers found in Directory." : "Start Peer Sharing to browse Directory.")
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<filtered.count) { i in
                        let card = filtered[i]
                        let isTrusted = snap.trustedPeers.contains { $0.peerID == card.peerID }
                        let isPending = snap.outgoingRequests.contains { $0.peerID == card.peerID }
                        let isSel = (p2p.selectedDirectoryIndex == Int32(i))
                        let textCol = UI.platinumRowTextColor(selected: isSel)
                        TableNextRow()
                        if isSel {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.peer16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Selectable(
                            "\(card.displayName)##dir_\(i)",
                            selected: .constant(isSel),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue |
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                        ) {
                            p2p.selectedDirectoryIndex = Int32(i)
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        .onDoubleClicked {
                            p2p.selectedDirectoryIndex = Int32(i)
                            p2p.detailDirectoryPeerID = card.peerID
                            p2p.directoryRequestNoteDraft = ""
                            p2p.showDirectoryDetailModal = true
                        }

                        TableNextColumn()
                        Text(card.zoneName.isEmpty ? "—" : card.zoneName)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(card.isPublicOpen ? "Public" : "Approval")
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        let statusStr = isTrusted ? "Trusted" : (isPending ? "Requested" : "Online")
                        if isSel {
                            Text(statusStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        } else if isTrusted || isPending {
                            TextDisabled(statusStr)
                        } else {
                            Text(statusStr)
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
        }
    }

    // MARK: - Modal 1: Trusted Peer Details

    @UIBuilder private func renderP2PTrustedDetailModal(snap: P2PSnapshot) -> Void {
        OpenPopupTrigger("Trusted Peer###p2p_trusted_detail_modal", trigger: p2p.$showTrustedDetailModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Trusted Peer###p2p_trusted_detail_modal", flags: modalFlags) { [self] in
            if let peer = snap.trustedPeers.first(where: { $0.peerID == p2p.detailTrustedPeerID }) {
                let connState = snap.connectionStates[peer.peerID] ?? .offline
                let aliases = snap.activeAliases[peer.peerID] ?? []
                let modalW: Float = 420

                Image(textureID: SystemIconTextures.shared.peer16, size: ImVec2(16, 16))
                SameLine(spacing: 8)
                Group {
                    Text(peer.displayName)
                    Caption("\(connState.displayLabel)  ·  Zone: \(peer.zoneName.isEmpty ? "—" : peer.zoneName)")
                }

                Spacing()
                renderP2PFingerprintBox(peerID: peer.peerID, shortFingerprint: peer.fingerprint, width: modalW)

                if let firstRemapped = aliases.first(where: { !$0.isIdentity }) {
                    Spacing()
                    Caption("Auto-remapped colliding range \(firstRemapped.remoteRange.start)–\(firstRemapped.remoteRange.end) to \(firstRemapped.localAliasRange.start)–\(firstRemapped.localAliasRange.end)")
                }

                Spacing()
                PlatinumGroupBox("Permissions", width: modalW) { [self] in
                    let appleShareBinding = Binding<Bool>(
                        get: { peer.permissions.allowAppleShare },
                        set: { val in
                            if val != peer.permissions.allowAppleShare {
                                p2p.updatePermission(peerID: peer.peerID) { $0.allowAppleShare = val }
                            }
                        }
                    )
                    let printBinding = Binding<Bool>(
                        get: { peer.permissions.allowPrinting },
                        set: { val in
                            if val != peer.permissions.allowPrinting {
                                p2p.updatePermission(peerID: peer.peerID) { $0.allowPrinting = val }
                            }
                        }
                    )
                    let bridgeBinding = Binding<Bool>(
                        get: { peer.permissions.allowRouterBridge },
                        set: { val in
                            if val != peer.permissions.allowRouterBridge {
                                p2p.updatePermission(peerID: peer.peerID) { $0.allowRouterBridge = val }
                            }
                        }
                    )
                    Checkbox("AppleShare", value: appleShareBinding)
                    SameLine(spacing: 18)
                    Checkbox("Printing", value: printBinding)
                    SameLine(spacing: 18)
                    Checkbox("Bridge Local Macs", value: bridgeBinding)
                }

                Spacing()
                BeginDisabled(!connState.isConnected) { [self] in
                    Button("Open in Chooser", size: ImVec2(128, 0)) { [self] in
                        p2p.showTrustedDetailModal = false
                        CloseCurrentPopup.now()
                        appState.openChooserForP2PPeer(peerID: peer.peerID, displayName: peer.displayName)
                    }
                }
                SameLine(spacing: 8)
                Button("Remove", size: ImVec2(76, 0)) { [self] in
                    p2p.revokePeer(peer)
                    p2p.showTrustedDetailModal = false
                    CloseCurrentPopup.now()
                }
                SameLine(spacing: 8)
                Button("Block", size: ImVec2(68, 0)) { [self] in
                    p2p.blockPeer(peerID: peer.peerID, displayName: peer.displayName)
                    p2p.showTrustedDetailModal = false
                    CloseCurrentPopup.now()
                }
                let doneW: Float = 80
                SameLine(offsetFromStartX: PlatinumForm.windowPadX + modalW - doneW)
                Button("Done", size: ImVec2(doneW, 0)) { [self] in
                    p2p.showTrustedDetailModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            } else {
                TextDisabled("Peer is no longer in your Trusted list.")
                Spacing()
                Button("Done", size: ImVec2(80, 0)) { [self] in
                    p2p.showTrustedDetailModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            }
        }
    }

    // MARK: - Modal 2: Trust Request Details (Full Public Key Fingerprint Verification)

    @UIBuilder private func renderP2PRequestDetailModal(snap: P2PSnapshot) -> Void {
        OpenPopupTrigger("Trust Request###p2p_request_detail_modal", trigger: p2p.$showRequestDetailModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Trust Request###p2p_request_detail_modal", flags: modalFlags) { [self] in
            let pool = p2p.detailRequestDirection == .incoming ? snap.incomingRequests : snap.outgoingRequests
            if let req = pool.first(where: { $0.peerID == p2p.detailRequestPeerID }) {
                let modalW: Float = 436

                Image(textureID: SystemIconTextures.shared.peer16, size: ImVec2(16, 16))
                SameLine(spacing: 8)
                Group {
                    Text(req.displayName)
                    let dirCopy = req.direction == .incoming ? "Incoming Trust Request" : "Outgoing Trust Request"
                    Caption("\(dirCopy)  ·  Zone: \(req.zoneName.isEmpty ? "—" : req.zoneName)")
                }

                if !req.note.isEmpty {
                    Spacing()
                    TextWrapped("\"\(req.note)\"")
                }

                Spacing()
                renderP2PFingerprintBox(peerID: req.peerID, shortFingerprint: req.fingerprint, width: modalW)

                if req.direction == .incoming {
                    let draft = p2p.requestDraftPermissions[req.peerID] ?? req.draftPermissions
                    Spacing()
                    PlatinumGroupBox("Grant Permissions", width: modalW) { [self] in
                        let asBind = Binding<Bool>(
                            get: { (p2p.requestDraftPermissions[req.peerID] ?? draft).allowAppleShare },
                            set: { val in
                                var p = p2p.requestDraftPermissions[req.peerID] ?? draft
                                if p.allowAppleShare != val {
                                    p.allowAppleShare = val
                                    p2p.requestDraftPermissions[req.peerID] = p
                                }
                            }
                        )
                        let prBind = Binding<Bool>(
                            get: { (p2p.requestDraftPermissions[req.peerID] ?? draft).allowPrinting },
                            set: { val in
                                var p = p2p.requestDraftPermissions[req.peerID] ?? draft
                                if p.allowPrinting != val {
                                    p.allowPrinting = val
                                    p2p.requestDraftPermissions[req.peerID] = p
                                }
                            }
                        )
                        let brBind = Binding<Bool>(
                            get: { (p2p.requestDraftPermissions[req.peerID] ?? draft).allowRouterBridge },
                            set: { val in
                                var p = p2p.requestDraftPermissions[req.peerID] ?? draft
                                if p.allowRouterBridge != val {
                                    p.allowRouterBridge = val
                                    p2p.requestDraftPermissions[req.peerID] = p
                                }
                            }
                        )
                        Checkbox("AppleShare", value: asBind)
                        SameLine(spacing: 18)
                        Checkbox("Printing", value: prBind)
                        SameLine(spacing: 18)
                        Checkbox("Bridge Local Macs", value: brBind)
                    }

                    Spacing()
                    Button("Block", size: ImVec2(68, 0)) { [self] in
                        p2p.blockPeer(peerID: req.peerID, displayName: req.displayName)
                        p2p.showRequestDetailModal = false
                        CloseCurrentPopup.now()
                    }
                    SameLine(spacing: 8)
                    Button("Ignore", size: ImVec2(72, 0)) { [self] in
                        p2p.ignoreRequest(req)
                        p2p.showRequestDetailModal = false
                        CloseCurrentPopup.now()
                    }
                    let cancelW: Float = 76
                    let approveW: Float = 88
                    SameLine(offsetFromStartX: PlatinumForm.windowPadX + modalW - approveW - cancelW - 8)
                    Button("Cancel", size: ImVec2(cancelW, 0)) { [self] in
                        p2p.showRequestDetailModal = false
                        CloseCurrentPopup.now()
                    }
                    SameLine(spacing: 8)
                    Button("Approve", size: ImVec2(approveW, 0)) { [self] in
                        p2p.approveRequest(req)
                        p2p.showRequestDetailModal = false
                        CloseCurrentPopup.now()
                    }
                    .isDefault(true)
                } else {
                    Spacing()
                    Caption("Waiting for \(req.displayName) to approve your request.")
                    Spacing()
                    DialogButtonBar(
                        leading: [
                            DialogButton("Cancel Request", minWidth: 118) {
                                p2p.cancelOutgoing(req)
                                p2p.showRequestDetailModal = false
                                CloseCurrentPopup.now()
                            },
                        ],
                        trailing: [
                            DialogButton("Done", minWidth: 80, isDefault: true) {
                                p2p.showRequestDetailModal = false
                                CloseCurrentPopup.now()
                            },
                        ],
                        width: modalW
                    )
                }
            } else {
                TextDisabled("Request is no longer pending.")
                Spacing()
                Button("Done", size: ImVec2(80, 0)) { [self] in
                    p2p.showRequestDetailModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            }
        }
    }

    // MARK: - Modal 3: Directory Peer Details

    @UIBuilder private func renderP2PDirectoryDetailModal(snap: P2PSnapshot) -> Void {
        OpenPopupTrigger("Directory Peer###p2p_directory_detail_modal", trigger: p2p.$showDirectoryDetailModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Directory Peer###p2p_directory_detail_modal", flags: modalFlags) { [self] in
            if let card = snap.directoryPeers.first(where: { $0.peerID == p2p.detailDirectoryPeerID }) {
                let isTrusted = snap.trustedPeers.contains { $0.peerID == card.peerID }
                let isPending = snap.outgoingRequests.contains { $0.peerID == card.peerID }
                let modalW: Float = 420

                Image(textureID: SystemIconTextures.shared.peer16, size: ImVec2(16, 16))
                SameLine(spacing: 8)
                Group {
                    Text(card.displayName)
                    let modeStr = card.isPublicOpen ? "Public Access" : "Requires Approval"
                    Caption("\(modeStr)  ·  Zone: \(card.zoneName.isEmpty ? "—" : card.zoneName)")
                }

                if !card.note.isEmpty {
                    Spacing()
                    TextWrapped(card.note)
                }
                if !card.services.isEmpty {
                    Spacing()
                    Caption("Services: \(card.services.joined(separator: ", "))")
                }

                Spacing()
                renderP2PFingerprintBox(peerID: card.peerID, shortFingerprint: card.fingerprint, width: modalW)

                if !card.isPublicOpen && !isTrusted && !isPending {
                    Spacing()
                    Text("Greeting note:")
                    SetNextItemWidth(modalW)
                    InputTextWithHint("##p2p_dir_req_note", hint: "Optional message included with your request...", text: p2p.$directoryRequestNoteDraft)
                }

                Spacing()
                if isTrusted || isPending {
                    DialogButtonBar(
                        trailing: [
                            DialogButton("Done", minWidth: 80, isDefault: true) {
                                p2p.showDirectoryDetailModal = false
                                CloseCurrentPopup.now()
                            },
                        ],
                        width: modalW
                    )
                } else {
                    let confirmLabel = card.isPublicOpen ? "Connect" : "Send Request"
                    DialogButtonBar(
                        trailing: [
                            DialogButton("Cancel", minWidth: 80) {
                                p2p.showDirectoryDetailModal = false
                                CloseCurrentPopup.now()
                            },
                            DialogButton(confirmLabel, minWidth: 112, isDefault: true) {
                                p2p.requestDirectoryPeer(card, customNote: p2p.directoryRequestNoteDraft)
                                p2p.showDirectoryDetailModal = false
                                CloseCurrentPopup.now()
                            },
                        ],
                        width: modalW
                    )
                }
            } else {
                TextDisabled("Peer is no longer listed in Directory.")
                Spacing()
                Button("Done", size: ImVec2(80, 0)) { [self] in
                    p2p.showDirectoryDetailModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            }
        }
    }

    // MARK: - Modal 4: Create One-Time Invite Link

    @UIBuilder private func renderP2PCreateInviteModal() -> Void {
        OpenPopupTrigger("Create Invite Link###p2p_create_invite_modal", trigger: p2p.$showCreateInviteModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Create Invite Link###p2p_create_invite_modal", flags: modalFlags) { [self] in
            let modalW: Float = 420
            Caption("Single-use link (expires in 7 days). A friend who pastes this link is automatically approved once with the permissions below.", wrapped: true)

            Spacing()
            PlatinumGroupBox("Preset Permissions", width: modalW) { [self] in
                let asBind = Binding<Bool>(
                    get: { p2p.inviteAllowAppleShare },
                    set: { val in
                        if val != p2p.inviteAllowAppleShare {
                            p2p.inviteAllowAppleShare = val
                            p2p.regenerateInviteLink()
                        }
                    }
                )
                let prBind = Binding<Bool>(
                    get: { p2p.inviteAllowPrinting },
                    set: { val in
                        if val != p2p.inviteAllowPrinting {
                            p2p.inviteAllowPrinting = val
                            p2p.regenerateInviteLink()
                        }
                    }
                )
                let brBind = Binding<Bool>(
                    get: { p2p.inviteAllowBridge },
                    set: { val in
                        if val != p2p.inviteAllowBridge {
                            p2p.inviteAllowBridge = val
                            p2p.regenerateInviteLink()
                        }
                    }
                )
                Checkbox("AppleShare", value: asBind)
                SameLine(spacing: 18)
                Checkbox("Printing", value: prBind)
                SameLine(spacing: 18)
                Checkbox("Bridge Local Macs", value: brBind)
            }

            Spacing()
            Text("One-Time Invite Link:")
            SetNextItemWidth(modalW)
            InputText(
                "##p2p_generated_invite",
                text: p2p.$generatedInviteURI,
                flags: ImGuiInputTextFlags(ImGuiInputTextFlags_ReadOnly.rawValue)
            )

            Spacing()
            DialogButtonBar(
                trailing: [
                    DialogButton("Done", minWidth: 80) {
                        p2p.showCreateInviteModal = false
                        CloseCurrentPopup.now()
                    },
                    DialogButton("Copy Link", minWidth: 100, isDefault: true) {
                        p2p.copyGeneratedInviteLink()
                        p2p.showCreateInviteModal = false
                        CloseCurrentPopup.now()
                    },
                ],
                width: modalW
            )
        }
    }

    // MARK: - Modal 5: Add Peer

    @UIBuilder private func renderP2PAddPeerModal() -> Void {
        OpenPopupTrigger("Add Peer###p2p_add_peer_modal", trigger: p2p.$showAddPeerModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Add Peer###p2p_add_peer_modal", flags: modalFlags) { [self] in
            Text("Paste a friend's Peer Code or One-Time Invite Link:")
            Spacing()
            SetNextItemWidth(400)
            InputTextWithHint("##p2p_add_code", hint: "aft1... or aftertalk://peer/...", text: p2p.$addPeerCodeDraft)
            Spacing()
            Text("Greeting note:")
            SetNextItemWidth(400)
            InputTextWithHint("##p2p_add_note", hint: "Hey, it's Eric from 68kMLA!", text: p2p.$addPeerNoteDraft)

            if !p2p.errorMessage.isEmpty {
                Spacing()
                Text(p2p.errorMessage)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            Spacing()
            let canSend = !p2p.addPeerCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 80) {
                        p2p.showAddPeerModal = false
                        CloseCurrentPopup.now()
                    },
                    DialogButton("Send Request", minWidth: 112, enabled: canSend, isDefault: true) {
                        p2p.sendTrustRequestFromDraft()
                        CloseCurrentPopup.now()
                    },
                ],
                width: 400
            )
        }
    }

    // MARK: - Modal 6: Identity Backup Passphrase

    @UIBuilder private func renderP2PBackupPassphraseModal() -> Void {
        OpenPopupTrigger("Identity Backup###p2p_backup_modal", trigger: p2p.$showBackupPassphraseModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Identity Backup###p2p_backup_modal", flags: modalFlags) { [self] in
            let title = p2p.backupModalIsImport
                ? "Enter passphrase to restore identity backup:"
                : "Choose a passphrase to encrypt your identity backup:"
            Text(title)
            Spacing()
            SetNextItemWidth(320)
            InputText("##p2p_backup_pass", text: p2p.$backupPassphraseDraft, flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue))
            Spacing()
            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 80) {
                        p2p.showBackupPassphraseModal = false
                        CloseCurrentPopup.now()
                    },
                    DialogButton(p2p.backupModalIsImport ? "Import" : "Export", minWidth: 88, enabled: !p2p.backupPassphraseDraft.isEmpty, isDefault: true) {
                        p2p.confirmBackupPassphrase()
                        CloseCurrentPopup.now()
                    },
                ],
                width: 320
            )
        }
    }

    // MARK: - Shared Fingerprint Verification Box & Status Colors

    @UIBuilder private func renderP2PFingerprintBox(peerID: String, shortFingerprint: String, width: Float) -> Void {
        let full = P2PService.formattedFullPublicKey(peerID)
        PlatinumGroupBox("Public Key Fingerprint — \(shortFingerprint)", width: width) {
            GenevaScope {
                Text(full.line1)
                Text(full.line2)
            }
        }
    }

    private func p2pStatusColor(for state: PeerConnectionState) -> ImU32 {
        switch state {
        case .connectedDirect: return 0xFF3CB844
        case .connectedRelayed: return 0xFF289EE0
        case .connecting: return 0xFF33B8E8
        case .natBlockedTurnNeeded: return 0xFF2A2ACC
        case .offline: return 0xFF999999
        }
    }
}
