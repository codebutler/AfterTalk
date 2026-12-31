// P2PActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 Platinum P2P Activity monitor window with three CDEF 8 tabs:
// - Peers:  Live connected / active trusted & guest peers (direct vs. relayed, latency, alias ranges)
// - Relays: Signaling relay WebSocket status & frame counters + TURN relay summary
// - Log:    Timestamped P2P lifecycle, peer tunnel, relay, and trust event log + Clear button

import Foundation
import CImGui
import SwiftImGui
import AppleTalkP2P
import AppleTalkCore

@MainActor
struct P2PActivityScreen: Screen {
    let appState: AppState

    private var p2p: P2PService { appState.p2pService }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue
    )

    @UIBuilder var body: Void {
        let snap = p2p.snapshot
        let alignedHero = ProcessInfo.processInfo.environment["AFTERTALK_ALIGNED_HERO"] == "1"

        Window("Peers Activity\(AfterTalkWindowID.p2pActivity)",
               open: appState.$showP2PActivity,
               size: alignedHero ? ImVec2(644, 360) : ImVec2(780, 460),
               sizeCondition: alignedHero ? .always : .firstUseEver,
               minSize: ImVec2(600, 360),
               maxSize: ImVec2(1400, 1000),
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .p2pActivity }

            // Consistent Activity window header: icon + status + Settings... + Start/Stop
            ContentRegion { [self] avail in
                let headerTitle: String
                let headerSubtitle: String
                let headerControl: ServiceHeaderControl

                if snap.isRunning {
                    headerTitle = "Peer Sharing is on."
                    headerSubtitle = "ID \(snap.fingerprint), \(snap.visibility.displayLabel), \(PlatinumForm.plural(snap.onlinePeerCount, "peer")) online, \(PlatinumForm.plural(snap.connectedRelayCount, "relay")) connected"
                    headerControl = .running { [self] in p2p.stop() }
                } else if p2p.isStarting {
                    headerTitle = "Starting Peer Sharing..."
                    headerSubtitle = "ID \(snap.fingerprint), Connecting to signaling relays..."
                    headerControl = .starting { [self] in p2p.stop() }
                } else {
                    headerTitle = "Peer Sharing is off."
                    headerSubtitle = "Start Peer Sharing here or in Settings > Peers."
                    headerControl = .stopped(canStart: true) { [self] in
                        p2p.start()
                    }
                }

                ServiceHeaderBar(
                    id: "peers_act",
                    icon: SystemIconTextures.shared.peers32,
                    title: headerTitle,
                    subtitle: headerSubtitle,
                    width: avail.x,
                    secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open Peers Settings") { [self] in
                        appState.openP2PSettingsWindow()
                    },
                    serviceControl: headerControl
                )
            }

            // `PlatinumTabView` height `-2` sits cleanly above the 15pt Platinum grow gutter
            // (which ImGui already reserves in `DecoOuterSizeY2`).
            PlatinumTabView(
                "##p2p_activity_tabs",
                tabs: ["Peers", "Relays", "Log"],
                selection: p2p.$selectedActivityTab,
                width: 0,
                height: -2
            ) { [self] in
                switch p2p.selectedActivityTab {
                case 0:
                    renderPeersTab(snap: snap)
                case 1:
                    renderRelaysTab(snap: snap)
                default:
                    renderLogTab()
                }
            }
        }
    }

    // MARK: - Tab 0: Connected & Active Peers

    private struct ActivePeerRow {
        let peerID: String
        let displayName: String
        let zoneName: String
        let role: String
        let state: PeerConnectionState
        let networkDetail: String
    }

    private func buildActivePeerRows(snap: P2PSnapshot) -> [ActivePeerRow] {
        var rows: [ActivePeerRow] = []
        var seenIDs: Set<String> = []

        for peer in snap.trustedPeers {
            let connState = snap.connectionStates[peer.peerID] ?? .offline
            seenIDs.insert(peer.peerID)
            let aliases = snap.activeAliases[peer.peerID] ?? []
            let netDetail: String = {
                if let remapped = aliases.first(where: { !$0.isIdentity }) {
                    let remoteDesc = remapped.remoteRange.start == remapped.remoteRange.end
                        ? "\(remapped.remoteRange.start)"
                        : "\(remapped.remoteRange.start)–\(remapped.remoteRange.end)"
                    let aliasDesc = remapped.localAliasRange.start == remapped.localAliasRange.end
                        ? "\(remapped.localAliasRange.start)"
                        : "\(remapped.localAliasRange.start)–\(remapped.localAliasRange.end)"
                    return "Net \(remoteDesc) to \(aliasDesc)"
                }
                var perms: [String] = []
                if peer.permissions.allowAppleShare { perms.append("AppleShare") }
                if peer.permissions.allowPrinting { perms.append("Printing") }
                if peer.permissions.allowRouterBridge { perms.append("Bridge") }
                return perms.isEmpty ? "No services" : perms.joined(separator: ", ")
            }()
            rows.append(ActivePeerRow(
                peerID: peer.peerID,
                displayName: peer.displayName,
                zoneName: peer.zoneName.isEmpty ? "—" : peer.zoneName,
                role: "Trusted",
                state: connState,
                networkDetail: netDetail
            ))
        }

        for guestID in snap.activeGuestPeerIDs where !seenIDs.contains(guestID) {
            let connState = snap.connectionStates[guestID] ?? .connectedDirect(latencyMs: nil)
            let dirCard = snap.directoryPeers.first(where: { $0.peerID == guestID })
            rows.append(ActivePeerRow(
                peerID: guestID,
                displayName: dirCard?.displayName ?? NodeIdentity.fingerprint(forPeerID: guestID),
                zoneName: (dirCard?.zoneName.isEmpty == false) ? (dirCard?.zoneName ?? "—") : "—",
                role: "Public Guest",
                state: connState,
                networkDetail: "Read-only public access"
            ))
        }

        // Connected peers first, then connecting/blocked, then offline
        return rows.sorted { lhs, rhs in
            let lRank = sortRank(lhs.state)
            let rRank = sortRank(rhs.state)
            if lRank != rRank { return lRank < rRank }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    private func sortRank(_ state: PeerConnectionState) -> Int {
        switch state {
        case .connectedDirect: return 0
        case .connectedRelayed: return 1
        case .connecting: return 2
        case .natBlockedTurnNeeded, .incompatible: return 3
        case .offline: return 4
        }
    }

    @UIBuilder private func renderPeersTab(snap: P2PSnapshot) -> Void {
        let rows = buildActivePeerRows(snap: snap)
        ContentRegion { [self] avail in
            let tableW = max(240, avail.x)
            let footerReserve: Float = 30
            let tableH = max(120, avail.y - footerReserve)

            ListFontScope { [self] in
                Table(
                    "##p2p_activity_peers_table",
                    columns: 5,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(tableW, tableH)
                ) { [self] in
                    TableSetupColumn("Peer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.29)
                    TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.12)
                    TableSetupColumn("Connection", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.30)
                    TableSetupColumn("Role", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 52)
                    TableSetupColumn("Services / Alias", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.29)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    if rows.isEmpty {
                        TableNextRow()
                        TableNextColumn()
                        TextDisabled(snap.isRunning ? "No trusted or guest peers configured yet." : "Start Peer Sharing to connect with peers.")
                        TableNextColumn()
                        TableNextColumn()
                        TableNextColumn()
                        TableNextColumn()
                    } else {
                        ForEachIndex(0..<rows.count) { i in
                            let row = rows[i]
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
                            let dotColor = peerDotColor(for: row.state)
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
                                "\(row.displayName)##p2p_act_peer_\(i)",
                                selected: .constant(isSel),
                                flags: ImGuiSelectableFlags(
                                    ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                    ImGuiSelectableFlags_AllowOverlap.rawValue
                                )
                            ) {
                                p2p.selectedTrustedIndex = Int32(i)
                            }
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(row.zoneName).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(row.state.displayLabel).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(row.role).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                            TableNextColumn()
                            Text(row.networkDetail).styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

            let selectedRow: ActivePeerRow? = {
                let idx = Int(p2p.selectedTrustedIndex)
                return (idx >= 0 && idx < rows.count) ? rows[idx] : nil
            }()
            let onlineCount = rows.filter(\.state.isConnected).count
            let summary = "\(PlatinumForm.plural(onlineCount, "connected peer")), \(PlatinumForm.plural(rows.count, "peer")) total, Virtual Net \(snap.virtualNetwork)"
            let originX = UI.cursorPos.x
            Caption(summary).alignTextToFramePadding()

            let chooserBtnW: Float = 128
            SameLine(spacing: 0)
            SetCursorPosX(max(UI.cursorPos.x + 8, originX + tableW - chooserBtnW))
            BeginDisabled(!(selectedRow?.state.isConnected ?? false)) { [self] in
                Button("Open in Chooser", size: ImVec2(chooserBtnW, 0)) { [self] in
                    if let target = selectedRow {
                        appState.openChooserForP2PPeer(peerID: target.peerID, displayName: target.displayName)
                    }
                }
            }
        }
    }

    // MARK: - Tab 1: Relays (Signaling Relays + TURN Relay)

    @UIBuilder private func renderRelaysTab(snap: P2PSnapshot) -> Void {
        let relays: [SignalingRelayStatus] = {
            if !snap.relayStatuses.isEmpty {
                return snap.relayStatuses
            }
            // Fallback to configured URLs when stopped so the user sees configured relays
            return p2p.buildNodeConfig().relays.map {
                SignalingRelayStatus(url: $0, state: .disconnected)
            }
        }()

        ContentRegion { [self] avail in
            let tableW = max(240, avail.x)
            let footerReserve: Float = 21
            let tableH = max(120, avail.y - footerReserve)

            ListFontScope { [self] in
                Table(
                    "##p2p_activity_relays_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(tableW, tableH)
                ) { [self] in
                    TableSetupColumn("Relay URL", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.40)
                    TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 108)
                    TableSetupColumn("Events", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 112)
                    TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.36)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    if relays.isEmpty {
                        TableNextRow()
                        TableNextColumn()
                        TextDisabled("No signaling relays configured.")
                        TableNextColumn()
                        TableNextColumn()
                        TableNextColumn()
                    } else {
                        ForEachIndex(0..<relays.count) { i in
                            let relay = relays[i]
                            TableNextRow()

                            TableNextColumn()
                            let dotCol = relayDotColor(for: relay.state)
                            Canvas(width: 12, height: 14) { dl, rect in
                                dl.pointee.AddCircleFilled(
                                    ImVec2(rect.minX + 5, rect.minY + 7),
                                    3.5,
                                    dotCol,
                                    12
                                )
                            }
                            SameLine(spacing: 5)
                            Text(relay.url)

                            TableNextColumn()
                            if relay.state == .failed {
                                Text(relay.state.displayLabel)
                                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                            } else {
                                Text(relay.state.displayLabel)
                            }

                            TableNextColumn()
                            Text("\(relay.eventsReceived) rx / \(relay.eventsPublished) tx")

                            TableNextColumn()
                            let detailText: String = {
                                if let err = relay.lastError, !err.isEmpty {
                                    return err
                                }
                                if let ts = relay.lastConnectedAt {
                                    return "Connected since \(Self.timeFormatter.string(from: ts))"
                                }
                                return relay.state == .disconnected ? "Idle" : "—"
                            }()
                            Text(detailText)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

            let turnTrimmed = p2p.turnHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let turnSummary: String = {
                if turnTrimmed.isEmpty {
                    return "TURN Relay: None (direct ICE / STUN)"
                }
                let mode = p2p.turnRelayOnly ? "Relay Only" : "Fallback"
                return "TURN Relay: \(turnTrimmed):\(p2p.turnPort) (\(mode))"
            }()
            Caption("\(PlatinumForm.plural(snap.connectedRelayCount, "signaling relay")) connected, \(turnSummary)")
        }
    }

    // MARK: - Tab 2: Activity Log

    @UIBuilder private func renderLogTab() -> Void {
        ContentRegion { [self] avail in
            let tableW = max(240, avail.x)
            let footerReserve: Float = 30
            let tableH = max(120, avail.y - footerReserve)

            ListFontScope { [self] in
                Table(
                    "##p2p_activity_log_table",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(tableW, tableH)
                ) { [self] in
                    TableSetupColumn("Time", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 66)
                    TableSetupColumn("Type", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 56)
                    TableSetupColumn("Target", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.23)
                    TableSetupColumn("Details", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.62)
                    TableSetupScrollFreeze(cols: 0, rows: 1)
                    TableHeadersRow()

                    let entries = p2p.activityLog
                    if entries.isEmpty {
                        TableNextRow()
                        TableNextColumn()
                        TextDisabled("No peer events recorded yet.")
                        TableNextColumn()
                        TableNextColumn()
                        TableNextColumn()
                    } else {
                        ForEachIndex(0..<entries.count) { i in
                            let entry = entries[i]
                            TableNextRow()
                            TableNextColumn()
                            Text(Self.timeFormatter.string(from: entry.timestamp))
                            TableNextColumn()
                            Text(entry.category)
                            TableNextColumn()
                            Text(entry.target)
                            TableNextColumn()
                            Text(entry.message).tooltip(entry.message)
                        }
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
            }

            Spacing()

            let originX = UI.cursorPos.x
            let summaryText = p2p.activityLog.isEmpty
                ? "Start Peer Sharing to see relay, peer tunnel, and trust activity."
                : "Showing \(PlatinumForm.plural(p2p.activityLog.count, "event"))."
            Caption(summaryText).alignTextToFramePadding()

            let clearW: Float = 66
            SameLine(spacing: 0)
            SetCursorPosX(max(UI.cursorPos.x + 8, originX + tableW - clearW))
            BeginDisabled(p2p.activityLog.isEmpty) { [self] in
                Button("Clear", size: ImVec2(clearW, 0)) { [self] in
                    p2p.clearActivityLog()
                }
            }
        }
    }

    private func peerDotColor(for state: PeerConnectionState) -> ImU32 {
        switch state {
        case .connectedDirect: return 0xFF3CB844
        case .connectedRelayed: return 0xFF289EE0
        case .connecting: return 0xFF33B8E8
        case .natBlockedTurnNeeded, .incompatible: return 0xFF2A2ACC
        case .offline: return 0xFF999999
        }
    }

    private func relayDotColor(for state: SignalingRelayStatus.State) -> ImU32 {
        switch state {
        case .connected: return 0xFF3CB844
        case .connecting: return 0xFF24A8E8
        case .failed: return 0xFF2A2ACC
        case .disconnected: return 0xFF999999
        }
    }
}
