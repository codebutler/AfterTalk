// PeersScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum `Peers` window for Serverless P2P Trusted Peers.
// Follows a consistent Classic Mac OS 9 List -> Double-Click -> Modal Dialog pattern
// across all three tabs:
// - Tab 0: Trusted         — Clean multi-column list; double-click -> Trusted Peer details modal
// - Tab 1: Requests (N)    — Clean multi-column list; double-click -> Trust Request review modal
//                            (includes full public key fingerprint for verification)
// - Tab 2: Directory (N)   — Searchable multi-column list (no embedded row buttons);
//                            double-click -> Directory Peer details & Connect/Request modal
// - Footer actions         — Copy My Peer Code, Create Invite Link... (modal), Add Peer... (modal)

import Foundation
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkP2P

@MainActor
struct PeersScreen: Screen {
    let appState: AppState

    private var p2p: P2PService { appState.p2pService }

    // Outer 576pt -> usable content width = 547pt; tab inner = 523pt
    private let panelWidth: Float = 576
    private let contentWidth: Float = 547
    private let tabInnerWidth: Float = 523

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let snap = p2p.snapshot
        let reqTabTitle = snap.pendingRequestCount > 0 ? "Requests (\(snap.pendingRequestCount))" : "Requests"
        let dirTabTitle = snap.directoryCount > 0 ? "Directory (\(snap.directoryCount))" : "Directory"

        Window("Peers\(AfterTalkWindowID.peers)",
               open: appState.$showPeers,
               size: ImVec2(panelWidth, 0),
               sizeCondition: .always,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .peers }

            // Header bar: Users & Groups two-faces icon + live status + On/Off toggle
            Image(textureID: SystemIconTextures.shared.peers32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                if snap.isRunning {
                    let onlineCount = snap.onlineTrustedCount
                    let vis = snap.visibility.displayLabel
                    Text("Peer-to-Peer is on · \(vis)")
                    Caption("ID \(snap.fingerprint) · \(PlatinumForm.plural(onlineCount, "peer")) online · \(PlatinumForm.plural(snap.connectedRelayCount, "relay")) connected")
                } else {
                    Text("Peer-to-Peer is off")
                    Caption("ID \(snap.fingerprint) · Turn on to connect with Trusted Peers over the Internet.")
                }
            }

            let toggleW: Float = 84
            SameLine(offsetFromStartX: PlatinumForm.windowPadX + contentWidth - toggleW)
            if snap.isRunning {
                Button("Turn Off", size: ImVec2(toggleW, 0)) { [self] in
                    p2p.stop()
                }
            } else {
                Button("Turn On", size: ImVec2(toggleW, 0)) { [self] in
                    p2p.start()
                }
            }

            Spacing()

            PlatinumTabView(
                "##aftertalk_peers_tabs",
                tabs: ["Trusted", reqTabTitle, dirTabTitle],
                selection: p2p.$selectedPeersTab,
                width: contentWidth
            ) { [self] in
                switch p2p.selectedPeersTab {
                case 0:
                    renderTrustedTab(snap: snap)
                case 1:
                    renderRequestsTab(snap: snap)
                default:
                    renderDirectoryTab(snap: snap)
                }
            }

            if !p2p.statusFeedback.isEmpty {
                Spacing()
                Caption(p2p.statusFeedback)
            }
            if !p2p.errorMessage.isEmpty {
                Spacing()
                Text(p2p.errorMessage)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }

            Spacing()

            // Persistent action footer
            Button("Copy My Peer Code", size: ImVec2(148, 0)) { [self] in
                p2p.copyMyPeerCode()
            }
            SameLine(spacing: 8)
            Button("Create Invite Link...", size: ImVec2(152, 0)) { [self] in
                p2p.openCreateInviteModal()
            }
            let addW: Float = 104
            SameLine(offsetFromStartX: PlatinumForm.windowPadX + contentWidth - addW)
            Button("Add Peer...", size: ImVec2(addW, 0)) { [self] in
                p2p.errorMessage = ""
                p2p.showAddPeerModal = true
            }

            // Detail & action modals
            renderTrustedDetailModal(snap: snap)
            renderRequestDetailModal(snap: snap)
            renderDirectoryDetailModal(snap: snap)
            renderCreateInviteModal()
            renderAddPeerModal()
            renderBackupPassphraseModal()
        }
    }

    // MARK: - Tab 0: Trusted (Clean List Only -> Double-Click for Details Dialog)

    @UIBuilder private func renderTrustedTab(snap: P2PSnapshot) -> Void {
        ListFontScope { [self] in
            Table(
                "##p2p_trusted_table",
                columns: 3,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(tabInnerWidth, 224)
            ) { [self] in
                TableSetupColumn("Peer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.38)
                TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.24)
                TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.38)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if snap.trustedPeers.isEmpty {
                    TableNextRow(minRowHeight: 22)
                    TableNextColumn()
                    TextDisabled("No trusted peers yet. Click Add Peer... or browse Directory.")
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<snap.trustedPeers.count) { i in
                        let peer = snap.trustedPeers[i]
                        let connState = snap.connectionStates[peer.peerID] ?? .offline
                        let isSel = (p2p.selectedTrustedIndex == Int32(i))
                        TableNextRow(minRowHeight: 22)
                        TableNextColumn()
                        let dotColor = statusColor(for: connState)
                        let peerIcon = SystemIconTextures.shared.peer16
                        Canvas(width: 26, height: 16) { dl, rect in
                            dl.pointee.AddCircleFilled(
                                ImVec2(rect.minX + 4, rect.minY + 8),
                                3.5,
                                dotColor,
                                12
                            )
                            dl.pointee.AddImage(
                                ImTextureRef(peerIcon),
                                ImVec2(rect.minX + 12, rect.minY + 1),
                                ImVec2(rect.minX + 26, rect.minY + 15),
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
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                        ) {
                            p2p.selectedTrustedIndex = Int32(i)
                        }
                        .onDoubleClicked {
                            p2p.selectedTrustedIndex = Int32(i)
                            p2p.detailTrustedPeerID = peer.peerID
                            p2p.showTrustedDetailModal = true
                        }

                        TableNextColumn()
                        if isSel {
                            Text(peer.zoneName.isEmpty ? "—" : peer.zoneName)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(peer.zoneName.isEmpty ? "—" : peer.zoneName)
                        }

                        TableNextColumn()
                        if isSel {
                            Text(connState.displayLabel)
                                .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(connState.displayLabel)
                        }
                    }
                }
            }
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_CellPadding.rawValue), ImVec2(6, 3))
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
        }

        Spacing()
        Caption("Double-click a peer to view permissions and details.")
    }

    // MARK: - Tab 1: Requests (N) (Clean List Only -> Double-Click for Verification Dialog)

    @UIBuilder private func renderRequestsTab(snap: P2PSnapshot) -> Void {
        let allRequests = snap.incomingRequests + snap.outgoingRequests

        ListFontScope { [self] in
            Table(
                "##p2p_requests_table",
                columns: 4,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(tabInnerWidth, 224)
            ) { [self] in
                TableSetupColumn("Peer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.22)
                TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 74)
                TableSetupColumn("Note", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if allRequests.isEmpty {
                    TableNextRow(minRowHeight: 22)
                    TableNextColumn()
                    TextDisabled("No pending trust requests.")
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<allRequests.count) { i in
                        let req = allRequests[i]
                        let isSel = (p2p.selectedRequestIndex == Int32(i))
                        TableNextRow(minRowHeight: 22)

                        TableNextColumn()
                        let peerIcon = SystemIconTextures.shared.peer16
                        Canvas(width: 14, height: 16) { dl, rect in
                            dl.pointee.AddImage(
                                ImTextureRef(peerIcon),
                                ImVec2(rect.minX, rect.minY + 1),
                                ImVec2(rect.minX + 14, rect.minY + 15),
                                ImVec2(0, 0),
                                ImVec2(1, 1),
                                0xFFFFFFFF
                            )
                        }
                        SameLine(spacing: 5)
                        Selectable(
                            "\(req.displayName)##req_\(i)",
                            selected: .constant(isSel),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                        ) {
                            p2p.selectedRequestIndex = Int32(i)
                        }
                        .onDoubleClicked {
                            p2p.selectedRequestIndex = Int32(i)
                            p2p.detailRequestPeerID = req.peerID
                            p2p.detailRequestDirection = req.direction
                            p2p.showRequestDetailModal = true
                        }

                        TableNextColumn()
                        let zoneStr = req.zoneName.isEmpty ? "—" : req.zoneName
                        if isSel {
                            Text(zoneStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(zoneStr)
                        }

                        TableNextColumn()
                        let typeStr = req.direction == .incoming ? "Incoming" : "Outgoing"
                        if isSel {
                            Text(typeStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(typeStr)
                        }

                        TableNextColumn()
                        let noteStr = req.note.isEmpty ? "—" : req.note
                        if isSel {
                            Text(noteStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(noteStr)
                        }
                    }
                }
            }
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_CellPadding.rawValue), ImVec2(6, 3))
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
        }

        Spacing()
        Caption("Double-click a request to verify its public key fingerprint and approve or decline.")
    }

    // MARK: - Tab 2: Directory (N) (Clean List Only -> Double-Click for Connect/Request Dialog)

    @UIBuilder private func renderDirectoryTab(snap: P2PSnapshot) -> Void {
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
        SetNextItemWidth(max(160, tabInnerWidth - 62))
        InputTextWithHint("##p2p_dir_search", hint: "Filter by name, zone, or note...", text: p2p.$directorySearch)

        Spacing()

        ListFontScope { [self] in
            Table(
                "##p2p_directory_table",
                columns: 4,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(tabInnerWidth, 174)
            ) { [self] in
                TableSetupColumn("Peer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.36)
                TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.24)
                TableSetupColumn("Access", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 80)
                TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 88)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if filtered.isEmpty {
                    TableNextRow(minRowHeight: 22)
                    TableNextColumn()
                    TextDisabled(snap.isRunning ? "No peers found in Directory." : "Turn on Peer-to-Peer to browse Directory.")
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<filtered.count) { i in
                        let card = filtered[i]
                        let isTrusted = snap.trustedPeers.contains { $0.peerID == card.peerID }
                        let isPending = snap.outgoingRequests.contains { $0.peerID == card.peerID }
                        let isSel = (p2p.selectedDirectoryIndex == Int32(i))
                        TableNextRow(minRowHeight: 22)

                        TableNextColumn()
                        let peerIcon = SystemIconTextures.shared.peer16
                        Canvas(width: 14, height: 16) { dl, rect in
                            dl.pointee.AddImage(
                                ImTextureRef(peerIcon),
                                ImVec2(rect.minX, rect.minY + 1),
                                ImVec2(rect.minX + 14, rect.minY + 15),
                                ImVec2(0, 0),
                                ImVec2(1, 1),
                                0xFFFFFFFF
                            )
                        }
                        SameLine(spacing: 5)
                        Selectable(
                            "\(card.displayName)##dir_\(i)",
                            selected: .constant(isSel),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                        ) {
                            p2p.selectedDirectoryIndex = Int32(i)
                        }
                        .onDoubleClicked {
                            p2p.selectedDirectoryIndex = Int32(i)
                            p2p.detailDirectoryPeerID = card.peerID
                            p2p.directoryRequestNoteDraft = ""
                            p2p.showDirectoryDetailModal = true
                        }

                        TableNextColumn()
                        let zoneStr = card.zoneName.isEmpty ? "—" : card.zoneName
                        if isSel {
                            Text(zoneStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(zoneStr)
                        }

                        TableNextColumn()
                        let accessStr = card.isPublicOpen ? "Public" : "Approval"
                        if isSel {
                            Text(accessStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else {
                            Text(accessStr)
                        }

                        TableNextColumn()
                        let statusStr = isTrusted ? "Trusted" : (isPending ? "Requested" : "Online")
                        if isSel {
                            Text(statusStr).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                        } else if isTrusted || isPending {
                            TextDisabled(statusStr)
                        } else {
                            Text(statusStr)
                        }
                    }
                }
            }
            .styleVar(ImGuiStyleVar(ImGuiStyleVar_CellPadding.rawValue), ImVec2(6, 3))
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
        }

        Spacing()

        let visBinding = Binding<Int32>(
            get: { p2p.visibilityIndex },
            set: { idx in
                let all = PeerVisibility.allCases
                if idx >= 0 && Int(idx) < all.count {
                    p2p.setVisibility(all[Int(idx)])
                }
            }
        )
        Text("My Visibility:").alignTextToFramePadding()
        SameLine(spacing: 8)
        Combo(
            "##p2p_visibility_combo",
            currentItem: visBinding,
            items: PeerVisibility.allCases.map(\.displayLabel)
        )
        .itemWidth(156)
        SameLine(spacing: 10)
        Caption("Double-click a peer to view details and connect.")
    }

    // MARK: - Modal 1: Trusted Peer Details

    @UIBuilder private func renderTrustedDetailModal(snap: P2PSnapshot) -> Void {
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
                renderFingerprintBox(peerID: peer.peerID, shortFingerprint: peer.fingerprint, width: modalW)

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
                    let hubBinding = Binding<Bool>(
                        get: { peer.permissions.allowPeerToPeerTransit },
                        set: { val in
                            if val != peer.permissions.allowPeerToPeerTransit {
                                p2p.updatePermission(peerID: peer.peerID) { $0.allowPeerToPeerTransit = val }
                            }
                        }
                    )

                    Checkbox("AppleShare Access", value: appleShareBinding)
                    SameLine(offsetFromStartX: 200)
                    Checkbox("Printing Access", value: printBinding)
                    Checkbox("Bridge Local Macs", value: bridgeBinding)
                    SameLine(offsetFromStartX: 200)
                    Checkbox("Hub Mode", value: hubBinding)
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

    @UIBuilder private func renderRequestDetailModal(snap: P2PSnapshot) -> Void {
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
                renderFingerprintBox(peerID: req.peerID, shortFingerprint: req.fingerprint, width: modalW)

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

    @UIBuilder private func renderDirectoryDetailModal(snap: P2PSnapshot) -> Void {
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
                renderFingerprintBox(peerID: card.peerID, shortFingerprint: card.fingerprint, width: modalW)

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

    @UIBuilder private func renderCreateInviteModal() -> Void {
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

    @UIBuilder private func renderAddPeerModal() -> Void {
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
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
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

    @UIBuilder private func renderBackupPassphraseModal() -> Void {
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

    // MARK: - Shared Fingerprint Verification Box

    @UIBuilder private func renderFingerprintBox(peerID: String, shortFingerprint: String, width: Float) -> Void {
        let full = P2PService.formattedFullPublicKey(peerID)
        PlatinumGroupBox("Public Key Fingerprint — \(shortFingerprint)", width: width) {
            GenevaScope {
                Text(full.line1)
                Text(full.line2)
            }
        }
    }

    private func statusColor(for state: PeerConnectionState) -> ImU32 {
        switch state {
        case .connectedDirect: return 0xFF3CB844
        case .connectedRelayed: return 0xFF289EE0
        case .connecting: return 0xFF33B8E8
        case .natBlockedTurnNeeded: return 0xFF2A2ACC
        case .offline: return 0xFF999999
        }
    }
}
