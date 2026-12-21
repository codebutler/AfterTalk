// FileSharingScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 / AppleShare IP–inspired File Sharing Control Panel:
// - Setup tab: Network Identity, Shared Folders (persisted), Access group boxes
// - Activity tab: Connected Users multi-column Geneva table, Send Message,
//   and collapsible `Server Info` disclosure section displaying live bound runtime values.

import AppKit
import Foundation
import CImGui
import SwiftImGui
import AFPServer

@MainActor
struct FileSharingScreen: Screen {
    let appState: AppState

    private var sharing: FileSharingService { appState.fileSharingService }

    // Outer 524pt -> usable content width = 524 - 29 = 495pt
    private let panelWidth: Float = 524
    private let contentWidth: Float = 495

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoDocking.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        SetNextWindowSize(ImVec2(panelWidth, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))

        Window("AppleShare\(AfterTalkWindowID.fileSharing)", open: appState.$showFileSharing, flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .fileSharing }

            let rightEdgeX = PlatinumForm.windowPadX + contentWidth

            // Header with AppleShare icon, concise status, and Start/Stop button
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
            let startBtnW: Float = 88
            SameLine(offsetFromStartX: rightEdgeX - startBtnW)
            let canStart = !sharing.isStarting && !sharing.volumes.isEmpty && !appState.availableInterfaces.isEmpty
            if sharing.isRunning {
                Button("Stop", size: ImVec2(startBtnW, 0)) { [self] in
                    sharing.stop()
                }
            } else if sharing.isStarting {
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

            Spacing()

            let activityTitle = sharing.connectedSessions.isEmpty
                ? "Activity"
                : "Activity (\(sharing.connectedSessions.count))"

            PlatinumTabView(
                "##fs_tabs",
                tabs: ["Setup", activityTitle],
                selection: sharing.$selectedTabIndex,
                width: contentWidth,
                height: 0
            ) { [self] in
                if sharing.selectedTabIndex == 0 {
                    renderSetupTab()
                } else {
                    renderActivityTab()
                }
            }

            if !sharing.errorMessage.isEmpty {
                Spacing()
                Text(sharing.errorMessage)
                    .wrapped()
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.75, 0.12, 0.12, 1.0))
            }
            Spacing()
        }
    }

    // MARK: - Setup Tab

    @UIBuilder private func renderSetupTab() -> Void {
        let paneInnerWidth: Float = contentWidth - 24
        let boxInnerWidth: Float = paneInnerWidth - 20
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

        PlatinumGroupBox("Network Identity", width: paneInnerWidth) { [self] in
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
            }
        }

        Spacing()

        PlatinumGroupBox("Shared Folders", width: paneInnerWidth) { [self] in
            Child("##shared_folders", size: ImVec2(boxInnerWidth, 88),
                  childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)) { [self] in
                if sharing.volumes.isEmpty {
                    TextDisabled("No folders added. Click Add... to share a folder.")
                } else {
                    ListFontScope { [self] in
                        SelectableList(count: sharing.volumes.count, selection: sharing.$selectedVolumeIndex) { [self] i in
                            let v = sharing.volumes[i]
                            Image(textureID: SystemIconTextures.shared.folder16, size: ImVec2(16, 16))
                            SameLine(spacing: 6)
                            Text(v.name).tooltip(v.path)
                        }
                    }
                }
            }
            .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))

            Spacing()

            BeginDisabled(sharing.isRunning || sharing.isStarting) { [self] in
                Button("Add...", size: ImVec2(76, 0)) { [self] in
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = true
                    panel.prompt = "Share Folder"
                    if panel.runModal() == .OK {
                        for url in panel.urls {
                            sharing.addVolume(url: url)
                        }
                    }
                }
                SameLine(spacing: 8)
                BeginDisabled(!hasSelectedVolume) { [self] in
                    Button("Remove", size: ImVec2(76, 0)) { [self] in
                        sharing.removeSelectedVolume()
                    }
                }
            }

            Spacing()

            BeginDisabled(sharing.isRunning || sharing.isStarting || !hasSelectedVolume) { [self] in
                let volNameBinding = Binding<String>(
                    get: {
                        let idx = Int(sharing.selectedVolumeIndex)
                        guard idx >= 0 && idx < sharing.volumes.count else { return "" }
                        return sharing.volumes[idx].name
                    },
                    set: { newValue in
                        let idx = Int(sharing.selectedVolumeIndex)
                        guard idx >= 0 && idx < sharing.volumes.count else { return }
                        sharing.volumes[idx].name = newValue
                        sharing.persistConfig()
                    }
                )
                Text("Volume Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                SetNextItemWidth(fieldWidth)
                InputTextWithHint("##fs_vol_name", hint: "(select a folder above)", text: volNameBinding)
            }
        }

        Spacing()

        PlatinumGroupBox("Access", width: paneInnerWidth) { [self] in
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
    }

    // MARK: - Activity Tab (AppleShare IP 6 Server Status Style)

    @UIBuilder private func renderActivityTab() -> Void {
        let paneInnerWidth: Float = contentWidth - 24
        let boxInnerWidth: Float = paneInnerWidth - 20

        PlatinumGroupBox("Connected Users", width: paneInnerWidth) { [self] in
            // Multi-column Platinum table (read-only live session list)
            ListFontScope { [self] in
                Table(
                    "##fs_connected_users",
                    columns: 4,
                    flags: PlatinumForm.tableFlags,
                    outerSize: ImVec2(boxInnerWidth, 128)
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
                        let userDisplay = s.isGuest ? "Guest" : (s.userName.isEmpty ? "(signing in)" : s.userName)
                        Image(textureID: SystemIconTextures.shared.finder16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Text(userDisplay)

                        TableNextColumn()
                        let addrStr = s.client.map { "\($0.network).\($0.node).\($0.socket)" } ?? "—"
                        Text(addrStr)

                        TableNextColumn()
                        let volsStr = s.openVolumes.isEmpty ? "—" : s.openVolumes.joined(separator: ", ")
                        Text(volsStr)

                        TableNextColumn()
                        Text(PlatinumForm.formatDuration(Date().timeIntervalSince(s.connectedSince)))
                    }
                }
                .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBg.rawValue), ImVec4(1.0, 1.0, 1.0, 1.0))
                .styleColor(ImGuiCol(ImGuiCol_TableRowBgAlt.rawValue), ImVec4(0.96, 0.96, 0.96, 1.0))
            }

            Spacing()

            // Send Message bar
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

        // Collapsible Server Info disclosure section (clicking triangle OR title toggles)
        let triCursor = UI.cursorPos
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
        _ = triCursor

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
                let rightLabelRightX: Float = 352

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
                renderInfoRow(
                    leftLabel: "Shared Folders:", leftValue: "\(sharing.volumes.count)",
                    rightLabel: "Running Time:", rightValue: uptimeText,
                    leftRightX: leftLabelRightX, rightRightX: rightLabelRightX
                )
            }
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

    private var hasSelectedVolume: Bool {
        sharing.selectedVolumeIndex >= 0 && sharing.selectedVolumeIndex < Int32(sharing.volumes.count)
    }
}
