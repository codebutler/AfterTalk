// AppleShareActivityScreen.swift
// AfterTalkGUI
//
// Dedicated Classic Mac OS 9 / AppleShare IP–style live AppleShare Activity monitor window:
// - Live Connected Users multi-column Geneva table
// - Broadcast message bar for connected Classic Macs
// - Collapsible `Server Info` disclosure section showing live bound runtime values

import Foundation
import CImGui
import SwiftImGui
import AFPServer
import AppleTalkCore

@MainActor
struct AppleShareActivityScreen: Screen {
    let appState: AppState

    private var sharing: FileSharingService { appState.fileSharingService }

    // Outer 600pt -> usable content width = 600 - 29 = 571pt
    private let panelWidth: Float = 600
    private let contentWidth: Float = 571

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        Window("AppleShare Activity\(AfterTalkWindowID.appleShareActivity)",
               open: appState.$showAppleShareActivity,
               size: ImVec2(panelWidth, 0),
               sizeCondition: .always,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .appleShareActivity }

            let headerTitle: String
            let headerSubtitle: String
            let headerControl: ServiceHeaderControl
            if sharing.isRunning {
                headerTitle = "AppleShare is on."
                let displayName = sharing.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
                let namePart = displayName.isEmpty ? "AppleShare" : "\"\(displayName)\""
                headerSubtitle = "Sharing \(namePart) · \(PlatinumForm.plural(sharing.connectedSessions.count, "connected user"))."
                headerControl = .running { [self] in sharing.stop() }
            } else if sharing.isStarting {
                headerTitle = "Starting AppleShare..."
                headerSubtitle = "Waiting for AppleTalk network registration..."
                headerControl = .starting { [self] in sharing.stop() }
            } else {
                headerTitle = "AppleShare is off."
                headerSubtitle = "Start AppleShare here or in Settings → AppleShare."
                let canStart = !sharing.volumes.isEmpty && (!appState.availableInterfaces.isEmpty || sharing.enableTCP)
                headerControl = .stopped(canStart: canStart) { [self] in
                    let iface = sharing.selectedInterface.isEmpty ? appState.selectedInterfaceName : sharing.selectedInterface
                    sharing.start(
                        availableInterfaces: appState.availableInterfaces,
                        useXPC: appState.shouldUseHelper(forInterface: iface)
                    )
                }
            }

            ServiceHeaderBar(
                id: "appleshare_act",
                icon: SystemIconTextures.shared.appleShare32,
                title: headerTitle,
                subtitle: headerSubtitle,
                width: contentWidth,
                secondaryAction: ServiceHeaderAction("Settings...", tooltip: "Open AppleShare Settings") { [self] in
                    appState.openAppleShareSettingsWindow()
                },
                serviceControl: headerControl
            )

            let boxInnerWidth: Float = contentWidth - 20
            PlatinumGroupBox("Connected Users", width: contentWidth) { [self] in
                ListFontScope { [self] in
                    Table(
                        "##fs_connected_users",
                        columns: 4,
                        flags: PlatinumForm.tableFlags,
                        outerSize: ImVec2(boxInnerWidth, 148)
                    ) { [self] in
                        TableSetupColumn("User", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                        TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.26)
                        TableSetupColumn("Open Volumes", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.28)
                        TableSetupColumn("Connected", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 72)
                        TableSetupScrollFreeze(cols: 0, rows: 1)
                        TableHeadersRow()

                        let sessions = sharing.connectedSessions
                        ForEachIndex(0..<sessions.count) { i in
                            let s = sessions[i]
                            TableNextRow()
                            TableNextColumn()
                            let userDisplay: String = {
                                if let peerName = s.peerDisplayName, !peerName.isEmpty {
                                    return peerName
                                }
                                return s.isGuest ? "Guest" : (s.userName.isEmpty ? "(signing in)" : s.userName)
                            }()
                            let rowIcon = s.peerID != nil ? SystemIconTextures.shared.peer16 : SystemIconTextures.shared.finder16
                            Image(textureID: rowIcon, size: ImVec2(14, 14))
                            SameLine(spacing: 5)
                            Text(userDisplay)

                            TableNextColumn()
                            let addrStr = s.peerID != nil
                                ? "P2P Peer"
                                : (s.client.map { "\($0.network).\($0.node).\($0.socket)" }
                                   ?? (s.clientDescription.isEmpty ? "—" : s.clientDescription))
                            Text(addrStr)

                            TableNextColumn()
                            let volsStr = s.openVolumes.isEmpty ? "—" : s.openVolumes.joined(separator: ", ")
                            Text(volsStr)

                            TableNextColumn()
                            Text(PlatinumForm.formatDuration(Date().timeIntervalSince(s.connectedSince)))
                        }
                    }
                    .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), UI.platinumTableRowBgColor)
                    .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), UI.platinumTableRowAltBgColor)
                }

                Spacing()

                let sendW: Float = 114
                BeginDisabled(!sharing.isRunning || sharing.connectedSessions.isEmpty) { [self] in
                    SetNextItemWidth(max(120, boxInnerWidth - sendW - 8))
                    InputTextWithHint("##fs_broadcast", hint: "Broadcast message to all connected Macs...", text: sharing.$broadcastMessage)
                        .onSubmit { [self] in sharing.sendMessageToClients() }
                    SameLine(spacing: 8)
                    Button("Send Message", size: ImVec2(sendW, 0)) { [self] in
                        sharing.sendMessageToClients()
                    }
                }
                if !sharing.broadcastFeedback.isEmpty {
                    Caption(sharing.broadcastFeedback)
                }
            }

            Spacing()

            // Collapsible Server Info disclosure section
            DisclosureTriangle("fs_server_info_tri", isOpen: sharing.showServerInfo, size: 14) { [self] in
                sharing.showServerInfo.toggle()
            }
            SameLine(spacing: 6)
            TapArea("##fs_server_info_lbl", size: ImVec2(88, 16)) {
                Caption("Server Info")
            }
            .onTap { [self] in
                sharing.showServerInfo.toggle()
            }

            if sharing.showServerInfo {
                Spacing()
                let activeIface = !sharing.boundInterface.isEmpty
                    ? NetworkInterfaceDisplay.label(for: sharing.boundInterface)
                    : (!sharing.selectedInterface.isEmpty ? NetworkInterfaceDisplay.label(for: sharing.selectedInterface) : "—")
                let addrText = !sharing.boundAddress.isEmpty
                    ? sharing.boundAddress
                    : "\(sharing.networkNumber).\(sharing.localNode).250"
                let uptimeText = sharing.startedAt.map { PlatinumForm.formatDuration(Date().timeIntervalSince($0)) } ?? "Stopped"

                GenevaScope { [self] in
                    let leftLabelRightX: Float = 104
                    let rightLabelRightX: Float = 360

                    renderInfoRow(
                        leftLabel: "AppleTalk Name:", leftValue: sharing.serverName,
                        rightLabel: "Status:", rightValue: sharing.isRunning ? "Running" : "Stopped",
                        leftRightX: leftLabelRightX, rightRightX: rightLabelRightX
                    )
                    renderInfoRow(
                        leftLabel: "Interface:", leftValue: activeIface,
                        rightLabel: "Guest Access:", rightValue: sharing.allowGuest ? "On" : "Off",
                        leftRightX: leftLabelRightX, rightRightX: rightLabelRightX
                    )
                    renderInfoRow(
                        leftLabel: "Address:", leftValue: addrText,
                        rightLabel: "Read-Only:", rightValue: sharing.readOnly ? "On" : "Off",
                        leftRightX: leftLabelRightX, rightRightX: rightLabelRightX
                    )
                    let tmCount = sharing.volumes.filter { $0.isTimeMachineTarget && !sharing.effectiveReadOnly(for: $0) }.count
                    if !sharing.boundTCPAddress.isEmpty {
                        let bonjourText: String = {
                            guard sharing.enableBonjour else { return "Off" }
                            return tmCount > 0 ? "On (+Time Machine)" : "On"
                        }()
                        let slpText: String = {
                            guard sharing.enableSLP else { return "Off" }
                            return sharing.slpActive ? "On" : "Unavailable"
                        }()
                        renderInfoRow(
                            leftLabel: "TCP/IP Address:", leftValue: sharing.boundTCPAddress,
                            rightLabel: "Bonjour / SLP:", rightValue: "\(bonjourText) / \(slpText)",
                            leftRightX: leftLabelRightX, rightRightX: rightLabelRightX
                        )
                    }
                    renderInfoRow(
                        leftLabel: "Shared Folders:", leftValue: "\(sharing.volumes.count)",
                        rightLabel: "Running Time:", rightValue: uptimeText,
                        leftRightX: leftLabelRightX, rightRightX: rightLabelRightX
                    )
                }
            }

            Spacing()
        }
    }

    @UIBuilder private func renderInfoRow(
        leftLabel: String,
        leftValue: String,
        rightLabel: String,
        rightValue: String,
        leftRightX: Float,
        rightRightX: Float
    ) -> Void {
        let originX = UI.cursorPos.x
        let leftW = UI.calcTextSize(leftLabel).x
        SetCursorPosX(originX + max(0, leftRightX - leftW))
        Text(leftLabel)
        SameLine(spacing: 0)
        SetCursorPosX(originX + leftRightX + 8)
        Text(leftValue)
        SameLine(spacing: 0)
        let rightW = UI.calcTextSize(rightLabel).x
        SetCursorPosX(originX + max(leftRightX + 120, rightRightX - rightW))
        Text(rightLabel)
        SameLine(spacing: 0)
        SetCursorPosX(originX + rightRightX + 8)
        Text(rightValue)
    }
}
