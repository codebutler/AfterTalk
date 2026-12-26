// NetworkAssistantScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum Apple Network Assistant (ANA) administrator window
// and live Remote Screen Observe/Control window.
//
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG:
// - Standard beveled Platinum chrome (#DDDDDD), white recessed list/grid wells (#FFFFFF),
//   crisp black Charcoal/Geneva text, and classic Mac icons.
// - Two-tab layout inside the main Network Assistant window:
//   - Tab 0: Computers (multi-column Geneva list: Computer, Zone, Address, OS / Model, Status)
//   - Tab 1: Observe Grid (multi-Mac live scaled desktop thumbnail grid)
// - Dedicated Remote Screen window (`ANARemoteScreenView`) for Observe & Control mode,
//   rendering live RGBA8888 framebuffers across macOS (Metal) and Linux (SDL3 + OpenGL3)
//   with interactive mouse & Classic Mac ADB keyboard forwarding.

import Foundation
import SwiftImGui
import CImGui
import AppleTalkCore
import AppleNetworkAssistant
import Utilities

// MARK: - Main Network Assistant Lab Window

@MainActor
struct NetworkAssistantScreen: Screen {
    let appState: AppState

    private var ana: ANAService { appState.anaService }

    // Outer 740pt -> usable content width = 711pt; tab inner = 687pt
    private let panelWidth: Float = 740
    private let contentWidth: Float = 711
    private let tabInnerWidth: Float = 687

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    private var useHelper: Bool {
        let iface = appState.selectedInterfaceName.isEmpty
            ? (appState.availableInterfaces.first ?? "")
            : appState.selectedInterfaceName
        return appState.shouldUseHelper(forInterface: iface)
    }

    @UIBuilder var body: Void {
        Window("Network Assistant\(AfterTalkWindowID.networkAssistant)",
               open: appState.$showNetworkAssistant,
               size: ImVec2(panelWidth, 0),
               sizeCondition: .always,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .networkAssistant }

            let rightEdgeX = PlatinumForm.windowPadX + contentWidth

            // Classic Mac header: Monitor icon + status caption + Refresh button
            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Apple Network Assistant")
                if ana.isDiscovering {
                    Caption("Searching AppleTalk zones for Network Assistant clients...")
                } else if ana.machines.isEmpty {
                    Caption("No clients discovered yet. Click Refresh to scan AppleTalk.")
                } else {
                    let lockedCount = ana.machines.filter(\.isScreenLocked).count
                    let lockSuffix = lockedCount > 0 ? " · \(PlatinumForm.plural(lockedCount, "locked"))" : ""
                    Caption("\(PlatinumForm.plural(ana.machines.count, "Classic Mac")) listed\(lockSuffix)")
                }
            }

            let refreshW: Float = 84
            let addIPW: Float = 84
            SameLine(offsetFromStartX: rightEdgeX - refreshW - addIPW - 6)
            Button("Add IP...", size: ImVec2(addIPW, 0)) { [self] in
                ana.connectIPHostDraft = ""
                ana.connectIPPortDraft = "3283"
                ana.showConnectIPModal = true
            }
            SameLine(spacing: 6)
            BeginDisabled(ana.isDiscovering) { [self] in
                Button("Refresh", size: ImVec2(refreshW, 0)) { [self] in
                    appState.refreshNetworkAssistantClients()
                }
            }

            Spacing()

            // Classic Platinum Tab View: Computers List vs Observe Thumbnail Grid
            PlatinumTabView(
                "##aftertalk_ana_tabs",
                tabs: ["Computers", "Observe Grid"],
                selection: ana.$selectedViewTab,
                width: contentWidth
            ) { [self] in
                if ana.selectedViewTab == 0 {
                    renderComputersListTab()
                } else {
                    renderObserveGridTab()
                }
            }

            if !ana.statusFeedback.isEmpty {
                Spacing()
                Caption(ana.statusFeedback)
            }
            if !ana.errorMessage.isEmpty {
                Spacing()
                Text(ana.errorMessage)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            Spacing()

            // Bottom Classic Platinum Action Button Bar
            let selected = ana.selectedMachine
            let hasSelection = selected != nil
            let isLocked = selected?.isScreenLocked == true

            BeginDisabled(!hasSelection) { [self] in
                Button("Observe...", size: ImVec2(86, 0)) { [self] in
                    if let m = selected {
                        ana.openRemoteScreen(for: m, controlMode: false, useHelper: useHelper)
                    }
                }
                SameLine(spacing: 6)
                Button("Control...", size: ImVec2(84, 0)) { [self] in
                    if let m = selected {
                        ana.openRemoteScreen(for: m, controlMode: true, useHelper: useHelper)
                    }
                }
                SameLine(spacing: 6)
                Button("Info...", size: ImVec2(64, 0)) { [self] in
                    if let m = selected {
                        ana.requestInventory(for: m, useHelper: useHelper)
                    }
                }
                SameLine(spacing: 6)
                Button("Message...", size: ImVec2(86, 0)) { [self] in
                    ana.messageTitleDraft = "Message from Administrator"
                    ana.messageBodyDraft = ""
                    ana.showSendMessageModal = true
                }
                SameLine(spacing: 6)
                Button(isLocked ? "Unlock" : "Lock...", size: ImVec2(76, 0)) { [self] in
                    guard let m = selected else { return }
                    if m.isScreenLocked {
                        ana.setScreenLocked(for: m, locked: false, message: "", useHelper: useHelper)
                    } else {
                        ana.lockMessageDraft = m.curtainMessage.isEmpty
                            ? "Eyes on the front of the room."
                            : m.curtainMessage
                        ana.showLockModal = true
                    }
                }
                SameLine(spacing: 6)
                Button("Admin...", size: ImVec2(78, 0)) { [self] in
                    OpenPopup.now("##ana_admin_menu")
                }
            }

            Popup("##ana_admin_menu") { [self] in
                MenuItem("Open Application...") { [self] in
                    ana.launchAppDraft = "SimpleText"
                    ana.showLaunchAppModal = true
                }
                MenuItem("Empty Trash") { [self] in
                    if let m = ana.selectedMachine {
                        ana.emptyTrash(on: m, useHelper: useHelper)
                    }
                }
                MenuItem("Log Out User") { [self] in
                    if let m = ana.selectedMachine {
                        ana.logoutUser(on: m, useHelper: useHelper)
                    }
                }
                Separator()
                MenuItem("Sleep Computer...") { [self] in
                    ana.pendingPowerAction = .sleep
                    ana.showPowerConfirmModal = true
                }
                MenuItem("Restart Computer...") { [self] in
                    ana.pendingPowerAction = .restart
                    ana.showPowerConfirmModal = true
                }
                MenuItem("Shut Down Computer...") { [self] in
                    ana.pendingPowerAction = .shutDown
                    ana.showPowerConfirmModal = true
                }
            }

            // Classic Mac OS 9 Modal Dialogs
            renderConnectIPModal()
            renderPasswordModal()
            renderSendMessageModal()
            renderLockModal()
            renderInventoryModal()
            renderLaunchAppModal()
            renderPowerConfirmModal()
        }
    }

    // MARK: - Tab 0: Computers Multi-Column Geneva List

    @UIBuilder private func renderComputersListTab() -> Void {
        ListFontScope { [self] in
            Table(
                "##ana_computers_table",
                columns: 5,
                flags: PlatinumForm.tableFlags,
                outerSize: ImVec2(tabInnerWidth, 250)
            ) { [self] in
                TableSetupColumn("Computer", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.25)
                TableSetupColumn("Zone", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.14)
                TableSetupColumn("Address", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                TableSetupColumn("OS / Model", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthStretch.rawValue), initWidthOrWeight: 0.44)
                TableSetupColumn("Status", flags: ImGuiTableColumnFlags(ImGuiTableColumnFlags_WidthFixed.rawValue), initWidthOrWeight: 82)
                TableSetupScrollFreeze(cols: 0, rows: 1)
                TableHeadersRow()

                if ana.machines.isEmpty {
                    TableNextRow()
                    TableNextColumn()
                    TextDisabled("No Network Assistant clients found.")
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                    TableNextColumn()
                } else {
                    ForEachIndex(0..<ana.machines.count) { i in
                        let machine = ana.machines[i]
                        let isSel = (ana.selectedMachineID == machine.id)
                        let textCol = UI.platinumRowTextColor(selected: isSel)

                        TableNextRow()
                        if isSel {
                            TableSetBgColor(
                                target: ImGuiTableBgTarget(ImGuiTableBgTarget_RowBg0.rawValue),
                                color: UI.platinumRowHighlightU32()
                            )
                        }

                        TableNextColumn()
                        Image(textureID: SystemIconTextures.shared.monitor16, size: ImVec2(14, 14))
                        SameLine(spacing: 5)
                        Selectable(
                            "\(machine.endpoint.name)##ana_row_\(i)",
                            selected: .constant(isSel),
                            flags: ImGuiSelectableFlags(
                                ImGuiSelectableFlags_SpanAllColumns.rawValue |
                                ImGuiSelectableFlags_AllowOverlap.rawValue |
                                ImGuiSelectableFlags_AllowDoubleClick.rawValue
                            )
                        ) { [self] in
                            ana.selectedMachineID = machine.id
                        }
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                        .onDoubleClicked { [self] in
                            ana.selectedMachineID = machine.id
                            ana.openRemoteScreen(for: machine, controlMode: false, useHelper: useHelper)
                        }

                        TableNextColumn()
                        Text(machine.endpoint.zone)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(machine.endpoint.addressString)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(machine.osAndModelSummary)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)

                        TableNextColumn()
                        Text(machine.isScreenLocked ? "Locked" : machine.statusText)
                            .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), textCol)
                    }
                }
            }
        }
    }

    // MARK: - Tab 1: Observe Thumbnail Grid

    @UIBuilder private func renderObserveGridTab() -> Void {
        Child(
            "##ana_observe_grid_well",
            size: ImVec2(tabInnerWidth, 424),
            childFlags: ImGuiChildFlags(ImGuiChildFlags_Borders.rawValue)
        ) { [self] in
            if ana.machines.isEmpty {
                Dummy(width: 0, height: 170)
                SetCursorPosX(240)
                TextDisabled("No clients available to observe.")
            } else {
                let columns = 2
                let thumbW: Float = 208
                let thumbH: Float = 156
                let cellW: Float = 296
                let cellH: Float = 196
                let leftMargin: Float = 24
                let hGap: Float = 36
                let vGap: Float = 12

                let rowCount = (ana.machines.count + columns - 1) / columns
                ForEachIndex(0..<rowCount) { row in
                    ForEachIndex(0..<columns) { col in
                        let idx = row * columns + col
                        if idx < ana.machines.count {
                            let machine = ana.machines[idx]
                            let isSel = (ana.selectedMachineID == machine.id)
                            let cellX = leftMargin + Float(col) * (cellW + hGap)
                            let cellY = 10 + Float(row) * (cellH + vGap)
                            let thumbX = cellX + (cellW - (thumbW + 4)) / 2

                            SetCursorPos(ImVec2(cellX, cellY))
                            TapArea("ana_grid_\(idx)", size: ImVec2(cellW, cellH)) { [self] in
                                let borderColor: ImU32 = isSel ? UI.platinumHighlightU32() : 0xFF000000
                                let borderThickness: Float = isSel ? 2.0 : 1.0

                                // Crisp Platinum framed desktop thumbnail
                                SetCursorPos(ImVec2(thumbX, cellY + 2))
                                Canvas(width: thumbW + 4, height: thumbH + 4) { dl, rect in
                                    dl.pointee.AddRectFilled(
                                        ImVec2(rect.minX, rect.minY),
                                        ImVec2(rect.maxX, rect.maxY),
                                        0xFF222222,
                                        0, 0
                                    )
                                    if machine.thumbnailTextureID != ImTextureID_Invalid {
                                        dl.pointee.AddImage(
                                            ImTextureRef(machine.thumbnailTextureID),
                                            ImVec2(rect.minX + 2, rect.minY + 2),
                                            ImVec2(rect.minX + 2 + thumbW, rect.minY + 2 + thumbH),
                                            ImVec2(0, 0),
                                            ImVec2(1, 1),
                                            0xFFFFFFFF
                                        )
                                    }
                                    dl.pointee.AddRect(
                                        ImVec2(rect.minX, rect.minY),
                                        ImVec2(rect.maxX, rect.maxY),
                                        borderColor,
                                        0, 0,
                                        borderThickness
                                    )
                                }

                                // Classic Mac Finder icon-style label (highlighted rect when selected)
                                let statusSuffix = machine.isScreenLocked ? " [Locked]" : ""
                                let titleLine = "\(machine.endpoint.name)\(statusSuffix)"
                                let subLine = "\(machine.endpoint.zone) · \(machine.endpoint.addressString)"
                                GenevaScope {
                                    let titleW = UI.calcTextSize(titleLine).x
                                    let titleX = cellX + (cellW - titleW) / 2
                                    let titleY = cellY + thumbH + 10
                                    if isSel {
                                        SetCursorPos(ImVec2(titleX - 4, titleY - 1))
                                        Canvas(width: titleW + 8, height: 15) { dl, rect in
                                            dl.pointee.AddRectFilled(
                                                ImVec2(rect.minX, rect.minY),
                                                ImVec2(rect.maxX, rect.maxY),
                                                UI.platinumRowHighlightU32(),
                                                0, 0
                                            )
                                        }
                                    }
                                    SetCursorPos(ImVec2(titleX, titleY))
                                    Text(titleLine)
                                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumRowTextColor(selected: isSel))

                                    let subW = UI.calcTextSize(subLine).x
                                    SetCursorPos(ImVec2(cellX + (cellW - subW) / 2, titleY + 15))
                                    Text(subLine)
                                }
                            }
                            .onTap { [self] in
                                ana.selectedMachineID = machine.id
                            }
                            .onDoubleTap { [self] in
                                ana.selectedMachineID = machine.id
                                ana.openRemoteScreen(for: machine, controlMode: false, useHelper: useHelper)
                            }
                        }
                    }
                }
                let totalH = Float(rowCount) * (cellH + vGap) + 8
                SetCursorPos(ImVec2(0, totalH))
                Dummy(width: 1, height: 4)
            }
        }
        .styleColor(ImGuiCol(ImGuiCol_ChildBg.rawValue), UI.platinumDocumentBgColor)
    }

    // MARK: - Classic Mac OS 9 Modal Dialogs

    @UIBuilder private func renderConnectIPModal() -> Void {
        OpenPopupTrigger("Add Computer by IP###ana_connect_ip_modal", trigger: ana.$showConnectIPModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Add Computer by IP###ana_connect_ip_modal", flags: modalFlags) { [self] in
            let modalW: Float = 360
            Text("Enter the IPv4 address of an ANA 4.0 or ARD 1.x workstation (UDP 3283):")
            Spacing()

            Text("Address:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 76)
            SetNextItemWidth(modalW - 76)
            InputText("##ana_ip_host", text: ana.$connectIPHostDraft)

            Text("UDP Port:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 76)
            SetNextItemWidth(96)
            InputText("##ana_ip_port", text: ana.$connectIPPortDraft)

            Spacing()
            let btnW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - btnW * 2 - 8)
            Button("Cancel", size: ImVec2(btnW, 0)) { [self] in
                ana.showConnectIPModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            BeginDisabled(ana.connectIPHostDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { [self] in
                Button("Add", size: ImVec2(btnW, 0)) { [self] in
                    ana.addUDPWorkstation(host: ana.connectIPHostDraft, portString: ana.connectIPPortDraft)
                    ana.showConnectIPModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            }
        }
    }

    @UIBuilder private func renderPasswordModal() -> Void {
        OpenPopupTrigger("Connect to Client###ana_password_modal", trigger: ana.$showPasswordModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Connect to Client###ana_password_modal", flags: modalFlags) { [self] in
            let modalW: Float = 360
            let pendingMachine = ana.machines.first(where: { $0.id == ana.pendingAuthMachineID })
            let name = pendingMachine?.endpoint.name ?? "Classic Mac"

            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Enter the Network Assistant credentials for")
                Text("\"\(name)\":")
            }

            Spacing()
            Text("User:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 88)
            SetNextItemWidth(modalW - 88)
            InputText("##ana_user_input", text: ana.$usernameDraft)

            Text("Password:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 88)
            SetNextItemWidth(modalW - 88)
            InputText(
                "##ana_pwd_input",
                text: ana.$passwordDraft,
                flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
            )
            Caption("Leave User blank for Classic Mac OS (default password: xyzzy).")

            if !ana.passwordPromptError.isEmpty {
                Spacing()
                TextWrapped(ana.passwordPromptError)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            Spacing()
            let okW: Float = 84
            let cancelW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - okW - cancelW - 8)
            Button("Cancel", size: ImVec2(cancelW, 0)) { [self] in
                ana.showPasswordModal = false
                ana.passwordPromptError = ""
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            Button("Connect", size: ImVec2(okW, 0)) { [self] in
                CloseCurrentPopup.now()
                ana.submitPasswordPrompt(useHelper: useHelper)
            }
            .isDefault(true)
        }
    }

    @UIBuilder private func renderSendMessageModal() -> Void {
        OpenPopupTrigger("Send Message###ana_send_message_modal", trigger: ana.$showSendMessageModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Send Message###ana_send_message_modal", flags: modalFlags) { [self] in
            let modalW: Float = 400
            let targetName = ana.selectedMachine?.endpoint.name ?? "Selected Computer"
            Text("Send a text message to \"\(targetName)\":")
            Spacing()

            Text("Title:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 72)
            SetNextItemWidth(modalW - 72)
            InputText("##ana_msg_title", text: ana.$messageTitleDraft)

            Text("Message:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 72)
            SetNextItemWidth(modalW - 72)
            InputText("##ana_msg_body", text: ana.$messageBodyDraft)

            Spacing()
            let sendW: Float = 84
            let cancelW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - sendW - cancelW - 8)
            Button("Cancel", size: ImVec2(cancelW, 0)) { [self] in
                ana.showSendMessageModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            BeginDisabled(ana.messageBodyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { [self] in
                Button("Send", size: ImVec2(sendW, 0)) { [self] in
                    if let m = ana.selectedMachine {
                        ana.sendMessage(
                            to: m,
                            title: ana.messageTitleDraft,
                            body: ana.messageBodyDraft,
                            useHelper: useHelper
                        )
                    }
                    ana.showSendMessageModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            }
        }
    }

    @UIBuilder private func renderLockModal() -> Void {
        OpenPopupTrigger("Lock Screen###ana_lock_modal", trigger: ana.$showLockModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Lock Screen###ana_lock_modal", flags: modalFlags) { [self] in
            let modalW: Float = 400
            let targetName = ana.selectedMachine?.endpoint.name ?? "Selected Computer"
            Text("Lock the screen on \"\(targetName)\" with a curtain message:")
            Spacing()

            Text("Message:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 76)
            SetNextItemWidth(modalW - 76)
            InputText("##ana_lock_msg", text: ana.$lockMessageDraft)

            Spacing()
            let lockW: Float = 84
            let cancelW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - lockW - cancelW - 8)
            Button("Cancel", size: ImVec2(cancelW, 0)) { [self] in
                ana.showLockModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            Button("Lock", size: ImVec2(lockW, 0)) { [self] in
                if let m = ana.selectedMachine {
                    ana.setScreenLocked(
                        for: m,
                        locked: true,
                        message: ana.lockMessageDraft,
                        useHelper: useHelper
                    )
                }
                ana.showLockModal = false
                CloseCurrentPopup.now()
            }
            .isDefault(true)
        }
    }

    @UIBuilder private func renderInventoryModal() -> Void {
        OpenPopupTrigger("Computer Info###ana_inventory_modal", trigger: ana.$showInventoryModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Computer Info###ana_inventory_modal", flags: modalFlags) { [self] in
            let modalW: Float = 440
            if let report = ana.inventoryModalReport {
                Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
                SameLine(spacing: 12)
                Group {
                    Text(report.computerName)
                    Caption("\(report.osVersion) · \(report.networkAssistantVersion)")
                }

                Spacing()
                PlatinumGroupBox("Hardware & Network", width: modalW) {
                    GenevaScope {
                        let labelX: Float = 112
                        PlatinumKeyValueRow(label: "Model:", value: report.machineModel, labelRightX: labelX)
                        PlatinumKeyValueRow(label: "Processor:", value: report.cpuDescription, labelRightX: labelX)
                        PlatinumKeyValueRow(label: "Memory:", value: "\(report.ramMegabytes) MB", labelRightX: labelX)
                        PlatinumKeyValueRow(label: "Display:", value: "\(report.screenWidth) × \(report.screenHeight) (\(report.colorDepthBits)-bit)", labelRightX: labelX)
                        PlatinumKeyValueRow(label: "AppleTalk:", value: report.appleTalkAddress.isEmpty ? "—" : report.appleTalkAddress, labelRightX: labelX)
                        PlatinumKeyValueRow(label: "IP Address:", value: report.ipAddress.isEmpty ? "—" : report.ipAddress, labelRightX: labelX)
                        PlatinumKeyValueRow(label: "Uptime:", value: PlatinumForm.formatDuration(TimeInterval(report.uptimeSeconds)), labelRightX: labelX)
                    }
                }

                Spacing()
                PlatinumGroupBox("Software & Session", width: modalW) {
                    GenevaScope {
                        let labelX: Float = 112
                        PlatinumKeyValueRow(label: "Screen Lock:", value: report.isScreenLocked ? "Locked (\(report.curtainMessage))" : "Unlocked", labelRightX: labelX)
                        PlatinumKeyValueRow(label: "Frontmost App:", value: report.frontmostApplication, labelRightX: labelX)
                        PlatinumKeyValueRow(label: "Running Apps:", value: report.runningApplications.joined(separator: ", "), labelRightX: labelX)
                        PlatinumKeyValueRow(label: "Volumes:", value: report.mountedVolumes.joined(separator: ", "), labelRightX: labelX)
                    }
                }
            } else {
                TextDisabled("No inventory report available.")
            }

            Spacing()
            let doneW: Float = 80
            SetCursorPosX(PlatinumForm.windowPadX + modalW - doneW)
            Button("OK", size: ImVec2(doneW, 0)) { [self] in
                ana.showInventoryModal = false
                CloseCurrentPopup.now()
            }
            .isDefault(true)
        }
    }

    @UIBuilder private func renderLaunchAppModal() -> Void {
        OpenPopupTrigger("Open Application###ana_launch_modal", trigger: ana.$showLaunchAppModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Open Application###ana_launch_modal", flags: modalFlags) { [self] in
            let modalW: Float = 380
            Text("Application name or Classic Mac path:")
            Spacing()
            SetNextItemWidth(modalW)
            InputText("##ana_launch_name", text: ana.$launchAppDraft)
            Spacing()
            let btnW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - btnW * 2 - 8)
            Button("Cancel", size: ImVec2(btnW, 0)) { [self] in
                ana.showLaunchAppModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            Button("Open", size: ImVec2(btnW, 0)) { [self] in
                if let m = ana.selectedMachine {
                    ana.openApplication(ana.launchAppDraft, on: m, useHelper: useHelper)
                }
                ana.showLaunchAppModal = false
                CloseCurrentPopup.now()
            }
            .isDefault(true)
        }
    }

    @UIBuilder private func renderPowerConfirmModal() -> Void {
        OpenPopupTrigger("Confirm Power Action###ana_power_modal", trigger: ana.$showPowerConfirmModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Confirm Power Action###ana_power_modal", flags: modalFlags) { [self] in
            let modalW: Float = 380
            let targetName = ana.selectedMachine?.endpoint.name ?? "Selected Computer"
            let actionName = ana.pendingPowerAction.description

            Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("\(actionName) \"\(targetName)\"?")
                Caption("Unsaved work on the remote Classic Mac may be lost.")
            }

            Spacing()
            let btnW: Float = 96
            SetCursorPosX(PlatinumForm.windowPadX + modalW - btnW * 2 - 8)
            Button("Cancel", size: ImVec2(btnW, 0)) { [self] in
                ana.showPowerConfirmModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            Button(actionName, size: ImVec2(btnW, 0)) { [self] in
                if let m = ana.selectedMachine {
                    ana.performPowerAction(ana.pendingPowerAction, on: m, useHelper: useHelper)
                }
                ana.showPowerConfirmModal = false
                CloseCurrentPopup.now()
            }
            .isDefault(true)
        }
    }
}

// MARK: - Dedicated Platinum Remote Screen Window (Observe & Control)

@MainActor
struct ANARemoteScreenView: Screen {
    let window: ANARemoteScreenWindow
    let appState: AppState

    private var ana: ANAService { appState.anaService }

    private var useHelper: Bool {
        let iface = appState.selectedInterfaceName.isEmpty
            ? (appState.availableInterfaces.first ?? "")
            : appState.selectedInterfaceName
        return appState.shouldUseHelper(forInterface: iface)
    }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let displayW: Float = 640
        let displayH: Float = 480
        // Outer width = framed canvas (644) + Platinum window chrome & padding (29)
        let outerW: Float = displayW + 4 + 29

        Window("\(window.windowTitle)\(window.windowID)",
               open: window.$isOpen,
               size: ImVec2(outerW, 0),
               sizeCondition: .always,
               flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .anaRemoteScreen(window) }

            let machine = ana.machines.first(where: { $0.id == window.machineID })

            // Top Classic Platinum Control Strip (Observe vs Control + Curtain + Message + Info)
            let modeBinding = Binding<Int32>(
                get: { window.isControlMode ? 1 : 0 },
                set: { newVal in
                    window.isControlMode = (newVal == 1)
                    if !window.isScreenLocked {
                        window.statusText = window.isControlMode ? "Controlling" : "Observing"
                    }
                }
            )
            RadioButtonInt("Observe", value: modeBinding, buttonValue: 0)
            SameLine(spacing: 12)
            RadioButtonInt("Control", value: modeBinding, buttonValue: 1)

            SameLine(spacing: 16)
            Button(window.isScreenLocked ? "Unlock Screen" : "Lock Screen...", size: ImVec2(106, 0)) { [self] in
                guard let m = machine else { return }
                if window.isScreenLocked {
                    ana.setScreenLocked(for: m, locked: false, message: "", useHelper: useHelper)
                } else {
                    window.curtainMessageDraft = window.curtainMessage
                    window.showLockCurtainModal = true
                }
            }
            SameLine(spacing: 6)
            Button("Message...", size: ImVec2(84, 0)) { [self] in
                window.messageTitleDraft = "Message from Administrator"
                window.messageBodyDraft = ""
                window.showSendMessageModal = true
            }
            SameLine(spacing: 6)
            Button("Info...", size: ImVec2(58, 0)) { [self] in
                if let m = machine {
                    ana.requestInventory(for: m, useHelper: useHelper)
                }
            }
            SameLine(spacing: 6)
            Button("Refresh", size: ImVec2(66, 0)) { [self] in
                ana.requestFullFrameRefresh(for: window)
            }
            SameLine(spacing: 6)
            Button("Disconnect", size: ImVec2(82, 0)) { [self] in
                ana.disconnectRemoteWindow(window)
            }

            Spacing()

            // Crisp Beveled Remote Display Viewport
            let screenOrigin = UI.cursorScreenPos
            TapArea("##ana_remote_canvas_\(window.id.uuidString)", size: ImVec2(displayW + 4, displayH + 4)) { [self] in
                Canvas(width: displayW + 4, height: displayH + 4) { dl, rect in
                    dl.pointee.AddRectFilled(
                        ImVec2(rect.minX, rect.minY),
                        ImVec2(rect.maxX, rect.maxY),
                        0xFF1A1A1A,
                        0, 0
                    )
                    if window.screenTextureID != ImTextureID_Invalid {
                        dl.pointee.AddImage(
                            ImTextureRef(window.screenTextureID),
                            ImVec2(rect.minX + 2, rect.minY + 2),
                            ImVec2(rect.minX + 2 + displayW, rect.minY + 2 + displayH),
                            ImVec2(0, 0),
                            ImVec2(1, 1),
                            0xFFFFFFFF
                        )
                    }
                    // Highlight border with Appearance Manager accent only when Control mode is active.
                    let borderCol: ImU32 = (window.isControlMode && !window.isScreenLocked)
                        ? UI.platinumHighlightU32()
                        : 0xFF000000
                    dl.pointee.AddRect(
                        ImVec2(rect.minX, rect.minY),
                        ImVec2(rect.maxX, rect.maxY),
                        borderCol,
                        0, 0,
                        (window.isControlMode && !window.isScreenLocked) ? 2.0 : 1.0
                    )
                }
            }
            .onHover { [self] hovered in
                handleRemoteMouseInput(
                    hovered: hovered,
                    origin: screenOrigin,
                    displayW: displayW,
                    displayH: displayH
                )
            }
            .onDoubleTap { [self] in
                let coords = mappedRemoteCoords(origin: screenOrigin, displayW: displayW, displayH: displayH)
                ana.forwardMouseEvent(
                    ANAMouseEvent(x: coords.x, y: coords.y, action: .doubleClick, buttonMask: 0x01, modifiers: currentModifiers()),
                    to: window
                )
            }

            // Forward keyboard events when this Remote Screen window is focused and in Control mode.
            OnWindowFocused { [self] in
                handleRemoteKeyboardInput()
            }

            Spacing()

            // Classic Platinum Footer Status Line
            GenevaScope {
                let modeLabel = window.isScreenLocked
                    ? "Screen Curtain Active — \"\(window.curtainMessage)\""
                    : (window.isControlMode
                        ? "Control Mode Active — Mouse and keyboard forwarded to \(window.computerName)"
                        : "Observe Mode — Viewing \(window.computerName) (read-only)")
                Text(modeLabel)
                let statsText = "\(window.screenWidth)×\(window.screenHeight) · \(window.addressString) · Frame #\(max(1, window.frameCount))"
                let statsW = UI.calcTextSize(statsText).x
                SameLine(offsetFromStartX: PlatinumForm.windowPadX + displayW + 4 - statsW)
                Text(statsText)
            }

            // Per-window Send Message & Lock Curtain modals
            renderWindowMessageModal(machine: machine)
            renderWindowLockModal(machine: machine)
        }
    }

    // MARK: - Remote Input Mapping (Control Mode)

    private func mappedRemoteCoords(origin: ImVec2, displayW: Float, displayH: Float) -> (x: UInt16, y: UInt16) {
        let mouse = UI.mousePos
        let relX = max(0, min(1, (mouse.x - (origin.x + 2)) / max(1, displayW)))
        let relY = max(0, min(1, (mouse.y - (origin.y + 2)) / max(1, displayH)))
        let rx = UInt16(min(max(0, Int(relX * Float(window.screenWidth))), max(0, window.screenWidth - 1)))
        let ry = UInt16(min(max(0, Int(relY * Float(window.screenHeight))), max(0, window.screenHeight - 1)))
        return (rx, ry)
    }

    private func currentModifiers() -> ANAModifierFlags {
        var flags: ANAModifierFlags = []
        let io = UI.io.pointee
        if io.KeySuper { flags.insert(.command) }
        if io.KeyShift { flags.insert(.shift) }
        if io.KeyAlt { flags.insert(.option) }
        if io.KeyCtrl { flags.insert(.control) }
        return flags
    }

    private func handleRemoteMouseInput(hovered: Bool, origin: ImVec2, displayW: Float, displayH: Float) {
        guard window.isControlMode, !window.isScreenLocked, hovered else { return }
        let coords = mappedRemoteCoords(origin: origin, displayW: displayW, displayH: displayH)
        let mods = currentModifiers()
        let isDown = UI.isMouseDown(0)

        if Int(coords.x) != window.lastPointerX || Int(coords.y) != window.lastPointerY {
            window.lastPointerX = Int(coords.x)
            window.lastPointerY = Int(coords.y)
            ana.forwardMouseEvent(
                ANAMouseEvent(
                    x: coords.x,
                    y: coords.y,
                    action: .move,
                    buttonMask: isDown ? 0x01 : 0x00,
                    modifiers: mods
                ),
                to: window
            )
        }

        if isDown && !window.wasLeftMouseDown {
            window.wasLeftMouseDown = true
            ana.forwardMouseEvent(
                ANAMouseEvent(x: coords.x, y: coords.y, action: .buttonDown, buttonMask: 0x01, modifiers: mods),
                to: window
            )
        } else if !isDown && window.wasLeftMouseDown {
            window.wasLeftMouseDown = false
            ana.forwardMouseEvent(
                ANAMouseEvent(x: coords.x, y: coords.y, action: .buttonUp, buttonMask: 0x00, modifiers: mods),
                to: window
            )
        }
    }

    private func handleRemoteKeyboardInput() {
        guard window.isControlMode, !window.isScreenLocked else { return }
        guard UI.isWindowFocused(), !UI.isWantTextInput else { return }
        guard !window.showSendMessageModal, !window.showLockCurtainModal else { return }

        let mods = currentModifiers()

        // Forward printable typed characters mapped to Classic Mac ADB virtual keycodes.
        let typed = UI.typedCharacters
        if !typed.isEmpty {
            let encoded = MacRomanCodec.encodeWithReplacement(typed)
            for byte in encoded {
                let adb = ANAKeyEvent.adbKeyCode(forASCII: byte)
                ana.forwardKeyEvent(
                    ANAKeyEvent(virtualKeyCode: adb, macRomanChar: byte, action: .keyDown, modifiers: mods),
                    to: window
                )
            }
        }

        // Forward Classic Mac navigation & editing keys.
        let specialKeys: [(ImGuiKey, UInt8, UInt8)] = [
            (ImGuiKey_Enter, ANAKeyEvent.ADBKeyCode.returnKey, 0x0D),
            (ImGuiKey_Backspace, ANAKeyEvent.ADBKeyCode.delete, 0x08),
            (ImGuiKey_Tab, ANAKeyEvent.ADBKeyCode.tab, 0x09),
            (ImGuiKey_Escape, ANAKeyEvent.ADBKeyCode.escape, 0x1B),
            (ImGuiKey_LeftArrow, ANAKeyEvent.ADBKeyCode.leftArrow, 0x1C),
            (ImGuiKey_RightArrow, ANAKeyEvent.ADBKeyCode.rightArrow, 0x1D),
            (ImGuiKey_UpArrow, ANAKeyEvent.ADBKeyCode.upArrow, 0x1E),
            (ImGuiKey_DownArrow, ANAKeyEvent.ADBKeyCode.downArrow, 0x1F),
        ]
        for (imKey, adbCode, macChar) in specialKeys where UI.isKeyPressed(imKey, repeat: true) {
            ana.forwardKeyEvent(
                ANAKeyEvent(virtualKeyCode: adbCode, macRomanChar: macChar, action: .keyDown, modifiers: mods),
                to: window
            )
        }
    }

    @UIBuilder private func renderWindowMessageModal(machine: ANALabMachine?) -> Void {
        let popupID = "Send Message###ana_win_msg_\(window.id.uuidString)"
        OpenPopupTrigger(popupID, trigger: window.$showSendMessageModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(popupID, flags: modalFlags) { [self] in
            let modalW: Float = 380
            Text("Send a text message to \"\(window.computerName)\":")
            Spacing()
            Text("Title:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 70)
            SetNextItemWidth(modalW - 70)
            InputText("##ana_wmsg_title", text: window.$messageTitleDraft)

            Text("Message:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 70)
            SetNextItemWidth(modalW - 70)
            InputText("##ana_wmsg_body", text: window.$messageBodyDraft)

            Spacing()
            let btnW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - btnW * 2 - 8)
            Button("Cancel", size: ImVec2(btnW, 0)) { [self] in
                window.showSendMessageModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            Button("Send", size: ImVec2(btnW, 0)) { [self] in
                if let m = machine {
                    ana.sendMessage(
                        to: m,
                        title: window.messageTitleDraft,
                        body: window.messageBodyDraft,
                        useHelper: useHelper
                    )
                }
                window.showSendMessageModal = false
                CloseCurrentPopup.now()
            }
            .isDefault(true)
        }
    }

    @UIBuilder private func renderWindowLockModal(machine: ANALabMachine?) -> Void {
        let popupID = "Lock Screen###ana_win_lock_\(window.id.uuidString)"
        OpenPopupTrigger(popupID, trigger: window.$showLockCurtainModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(popupID, flags: modalFlags) { [self] in
            let modalW: Float = 380
            Text("Curtain message for \"\(window.computerName)\":")
            Spacing()
            SetNextItemWidth(modalW)
            InputText("##ana_wlock_msg", text: window.$curtainMessageDraft)
            Spacing()
            let btnW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - btnW * 2 - 8)
            Button("Cancel", size: ImVec2(btnW, 0)) { [self] in
                window.showLockCurtainModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            Button("Lock", size: ImVec2(btnW, 0)) { [self] in
                if let m = machine {
                    ana.setScreenLocked(
                        for: m,
                        locked: true,
                        message: window.curtainMessageDraft,
                        useHelper: useHelper
                    )
                }
                window.showLockCurtainModal = false
                CloseCurrentPopup.now()
            }
            .isDefault(true)
        }
    }
}
