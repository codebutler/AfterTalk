// NetworkAssistantScreen.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum Apple Network Assistant (ANA) action modals (hosted inside
// Chooser when Network Assistant is selected) and the dedicated live Remote Screen
// Observe/Control window (`ANARemoteScreenView`).
//
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG:
// - Standard beveled Platinum chrome (#DDDDDD), white recessed list wells (#FFFFFF),
//   crisp black Charcoal/Geneva text, and classic Mac icons.
// - Dedicated Remote Screen window (`ANARemoteScreenView`) for Observe & Control mode,
//   rendering live RGBA8888 framebuffers across macOS (Metal) and Linux (SDL3 + OpenGL3)
//   with interactive mouse & Classic Mac ADB keyboard forwarding.

import Foundation
import SwiftImGui
import CImGui
import AfterTalkClient
import AppleTalkCore
import AppleNetworkAssistant
import Utilities

// MARK: - Shared Inventory Report Body

@MainActor
struct ANAInventoryReportBody: Screen {
    let report: ANAInventoryReport
    let modalWidth: Float

    @UIBuilder var body: Void {
        Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            Text(report.computerName)
            Caption("\(report.osVersion) · \(report.networkAssistantVersion)")
        }

        Spacing()
        PlatinumGroupBox("Hardware & Network", width: modalWidth) {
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
        PlatinumGroupBox("Software & Session", width: modalWidth) {
            GenevaScope {
                let labelX: Float = 112
                PlatinumKeyValueRow(label: "Screen Lock:", value: report.isScreenLocked ? "Locked (\(report.curtainMessage))" : "Unlocked", labelRightX: labelX)
                PlatinumKeyValueRow(label: "Frontmost App:", value: report.frontmostApplication, labelRightX: labelX)
                PlatinumKeyValueRow(label: "Running Apps:", value: report.runningApplications.joined(separator: ", "), labelRightX: labelX)
                PlatinumKeyValueRow(label: "Volumes:", value: report.mountedVolumes.joined(separator: ", "), labelRightX: labelX)
            }
        }
    }
}

// MARK: - Shared Classic Mac OS 9 Network Assistant Modals (Hosted Inside Chooser)

@MainActor
struct ANAActionModals: Screen {
    let appState: AppState

    private var ana: ANAService { appState.anaService }

    private func useHelper(for machine: ANALabMachine?) -> Bool {
        guard let iface = machine?.endpoint.interface, !iface.isEmpty, iface != "udp" else {
            return false
        }
        return appState.shouldUseHelper(forInterface: iface)
    }

    @UIBuilder var body: Void {
        renderConnectIPModal()
        renderPasswordModal()
        renderSendMessageModal()
        renderLockModal()
        renderInventoryModal()
        renderLaunchAppModal()
        ANACopyItemsModal(
            appState: appState,
            popupID: "Copy Items###ana_copy_items_modal",
            trigger: ana.$showCopyItemsModal,
            targetMachine: nil
        )
        ANAQuitAppsModal(
            appState: appState,
            popupID: "Quit Applications###ana_quit_apps_modal",
            trigger: ana.$showQuitAppsModal,
            targetMachine: nil
        )
        renderPowerConfirmModal()
        ANAShareScreenModal(appState: appState)
    }

    @UIBuilder private func renderConnectIPModal() -> Void {
        OpenPopupTrigger("Add Computer by IP###ana_connect_ip_modal", trigger: ana.$showConnectIPModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Add Computer by IP###ana_connect_ip_modal", flags: modalFlags) { [self] in
            let modalW: Float = 436
            let protocolBinding = Binding<Int32>(
                get: { ana.connectIPProtocol },
                set: { newValue in
                    guard ana.connectIPProtocol != newValue else { return }
                    ana.connectIPProtocol = newValue
                    let trimmedPort = ana.connectIPPortDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isDefaultPort = trimmedPort.isEmpty || trimmedPort == "3283" || trimmedPort == "3031" || trimmedPort == "407"
                    if isDefaultPort {
                        switch newValue {
                        case 1: ana.connectIPPortDraft = "3031"
                        case 2: ana.connectIPPortDraft = "407"
                        default: ana.connectIPPortDraft = "3283"
                        }
                    }
                }
            )
            let isEPPC = (ana.connectIPProtocol == 1)
            let isTimbuktu = (ana.connectIPProtocol == 2)

            Text("Add a Classic Mac workstation by IP address or hostname:")
            Spacing()

            Text("Protocol:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 76)
            RadioButtonInt("ANA / ARD", value: protocolBinding, buttonValue: 0)
            SameLine(spacing: 10)
            RadioButtonInt("Timbuktu", value: protocolBinding, buttonValue: 2)
            SameLine(spacing: 10)
            RadioButtonInt("Program Linking", value: protocolBinding, buttonValue: 1)

            Text("Address:").alignTextToFramePadding()
            SameLine(offsetFromStartX: 76)
            if UI.isWindowAppearing {
                SetKeyboardFocusHere()
            }
            SetNextItemWidth(modalW - 76)
            InputTextWithHint(
                "##ana_ip_host",
                hint: isEPPC ? "192.168.1.50 or eppc://192.168.1.50" : (isTimbuktu ? "192.168.1.50 or timbuktu://192.168.1.50" : "192.168.1.50"),
                text: ana.$connectIPHostDraft
            )

            Text(isEPPC ? "TCP Port:" : "UDP Port:").alignTextToFramePadding()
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
                    let selProto: RemoteControlProtocol = isEPPC ? .programLinking : (isTimbuktu ? .timbuktu : .anaARD)
                    let parsed = RemoteControlHost.parseAddressInput(
                        ana.connectIPHostDraft,
                        portText: ana.connectIPPortDraft,
                        selectedProtocol: selProto
                    )
                    if !parsed.host.isEmpty {
                        if let reason = PlatformBridge.validateTCPUDPAddress(parsed.host) {
                            appState.showError(title: "The connection could not be made.", message: reason)
                        } else {
                            switch parsed.resolvedProtocol {
                            case .anaARD:
                                ana.addUDPWorkstation(host: parsed.host, portString: "\(parsed.port)")
                            case .timbuktu:
                                appState.addRemoteControlTimbuktuHost(host: parsed.host, port: parsed.port)
                            case .programLinking:
                                appState.addRemoteControlEPPCHost(host: parsed.host, port: parsed.port)
                            }
                        }
                    }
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
            if UI.isWindowAppearing {
                SetKeyboardFocusHere()
            }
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
                ana.submitPasswordPrompt { [self] iface in
                    guard !iface.isEmpty, iface != "udp" else { return false }
                    return appState.shouldUseHelper(forInterface: iface)
                }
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
                            useHelper: useHelper(for: m)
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
                        useHelper: useHelper(for: m)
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
                ANAInventoryReportBody(report: report, modalWidth: modalW)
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
                    ana.openApplication(ana.launchAppDraft, on: m, useHelper: useHelper(for: m))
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
                    ana.performPowerAction(ana.pendingPowerAction, on: m, useHelper: useHelper(for: m))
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

    private func useHelper(for machine: ANALabMachine?) -> Bool {
        guard let iface = machine?.endpoint.interface, !iface.isEmpty, iface != "udp" else {
            return false
        }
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

        let hasRemoteModal = window.showSendMessageModal
            || window.showLockCurtainModal
            || window.showInventoryModal
            || window.showCopyItemsModal
            || window.showQuitAppsModal
            || ana.shareScreen.showModal
        let capturingRemoteKeys = window.isControlMode && !window.isScreenLocked && !hasRemoteModal
        // Disable ImGui keyboard nav only while actively forwarding keystrokes to the remote Classic Mac
        // so Tab, Space, Return, Escape, Cmd+., and Arrow keys are never stolen from the remote session.
        let effectiveFlags = capturingRemoteKeys
            ? (windowFlags | ImGuiWindowFlags(ImGuiWindowFlags_NoNavInputs.rawValue))
            : windowFlags

        Window("\(window.windowTitle)\(window.windowID)",
               open: window.$isOpen,
               size: ImVec2(outerW, 0),
               sizeCondition: .always,
               flags: effectiveFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .anaRemoteScreen(window) }

            // Keyboard-accessible toggle out of Control Mode back to Observe Mode (Cmd+Shift+O)
            KeyboardShortcut(ImGuiKey(ImGuiKey_O.rawValue), modifiers: [.command, .shift]) { [self] in
                if window.isControlMode {
                    window.isControlMode = false
                    if !window.isScreenLocked {
                        window.statusText = "Observing"
                    }
                }
            }
            // 1× native PNG screenshot (Cmd+Shift+S) and live GIF recording toggle (Cmd+Shift+R)
            KeyboardShortcut(ImGuiKey(ImGuiKey_S.rawValue), modifiers: [.command, .shift]) { [self] in
                _ = window.capture.saveScreenshot(computerName: window.computerName)
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_R.rawValue), modifiers: [.command, .shift]) { [self] in
                window.capture.toggleRecording(computerName: window.computerName)
            }

            let machine = ana.machines.first(where: { $0.id == window.machineID })

            // Top Classic Platinum Control Strip (Observe vs Control + Curtain + Copy + Quit + Chat + Message + Info)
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
            SameLine(spacing: 8)
            RadioButtonInt("Control", value: modeBinding, buttonValue: 1)

            SameLine(spacing: 12)
            Button(window.isScreenLocked ? "Unlock" : "Lock...", size: ImVec2(72, 0)) { [self] in
                guard let m = machine else { return }
                if window.isScreenLocked {
                    ana.setScreenLocked(for: m, locked: false, message: "", useHelper: useHelper(for: m))
                } else {
                    window.curtainMessageDraft = window.curtainMessage
                    window.showLockCurtainModal = true
                }
            }
            SameLine(spacing: 6)
            Button("Copy...", size: ImVec2(66, 0)) { [self] in
                if let m = machine {
                    ana.copyItemsTargetMachineID = m.id
                }
                window.showCopyItemsModal = true
            }
            SameLine(spacing: 6)
            let actionsPopupID = "##ana_win_actions_\(window.id.uuidString)"
            Button("Actions...", size: ImVec2(84, 0)) {
                OpenPopup.now(actionsPopupID)
            }
            Popup(actionsPopupID) { [self] in
                MenuItem("Share Screen...") { [self] in
                    if let m = machine {
                        ana.openShareScreenDialog(for: m)
                    }
                }
                Separator()
                MenuItem("Copy Items...") { [self] in
                    if let m = machine {
                        ana.copyItemsTargetMachineID = m.id
                    }
                    window.showCopyItemsModal = true
                }
                MenuItem("Quit Applications...") { [self] in
                    if let m = machine {
                        ana.quitAppsTargetMachineID = m.id
                    }
                    window.showQuitAppsModal = true
                }
                Separator()
                MenuItem("Send Message...") { [self] in
                    window.messageTitleDraft = "Message from Administrator"
                    window.messageBodyDraft = ""
                    window.showSendMessageModal = true
                }
                MenuItem("Text Chat...") { [self] in
                    if let m = machine {
                        ana.openTextChat(for: m, useHelper: useHelper(for: m))
                    }
                }
                MenuItem("Audio Announce / Talk...") { [self] in
                    if let m = machine {
                        ana.audioController.open(for: m)
                    }
                }
                Separator()
                MenuItem("Computer Info...") { [self] in
                    if let m = machine {
                        ana.requestInventory(for: m, useHelper: useHelper(for: m), targetWindow: window)
                    }
                }
                Separator()
                let hasPPC = appState.matchingPPCHost(forComputerName: window.computerName) != nil
                MenuItem("Pull Clipboard", enabled: hasPPC && !window.isClipboardBusy) { [self] in
                    appState.pullClipboard(from: .anaKeystrokes(window: window))
                }
                MenuItem("Push Clipboard", enabled: hasPPC && !window.isClipboardBusy) { [self] in
                    appState.pushClipboard(to: .anaKeystrokes(window: window))
                }
                MenuItem("Type Clipboard as Keystrokes", enabled: window.isControlMode && !window.isScreenLocked && !window.isClipboardBusy) { [self] in
                    ana.typeClipboard(to: window)
                }
            }
            SameLine(spacing: 6)
            Button("Refresh", size: ImVec2(68, 0)) { [self] in
                ana.requestFullFrameRefresh(for: window)
            }
            SameLine(spacing: 6)
            Button("Disconnect", size: ImVec2(86, 0)) { [self] in
                ana.disconnectRemoteWindow(window)
            }

            // Compact Platinum Clipboard + Capture & Keys Strip
            Spacing()
            let row2Y = UI.cursorPos.y
            let ppcHost = appState.matchingPPCHost(forComputerName: window.computerName)
            Text("Clipboard:").alignTextToFramePadding()
            SameLine(spacing: 6)
            BeginDisabled(ppcHost == nil || window.isClipboardBusy) { [self] in
                Button("Pull", size: ImVec2(48, 0)) { [self] in
                    appState.pullClipboard(from: .anaKeystrokes(window: window))
                }
                SameLine(spacing: 6)
                Button("Push", size: ImVec2(48, 0)) { [self] in
                    appState.pushClipboard(to: .anaKeystrokes(window: window))
                }
            }
            SameLine(spacing: 6)
            BeginDisabled(!window.isControlMode || window.isScreenLocked || window.isClipboardBusy) { [self] in
                Button("Type", size: ImVec2(48, 0)) { [self] in
                    ana.typeClipboard(to: window)
                }
            }
            SameLine(spacing: 8)
            BeginDisabled(ppcHost == nil) { [self] in
                Checkbox("Auto-Sync", value: window.$autoSyncClipboard)
            }

            let captureStripW = RemoteCaptureAndKeysStrip.totalWidth(capture: window.capture)
            SameLine(offsetFromStartX: PlatinumForm.windowPadX + displayW + 4 - captureStripW)
            SetCursorPosY(row2Y)
            RemoteCaptureAndKeysStrip(
                windowKey: "ana_\(window.id.uuidString)",
                computerName: window.computerName,
                capture: window.capture,
                canSendKeys: window.isControlMode && !window.isScreenLocked,
                onSendKeyCombo: { [self] combo in
                    ana.sendSpecialKeyCombo(combo, to: window)
                }
            )
            appState.pollANAAutoSyncClipboard(for: window)

            Spacing()

            // Crisp Beveled Remote Display Viewport
            let screenOrigin = UI.cursorScreenPos
            TapArea("##ana_remote_canvas_\(window.id.uuidString)", size: ImVec2(displayW + 4, displayH + 4), navFocusable: false) { [self] in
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
                        : UI.platinumRecessedBorderU32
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
                let baseLabel = window.isScreenLocked
                    ? "Screen Curtain Active — \"\(window.curtainMessage)\""
                    : (window.isControlMode
                        ? "Control Mode — \(window.computerName)"
                        : "Observe Mode — \(window.computerName) (read-only)")
                let detailHint = !window.capture.statusText.isEmpty
                    ? window.capture.statusText
                    : window.clipboardStatusText
                let modeLabel = detailHint.isEmpty ? baseLabel : "\(baseLabel) · \(detailHint)"
                Text(modeLabel)
                let statsText = "\(window.screenWidth)×\(window.screenHeight) · \(window.addressString) · Frame #\(max(1, window.frameCount))"
                let statsW = UI.calcTextSize(statsText).x
                SameLine(offsetFromStartX: PlatinumForm.windowPadX + displayW + 4 - statsW)
                Text(statsText)
            }

            // Per-window Send Message, Lock Curtain, Copy Items, Quit Apps, Computer Info, and Share Screen modals
            renderWindowMessageModal(machine: machine)
            renderWindowLockModal(machine: machine)
            ANACopyItemsModal(
                appState: appState,
                popupID: "Copy Items###ana_win_copy_\(window.id.uuidString)",
                trigger: window.$showCopyItemsModal,
                targetMachine: machine
            )
            ANAQuitAppsModal(
                appState: appState,
                popupID: "Quit Applications###ana_win_quit_\(window.id.uuidString)",
                trigger: window.$showQuitAppsModal,
                targetMachine: machine
            )
            renderWindowInventoryModal()
            if !appState.showMainWindow {
                ANAShareScreenModal(appState: appState)
            }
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
        guard !window.showSendMessageModal,
              !window.showLockCurtainModal,
              !window.showInventoryModal,
              !window.showCopyItemsModal,
              !window.showQuitAppsModal,
              !ana.shareScreen.showModal else { return }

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
                        useHelper: useHelper(for: m)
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
                        useHelper: useHelper(for: m)
                    )
                }
                window.showLockCurtainModal = false
                CloseCurrentPopup.now()
            }
            .isDefault(true)
        }
    }

    @UIBuilder private func renderWindowInventoryModal() -> Void {
        let popupID = "Computer Info###ana_win_inv_\(window.id.uuidString)"
        OpenPopupTrigger(popupID, trigger: window.$showInventoryModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(popupID, flags: modalFlags) { [self] in
            let modalW: Float = 440
            if let report = ana.inventoryModalReport {
                ANAInventoryReportBody(report: report, modalWidth: modalW)
            } else {
                TextDisabled("No inventory report available.")
            }

            Spacing()
            let doneW: Float = 80
            SetCursorPosX(PlatinumForm.windowPadX + modalW - doneW)
            Button("OK", size: ImVec2(doneW, 0)) { [self] in
                window.showInventoryModal = false
                CloseCurrentPopup.now()
            }
            .isDefault(true)
        }
    }
}
