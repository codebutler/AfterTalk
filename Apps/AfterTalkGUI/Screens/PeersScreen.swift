// PeersScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum `Peers` window for Serverless P2P Trusted Peers:
// - Tab 0: Trusted         — Peer list, status, permissions, per-share access overrides, actions
// - Tab 1: Requests (N)    — Incoming request cards with inline permissions + Approve / Ignore / Block,
//                            plus Outgoing pending requests
// - Tab 2: Directory (N)   — Searchable public directory + Visibility picker (Unlisted / Discoverable / Public)
// - Add Peer... modal      — Paste Peer Code (`aft1...`) or Invite URI (`aftertalk://peer/...`) + note

import Foundation
import SwiftImGui
import CImGui
import AFPServer
import AppleTalkP2P

@MainActor
struct PeersScreen: Screen {
    let appState: AppState

    private var p2p: P2PService { appState.p2pService }
    private var sharing: FileSharingService { appState.fileSharingService }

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

            // Header bar: Peers icon + live status + On/Off toggle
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
                p2p.createAndCopyInviteLink()
            }
            let addW: Float = 104
            SameLine(offsetFromStartX: PlatinumForm.windowPadX + contentWidth - addW)
            Button("Add Peer...", size: ImVec2(addW, 0)) { [self] in
                p2p.errorMessage = ""
                p2p.showAddPeerModal = true
            }

            renderAddPeerModal()
            renderBackupPassphraseModal()
        }
    }

    // MARK: - Tab 0: Trusted Peers

    @UIBuilder private func renderTrustedTab(snap: P2PSnapshot) -> Void {
        let boxInner = tabInnerWidth - 20

        // Trusted Peers list table
        ListFontScope { [self] in
            Table(
                "##p2p_trusted_table",
                columns: 3,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(tabInnerWidth, 126)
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
                        TableNextRow()
                        TableNextColumn()
                        let dotColor = statusColor(for: connState)
                        Canvas(width: 10, height: 14) { dl, rect in
                            dl.pointee.AddCircleFilled(
                                ImVec2(rect.minX + 5, rect.minY + 7),
                                4.0,
                                dotColor,
                                12
                            )
                        }
                        SameLine(spacing: 4)
                        Selectable(
                            "\(peer.displayName)##trusted_\(i)",
                            selected: .constant(isSel),
                            flags: ImGuiSelectableFlags(ImGuiSelectableFlags_SpanAllColumns.rawValue)
                        ) {
                            p2p.selectedTrustedIndex = Int32(i)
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
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
            .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
        }

        Spacing()

        let idx = Int(p2p.selectedTrustedIndex)
        if idx >= 0 && idx < snap.trustedPeers.count {
            let peer = snap.trustedPeers[idx]
            let connState = snap.connectionStates[peer.peerID] ?? .offline
            let aliases = snap.activeAliases[peer.peerID] ?? []

            PlatinumGroupBox("Selected Peer — \(peer.displayName)", width: tabInnerWidth) { [self] in
                GenevaScope {
                    Text("Fingerprint: \(peer.fingerprint)   ·   Zone: \(peer.zoneName.isEmpty ? "—" : peer.zoneName)")
                    if let firstRemapped = aliases.first(where: { !$0.isIdentity }) {
                        Caption("Auto-remapped colliding range \(firstRemapped.remoteRange.start)–\(firstRemapped.remoteRange.end) to \(firstRemapped.localAliasRange.start)–\(firstRemapped.localAliasRange.end)")
                    }
                }

                Spacing()

                // Per-peer permissions (2x2 clean grid)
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
                SameLine(offsetFromStartX: 220)
                Checkbox("Printing Access", value: printBinding)

                Checkbox("Bridge Local Macs", value: bridgeBinding)
                SameLine(offsetFromStartX: 220)
                Checkbox("Hub Mode", value: hubBinding)

                // Per-share access override table
                if !sharing.volumes.isEmpty {
                    Spacing()
                    Separator()
                    Spacing()
                    Text("Shared Folder Access:")
                    let comboW: Float = 152
                    let comboStartX = max(180, boxInner - comboW)
                    ForEachIndex(0..<min(4, sharing.volumes.count)) { vi in
                        let vol = sharing.volumes[vi]
                        let currentOverride = peer.shareOverrides[vol.name]
                        let preview = currentOverride?.displayLabel ?? "Default"
                        Image(textureID: SystemIconTextures.shared.folder16, size: ImVec2(14, 14))
                        SameLine(spacing: 6)
                        Text(vol.name).alignTextToFramePadding()
                        SameLine(offsetFromStartX: comboStartX)
                        SetNextItemWidth(comboW)
                        Combo("##peer_share_\(peer.peerID)_\(vi)", previewValue: preview) { [self] in
                            Selectable("Default", selected: .constant(currentOverride == nil)) {
                                p2p.setShareOverride(peerID: peer.peerID, shareName: vol.name, level: nil)
                            }
                            Separator()
                            ForEachIndex(AFPShareAccessLevel.allCases.indices) { li in
                                let lvl = AFPShareAccessLevel.allCases[li]
                                Selectable(lvl.displayLabel, selected: .constant(currentOverride == lvl)) {
                                    p2p.setShareOverride(peerID: peer.peerID, shareName: vol.name, level: lvl)
                                }
                            }
                        }
                    }
                }

                Spacing()

                BeginDisabled(!connState.isConnected) { [self] in
                    Button("Open in Chooser", size: ImVec2(132, 0)) { [self] in
                        appState.openChooserForP2PPeer(peerID: peer.peerID, displayName: peer.displayName)
                    }
                }
                let blkW: Float = 76
                let remW: Float = 84
                SameLine(offsetFromStartX: boxInner - remW - blkW - 8)
                Button("Remove", size: ImVec2(remW, 0)) { [self] in
                    p2p.revokePeer(peer)
                }
                SameLine(spacing: 8)
                Button("Block", size: ImVec2(blkW, 0)) { [self] in
                    p2p.blockPeer(peerID: peer.peerID, displayName: peer.displayName)
                }
            }
        }
    }

    // MARK: - Tab 1: Requests (N)

    @UIBuilder private func renderRequestsTab(snap: P2PSnapshot) -> Void {
        let boxInner = tabInnerWidth - 20

        if snap.incomingRequests.isEmpty && snap.outgoingRequests.isEmpty {
            Child("##p2p_no_requests", size: ImVec2(tabInnerWidth, 210),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) {
                Spacing()
                TextDisabled("No pending trust requests.")
                Spacing()
                Caption("Share your Peer Code or Invite Link with a friend, or switch to Directory to find peers.", wrapped: true)
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
        } else {
            if !snap.incomingRequests.isEmpty {
                ForEachIndex(0..<snap.incomingRequests.count) { i in
                    let req = snap.incomingRequests[i]
                    let draft = p2p.requestDraftPermissions[req.peerID] ?? req.draftPermissions

                    PlatinumGroupBox("\(req.displayName) — \(req.fingerprint)", width: tabInnerWidth) { [self] in
                        if !req.zoneName.isEmpty {
                            Caption("Zone: \(req.zoneName)")
                        }
                        if !req.note.isEmpty {
                            TextWrapped("\"\(req.note)\"")
                        }
                        Spacing()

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

                        Checkbox("AppleShare##req_as_\(i)", value: asBind)
                        SameLine(spacing: 16)
                        Checkbox("Printing##req_pr_\(i)", value: prBind)
                        SameLine(spacing: 16)
                        Checkbox("Bridge Local Macs##req_br_\(i)", value: brBind)

                        Spacing()

                        let appW: Float = 88
                        let ignW: Float = 74
                        let blkW: Float = 72
                        Dummy(size: ImVec2(0, 0))
                        SameLine(offsetFromStartX: boxInner - appW - ignW - blkW - 16)
                        Button("Block##req_blk_\(i)", size: ImVec2(blkW, 0)) { [self] in
                            p2p.blockPeer(peerID: req.peerID, displayName: req.displayName)
                        }
                        SameLine(spacing: 8)
                        Button("Ignore##req_ign_\(i)", size: ImVec2(ignW, 0)) { [self] in
                            p2p.ignoreRequest(req)
                        }
                        SameLine(spacing: 8)
                        Button("Approve##req_app_\(i)", size: ImVec2(appW, 0)) { [self] in
                            p2p.approveRequest(req)
                        }
                        .isDefault(true)
                    }
                    if i + 1 < snap.incomingRequests.count {
                        Spacing()
                    }
                }
            }

            if !snap.outgoingRequests.isEmpty {
                Spacing()
                PlatinumGroupBox("Outgoing Requests", width: tabInnerWidth) { [self] in
                    ForEachIndex(0..<snap.outgoingRequests.count) { i in
                        let req = snap.outgoingRequests[i]
                        Text("\(req.displayName) (\(req.fingerprint)) — Waiting for approval").alignTextToFramePadding()
                        let cancelW: Float = 72
                        SameLine(offsetFromStartX: boxInner - cancelW)
                        Button("Cancel##out_\(i)", size: ImVec2(cancelW, 0)) { [self] in
                            p2p.cancelOutgoing(req)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 2: Directory (N)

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
                outerSize: ImVec2(tabInnerWidth, 186)
            ) { [self] in
                TableSetupColumn("Peer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.34)
                TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.24)
                TableSetupColumn("Access", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                TableSetupColumn("Action", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 108)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if filtered.isEmpty {
                    TableNextRow()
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
                        TableNextRow()

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.peers16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Text(card.displayName).tooltip("ID \(card.fingerprint)\(card.note.isEmpty ? "" : "\n\(card.note)")")

                        TableNextColumn()
                        Text(card.zoneName.isEmpty ? "—" : card.zoneName)

                        TableNextColumn()
                        Text(card.isPublicOpen ? "Public" : "Approval")

                        TableNextColumn()
                        if isTrusted {
                            TextDisabled("Trusted")
                        } else if isPending {
                            TextDisabled("Requested")
                        } else {
                            let label = card.isPublicOpen ? "Connect##dir_\(i)" : "Request##dir_\(i)"
                            Button(label, size: ImVec2(96, 0)) { [self] in
                                p2p.requestDirectoryPeer(card)
                            }
                        }
                    }
                }
            }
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
        Caption(p2p.visibility.detailDescription, wrapped: true)
    }

    // MARK: - Modals (Add Peer & Identity Backup Passphrase)

    @UIBuilder private func renderAddPeerModal() -> Void {
        OpenPopupTrigger("Add Peer###p2p_add_peer_modal", trigger: p2p.$showAddPeerModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Add Peer###p2p_add_peer_modal", flags: modalFlags) { [self] in
            Text("Paste a friend's Peer Code or One-Time Invite Link:")
            Spacing()
            SetNextItemWidth(380)
            InputTextWithHint("##p2p_add_code", hint: "aft1... or aftertalk://peer/...", text: p2p.$addPeerCodeDraft)
            Spacing()
            Text("Optional greeting note:")
            SetNextItemWidth(380)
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
                width: 380
            )
        }
    }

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

    private func statusColor(for state: PeerConnectionState) -> ImU32 {
        switch state {
        case .connectedDirect: return 0xFF3CB844 // green (ABGR)
        case .connectedRelayed: return 0xFF289EE0 // amber-blue
        case .connecting: return 0xFF33B8E8 // amber
        case .natBlockedTurnNeeded: return 0xFF2A2ACC // red
        case .offline: return 0xFF999999 // gray
        }
    }
}
