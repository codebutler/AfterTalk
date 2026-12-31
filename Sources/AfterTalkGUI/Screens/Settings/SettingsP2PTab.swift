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
                ? "ID \(snap.fingerprint), \(vis), \(PlatinumForm.plural(snap.onlinePeerCount, "peer")) online, \(PlatinumForm.plural(snap.connectedRelayCount, "relay")) connected"
                : p2p.statusFeedback
            control = .running { [self] in p2p.stop() }
        } else if p2p.isStarting {
            title = "Starting Peer Sharing..."
            subtitle = p2p.statusFeedback.isEmpty
                ? "ID \(snap.fingerprint), Connecting to signaling relays..."
                : p2p.statusFeedback
            control = .starting { [self] in p2p.stop() }
        } else {
            title = "Peer Sharing is off."
            subtitle = p2p.statusFeedback.isEmpty
                ? "ID \(snap.fingerprint), Connect with Trusted Peers over the Internet."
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
        // Storage errors name a file, so they can take more than one line.
        let statusError = p2p.statusError
        let errorReserve: Float = statusError.isEmpty
            ? 0 : max(24, UI.calcTextSize(statusError, wrapWidth: width).y + 10)
        let tabHeight: Float = errorReserve > 0
            ? max(200, (UI.contentRegionAvail.y - errorReserve - 2).rounded(.down))
            : -2

        PlatinumTabView(
            "##settings_p2p_peers_tabs",
            tabs: ["Settings", "Trusted", reqTabTitle, dirTabTitle],
            selection: p2p.$selectedPeersTab,
            width: width,
            height: tabHeight
        ) { [self] in
            switch p2p.selectedPeersTab {
            case 0:
                renderP2PSettingsTab(snap: snap, innerWidth: tabInnerW)
            case 1:
                renderP2PTrustedTab(snap: snap, innerWidth: tabInnerW)
            case 2:
                renderP2PRequestsTab(snap: snap, innerWidth: tabInnerW)
            default:
                renderP2PDirectoryTab(snap: snap, innerWidth: tabInnerW)
            }
        }

        renderPaneError(statusError)

        // Detail & action modals
        renderP2PTrustedDetailModal(snap: snap)
        renderP2PRequestDetailModal(snap: snap)
        renderP2PDirectoryDetailModal(snap: snap)
        renderP2PCreateInviteModal()
        renderP2PAddPeerModal()
        renderP2PBackupPassphraseModal()
    }

    // MARK: - Tab 0: Settings (Identity, Visibility, Peer Code, Backup/Restore, TURN & LAN Bridging)

    @UIBuilder private func renderP2PSettingsTab(snap: P2PSnapshot, innerWidth: Float) -> Void {
        let boxInnerWidth = max(240, innerWidth - 20)
        let labelColX = PlatinumForm.labelColumnX(
            labels: ["Display Name:", "Visibility:", "Peer ID:", "TURN Relay:"],
            startX: 0,
            gap: 10
        )
        let fieldWidth = max(160, boxInnerWidth - labelColX)

        PlatinumGroupBox("Peer Identity", width: innerWidth) { [self] in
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
            Text("Visibility:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            Combo(
                "##p2p_visibility_combo",
                currentItem: visBinding,
                items: PeerVisibility.allCases.map(\.displayLabel)
            )
            .itemWidth(fieldWidth)

            Spacing()

            let idRowOriginX = UI.cursorPos.x
            let copyW: Float = 148
            let idBtnW: Float = 92
            let rightClusterW = copyW + idBtnW * 2 + 16
            Text("Peer ID:").alignTextToFramePadding()
            SameLine(offsetFromStartX: labelColX)
            Text(snap.fingerprint.isEmpty ? "—" : snap.fingerprint).alignTextToFramePadding()
            SameLine(spacing: 0)
            SetCursorPosX(max(UI.cursorPos.x + 8, idRowOriginX + boxInnerWidth - rightClusterW))
            let copyPeerCodeLabel = p2p.peerCodeCopied ? "Copied!###copy_peer_code" : "Copy My Peer Code###copy_peer_code"
            Button(copyPeerCodeLabel, size: ImVec2(copyW, 0)) { [self] in
                p2p.copyMyPeerCode()
            }
            SameLine(spacing: 8)
            Button("Export ID...", size: ImVec2(idBtnW, 0)) { [self] in
                p2p.beginExportIdentity()
            }
            SameLine(spacing: 8)
            Button("Import ID...", size: ImVec2(idBtnW, 0)) { [self] in
                p2p.beginImportIdentity()
            }
        }

        Spacing()

        PlatinumGroupBox("Network & LAN Bridging", width: innerWidth) { [self] in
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

            Spacing()

            let autoBridgeBinding = Binding<Bool>(
                get: { p2p.autoLANBridgeEnabled },
                set: { val in
                    p2p.setAutoLANBridgeEnabled(val)
                }
            )
            Checkbox("Automatically bridge local AppleTalk LAN for bridged peers", value: autoBridgeBinding)
        }
    }

    // MARK: - Shared Peer List Action Bar (Trusted, Requests, Directory)

    @UIBuilder private func renderP2PPeerActionBar(
        innerWidth: Float,
        showRemovePeer: Bool = false,
        selectedTrustedPeer: TrustedPeerRecord? = nil,
        snap: P2PSnapshot
    ) -> Void {
        let actionOriginX = UI.cursorPos.x
        Button("Create Invite Link...", size: ImVec2(152, 0)) { [self] in
            p2p.openCreateInviteModal()
        }
        let peerBtnW: Float = 104
        let rightGroupW = showRemovePeer ? (peerBtnW * 2 + 8) : peerBtnW
        SameLine(spacing: 0)
        SetCursorPosX(max(UI.cursorPos.x + 8, actionOriginX + innerWidth - rightGroupW))
        Button("Add Peer...", size: ImVec2(peerBtnW, 0)) { [self] in
            p2p.errorMessage = ""
            p2p.showAddPeerModal = true
        }
        if showRemovePeer {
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
        }
    }

    // MARK: - Tab 1: Trusted (Clean List -> Double-Click for Details Dialog)

    @UIBuilder private func renderP2PTrustedTab(snap: P2PSnapshot, innerWidth: Float) -> Void {
        let tableHeight = max(140, (UI.contentRegionAvail.y - 34).rounded(.down))
        let selectedTrustedPeer: TrustedPeerRecord? = {
            let idx = Int(p2p.selectedTrustedIndex)
            return (idx >= 0 && idx < snap.trustedPeers.count) ? snap.trustedPeers[idx] : nil
        }()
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

        Spacing()
        renderP2PPeerActionBar(
            innerWidth: innerWidth,
            showRemovePeer: true,
            selectedTrustedPeer: selectedTrustedPeer,
            snap: snap
        )
    }

    // MARK: - Tab 2: Requests (N) (Clean List -> Double-Click for Verification Dialog)

    @UIBuilder private func renderP2PRequestsTab(snap: P2PSnapshot, innerWidth: Float) -> Void {
        let allRequests = snap.incomingRequests + snap.outgoingRequests
        let tableHeight = max(140, (UI.contentRegionAvail.y - 34).rounded(.down))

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
                        Text(req.direction == .incoming ? "Incoming" : req.isWaitingToBeSent ? "Not sent" : "Outgoing")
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

        Spacing()

        let selectedRequest: PendingTrustRequest? = {
            let idx = Int(p2p.selectedRequestIndex)
            return (idx >= 0 && idx < allRequests.count) ? allRequests[idx] : nil
        }()
        let selectedIncoming: PendingTrustRequest? = (selectedRequest?.direction == .incoming) ? selectedRequest : nil
        let actionOriginX = UI.cursorPos.x
        let acceptW: Float = 84
        let rejectW: Float = 84
        let totalBtnsW = acceptW + rejectW + 8
        SetCursorPosX(max(actionOriginX, actionOriginX + innerWidth - totalBtnsW))
        BeginDisabled(selectedIncoming == nil) { [self] in
            Button("Accept##p2p_req_accept", size: ImVec2(acceptW, 0)) { [self] in
                if let req = selectedIncoming {
                    p2p.approveRequest(req)
                    let remaining = allRequests.count - 1
                    if remaining <= 0 {
                        p2p.selectedRequestIndex = -1
                    } else if Int(p2p.selectedRequestIndex) >= remaining {
                        p2p.selectedRequestIndex = Int32(remaining - 1)
                    }
                }
            }
            SameLine(spacing: 8)
            Button("Reject##p2p_req_reject", size: ImVec2(rejectW, 0)) { [self] in
                if let req = selectedIncoming {
                    p2p.ignoreRequest(req)
                    let remaining = allRequests.count - 1
                    if remaining <= 0 {
                        p2p.selectedRequestIndex = -1
                    } else if Int(p2p.selectedRequestIndex) >= remaining {
                        p2p.selectedRequestIndex = Int32(remaining - 1)
                    }
                }
            }
        }
    }

    // MARK: - Tab 3: Directory (N) (Clean List -> Double-Click for Connect/Request Dialog)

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

        let dirTableHeight = max(120, (UI.contentRegionAvail.y - 34).rounded(.down))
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
                        let statusStr = p2p.directoryStatus(for: card)
                        if isSel {
                            Text(statusStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        } else if ["Trusted", "Requested", "Incompatible"].contains(statusStr) {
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

        Spacing()
        renderP2PPeerActionBar(innerWidth: innerWidth, snap: snap)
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
                    Caption("\(connState.displayLabel), Zone: \(peer.zoneName.isEmpty ? "—" : peer.zoneName)")
                }

                if case .incompatible(let problem) = connState {
                    Spacing()
                    TextWrapped(problem.message)
                }

                if let firstRemapped = aliases.first(where: { !$0.isIdentity }) {
                    Spacing()
                    Caption("Auto-remapped colliding range \(firstRemapped.remoteRange.start)–\(firstRemapped.remoteRange.end) to \(firstRemapped.localAliasRange.start)–\(firstRemapped.localAliasRange.end)")
                }

                Spacing()
                renderP2PFingerprintBox(peerID: peer.peerID, shortFingerprint: peer.fingerprint, width: modalW)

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

                DialogButtonBar(
                    leading: [
                        DialogButton("Open in Chooser", minWidth: 128, enabled: connState.isConnected) { [self] in
                            p2p.showTrustedDetailModal = false
                            CloseCurrentPopup.now()
                            appState.openChooserForP2PPeer(peerID: peer.peerID, displayName: peer.displayName)
                        },
                        DialogButton("Remove", minWidth: 76) { [self] in
                            p2p.revokePeer(peer)
                            p2p.showTrustedDetailModal = false
                            CloseCurrentPopup.now()
                        },
                        DialogButton("Block", minWidth: 68) { [self] in
                            p2p.blockPeer(peerID: peer.peerID, displayName: peer.displayName)
                            p2p.showTrustedDetailModal = false
                            CloseCurrentPopup.now()
                        },
                    ],
                    trailing: [
                        DialogButton("Done", minWidth: 80, isDefault: true) { [self] in
                            p2p.showTrustedDetailModal = false
                            CloseCurrentPopup.now()
                        },
                    ],
                    width: modalW
                )
            } else {
                TextDisabled("Peer is no longer in your Trusted list.")
                DialogButtonBar(
                    trailing: [
                        DialogButton("Done", minWidth: 80, isDefault: true) { [self] in
                            p2p.showTrustedDetailModal = false
                            CloseCurrentPopup.now()
                        },
                    ]
                )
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
                    Caption("\(dirCopy), Zone: \(req.zoneName.isEmpty ? "—" : req.zoneName)")
                }

                if !req.note.isEmpty {
                    Spacing()
                    let noteFont = AppFonts.genevaList ?? AppFonts.geneva
                    let wrapW = max(120, modalW - 18)
                    let lines = max(1, Int((UI.calcTextSize(req.note, font: noteFont).x / wrapW).rounded(.up)))
                    let wellH = min(84, max(32, Float(lines) * 18 + 14))
                    Child(
                        "##p2p_req_note_well",
                        size: ImVec2(modalW, wellH),
                        childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
                    ) {
                        WithFont(noteFont) {
                            TextWrapped(req.note)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(8, 6))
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

                    DialogButtonBar(
                        leading: [
                            DialogButton("Block", minWidth: 68) { [self] in
                                p2p.blockPeer(peerID: req.peerID, displayName: req.displayName)
                                p2p.showRequestDetailModal = false
                                CloseCurrentPopup.now()
                            },
                            DialogButton("Ignore", minWidth: 72) { [self] in
                                p2p.ignoreRequest(req)
                                p2p.showRequestDetailModal = false
                                CloseCurrentPopup.now()
                            },
                        ],
                        trailing: [
                            DialogButton("Cancel", minWidth: 76) { [self] in
                                p2p.showRequestDetailModal = false
                                CloseCurrentPopup.now()
                            },
                            DialogButton("Approve", minWidth: 88, isDefault: true) { [self] in
                                p2p.approveRequest(req)
                                p2p.showRequestDetailModal = false
                                CloseCurrentPopup.now()
                            },
                        ],
                        width: modalW
                    )
                } else {
                    Spacing()
                    Caption(req.isWaitingToBeSent
                        ? "Not sent yet. Looking for this peer's keys on the relays."
                        : "Waiting for \(req.displayName) to approve your request.")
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
                DialogButtonBar(
                    trailing: [
                        DialogButton("Done", minWidth: 80, isDefault: true) { [self] in
                            p2p.showRequestDetailModal = false
                            CloseCurrentPopup.now()
                        },
                    ]
                )
            }
        }
    }

    // MARK: - Modal 3: Directory Peer Details (Classic Mac OS 9 Get Info style)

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
                let isConnected = snap.connectionStates[card.peerID]?.isConnected == true
                let isConnecting = p2p.connectingGuestPeerIDs.contains(card.peerID)
                let versionProblem = P2PService.versionProblem(for: card, snapshot: snap)
                let status = p2p.directoryStatus(for: card)
                let modalW: Float = 444
                let labelFont = AppFonts.charcoalSmall ?? AppFonts.charcoal
                let valueFont = AppFonts.genevaList ?? AppFonts.geneva
                let modeStr = card.isPublicOpen ? "Public Access" : "Requires Approval"
                let zoneStr = card.zoneName.isEmpty ? "—" : card.zoneName

                // 1. Classic Mac OS 9 Get Info header: 32x32 icon + Charcoal title + Geneva subtitle
                Image(textureID: SystemIconTextures.shared.peers32, size: ImVec2(32, 32))
                SameLine(spacing: 12)
                Group {
                    Dummy(size: ImVec2(0, 1))
                    Text(card.displayName)
                    Caption("\(modeStr), Zone: \(zoneStr)")
                }

                Spacing()

                // 2. Aligned key-value metadata rows (matching NetworkMapInspectorDialog)
                var metaRows: [(String, String)] = [
                    ("Access:", modeStr),
                    ("Zone:", zoneStr),
                    ("Status:", versionProblem.map { "\(status). \($0.message)" } ?? status),
                ]
                if !card.note.isEmpty {
                    metaRows.append(("About:", card.note))
                }
                let allLabels = metaRows.map(\.0) + (card.services.isEmpty ? [] : ["Services:"])
                let widestLabel = allLabels.map { UI.calcTextSize($0, font: labelFont).x }.max() ?? 72

                PlatinumGroupBox("Peer Information", width: modalW) { [self] in
                    let innerLeftX = UI.cursorPos.x
                    let labelRightX = innerLeftX + widestLabel + 4
                    let valueX = labelRightX + 8
                    let maxRightX = innerLeftX + modalW - 22
                    ForEachIndex(metaRows.indices) { i in
                        let row = metaRows[i]
                        let lw = UI.calcTextSize(row.0, font: labelFont).x
                        SetCursorPosX(max(innerLeftX, labelRightX - lw))
                        WithFont(labelFont) {
                            Text(row.0)
                        }
                        SameLine(spacing: 0)
                        SetCursorPosX(valueX)
                        WithFont(valueFont) {
                            TextWrapped(row.1)
                        }
                    }

                    if !card.services.isEmpty {
                        let svcLabel = "Services:"
                        let lw = UI.calcTextSize(svcLabel, font: labelFont).x
                        let itemGap: Float = 12
                        let maxLineW = max(120, maxRightX - valueX)
                        let wrappedServiceRows: [[(name: String, icon: ImTextureID)]] = {
                            var rows: [[(String, ImTextureID)]] = []
                            var currentRow: [(String, ImTextureID)] = []
                            var currentW: Float = 0
                            for svc in card.services {
                                let icon = p2pServiceIconTexture(for: svc)
                                let hasIcon = (icon != ImTextureID_Invalid)
                                let textW = UI.calcTextSize(svc, font: valueFont).x
                                let badgeW = (hasIcon ? Float(16 + 4) : Float(0)) + textW
                                if !currentRow.isEmpty && currentW + itemGap + badgeW > maxLineW {
                                    rows.append(currentRow)
                                    currentRow = [(svc, icon)]
                                    currentW = badgeW
                                } else {
                                    if !currentRow.isEmpty { currentW += itemGap }
                                    currentRow.append((svc, icon))
                                    currentW += badgeW
                                }
                            }
                            if !currentRow.isEmpty { rows.append(currentRow) }
                            return rows
                        }()

                        ForEachIndex(wrappedServiceRows.indices) { rowIdx in
                            let rowItems = wrappedServiceRows[rowIdx]
                            if rowIdx == 0 {
                                SetCursorPosX(max(innerLeftX, labelRightX - lw))
                                WithFont(labelFont) {
                                    Text(svcLabel)
                                }
                                SameLine(spacing: 0)
                            }
                            SetCursorPosX(valueX)
                            ForEachIndex(rowItems.indices) { itemIdx in
                                let item = rowItems[itemIdx]
                                if itemIdx > 0 {
                                    SameLine(spacing: itemGap)
                                }
                                if item.icon != ImTextureID_Invalid {
                                    let iconStartY = UI.cursorPos.y
                                    SetCursorPosY(iconStartY - 1)
                                    Image(textureID: item.icon, size: ImVec2(16, 16))
                                    SameLine(spacing: 4)
                                    SetCursorPosY(iconStartY)
                                }
                                WithFont(valueFont) {
                                    Text(item.name)
                                }
                            }
                        }
                    }
                }

                Spacing()

                // 3. Crisp recessed Fingerprint well inside group box
                let full = P2PService.formattedFullPublicKey(card.peerID)
                PlatinumGroupBox("Public Key Fingerprint — \(card.fingerprint)", width: modalW) {
                    Child(
                        "##p2p_dir_fp_well",
                        size: ImVec2(modalW - 20, 44),
                        childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue),
                        windowFlags: ImGuiWindowFlags(
                            ImGuiWindowFlags_NoScrollbar.rawValue |
                            ImGuiWindowFlags_NoScrollWithMouse.rawValue
                        )
                    ) {
                        GenevaScope {
                            Text(full.line1)
                            Text(full.line2)
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(8, 6))
                }

                if !card.isPublicOpen && !isTrusted && !isPending && versionProblem == nil {
                    Spacing()
                    Text("Greeting Note:")
                    SetNextItemWidth(modalW)
                    InputTextWithHint("##p2p_dir_req_note", hint: "Optional message included with your request...", text: p2p.$directoryRequestNoteDraft)
                }

                if isTrusted || isPending || isConnected || isConnecting {
                    DialogButtonBar(
                        leading: [
                            DialogButton("Open in Chooser", minWidth: 128, enabled: isConnected) { [self] in
                                p2p.showDirectoryDetailModal = false
                                CloseCurrentPopup.now()
                                appState.openChooserForP2PPeer(peerID: card.peerID, displayName: card.displayName)
                            },
                        ],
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
                            DialogButton(confirmLabel, minWidth: 112, enabled: versionProblem == nil, isDefault: true) {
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
                DialogButtonBar(
                    trailing: [
                        DialogButton("Done", minWidth: 80, isDefault: true) { [self] in
                            p2p.showDirectoryDetailModal = false
                            CloseCurrentPopup.now()
                        },
                    ]
                )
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
            let readOnlyInvite = Binding<String>(
                get: { p2p.generatedInviteURI },
                set: { _ in }
            )
            InputTextMultiline(
                "##p2p_generated_invite",
                text: readOnlyInvite,
                bufferSize: 1024,
                size: ImVec2(modalW, 58),
                flags: ImGuiInputTextFlags(
                    ImGuiInputTextFlags_ReadOnly.rawValue |
                    ImGuiInputTextFlags_WordWrap.rawValue
                )
            )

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
            let modalW: Float = 420
            Text("Paste a friend's Peer Code or One-Time Invite Link:")
            Spacing()
            let boxOrigin = UI.cursorScreenPos
            InputTextMultiline(
                "##p2p_add_code",
                text: p2p.$addPeerCodeDraft,
                bufferSize: 1024,
                size: ImVec2(modalW, 58),
                flags: ImGuiInputTextFlags(ImGuiInputTextFlags_WordWrap.rawValue)
            )
            if p2p.addPeerCodeDraft.isEmpty {
                let hintText = "aft1... or aftertalk://peer/..."
                let dark = UI.isDarkMode
                let hintCol: ImU32 = dark ? IM_COL32(0x88, 0x88, 0x98, 255) : IM_COL32(0x88, 0x88, 0x88, 255)
                DrawList(.window) { dl in
                    hintText.withCString { cstr in
                        dl.pointee.AddText(
                            AppFonts.geneva,
                            12.0,
                            ImVec2((boxOrigin.x + 7).rounded(), (boxOrigin.y + 5).rounded()),
                            hintCol,
                            cstr,
                            nil,
                            0,
                            nil
                        )
                    }
                }
            }
            Spacing()
            Text("Greeting note:")
            SetNextItemWidth(modalW)
            InputTextWithHint("##p2p_add_note", hint: "Hey, it's Eric from 68kMLA!", text: p2p.$addPeerNoteDraft)

            if !p2p.errorMessage.isEmpty {
                Spacing()
                Text(p2p.errorMessage)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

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
                width: modalW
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

    /// Maps advertised Directory service labels to the same 16×16 Platinum icons
    /// used in Network Map's Get Info (`NetworkMapInspectorDialog` / `NetworkMapView`).
    private func p2pServiceIconTexture(for serviceName: String) -> ImTextureID {
        let icons = SystemIconTextures.shared
        let lower = serviceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("appleshare") || lower.contains("afp") || lower.contains("file sharing") {
            return icons.fileSharing16
        }
        if lower.contains("imagewriter") {
            return icons.imageWriter16 != ImTextureID_Invalid ? icons.imageWriter16 : icons.laserWriter16
        }
        if lower.contains("stylewriter") || lower.contains("deskwriter") || lower.contains("grayshare") {
            return icons.styleWriter16 != ImTextureID_Invalid ? icons.styleWriter16 : icons.laserWriter16
        }
        if lower.contains("laserwriter") || lower.contains("print") || lower.contains("pap") || lower.contains("lpr") {
            return icons.laserWriter16
        }
        if lower.contains("remote") || lower.contains("ana") || lower.contains("timbuktu") || lower.contains("ard") {
            return icons.remoteControl16
        }
        if lower.contains("program linking") || lower.contains("ppc") || lower.contains("eppc") {
            return icons.application16
        }
        if lower.contains("game") || lower.contains("marathon") || lower.contains("bbolo") {
            return icons.gameLobby16 != ImTextureID_Invalid ? icons.gameLobby16 : icons.application16
        }
        if lower.contains("macip") || lower.contains("ipgateway") {
            return icons.macip16
        }
        if lower.contains("time") || lower.contains("ntp") || lower.contains("sntp") {
            return icons.time16
        }
        if lower.contains("router") || lower.contains("aurp") {
            return icons.router16
        }
        if lower.contains("peer") || lower.contains("p2p") {
            return icons.peers16
        }
        if lower.contains("proxy") {
            return icons.proxy16
        }
        if lower.contains("dial") || lower.contains("arap") || lower.contains("ppp") {
            return icons.modem16
        }
        if lower.contains("netboot") {
            return icons.volume16
        }
        return ImTextureID_Invalid
    }

    private func p2pStatusColor(for state: PeerConnectionState) -> ImU32 {
        switch state {
        case .connectedDirect: return 0xFF3CB844
        case .connectedRelayed: return 0xFF289EE0
        case .connecting: return 0xFF33B8E8
        case .natBlockedTurnNeeded, .incompatible: return 0xFF2A2ACC
        case .offline: return 0xFF999999
        }
    }
}
