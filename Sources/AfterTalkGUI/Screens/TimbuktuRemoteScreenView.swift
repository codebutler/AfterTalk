// TimbuktuRemoteScreenView.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum live Timbuktu Pro Remote Screen window (Observe & Control)
// and Chooser-hosted Guest / Registered User DES auth and FlashNote modals.
//
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG:
// - Standard beveled Platinum chrome (#DDDDDD), recessed framebuffer well, crisp black
//   Charcoal/Geneva typography, Appearance Manager accent used solely for active focus
//   and Control-mode border ring.

import Foundation
import SwiftImGui
import CImGui
import TimbuktuProtocol
import Utilities

// MARK: - Chooser-Hosted Timbuktu Modals (Auth & FlashNote)

@MainActor
struct TimbuktuActionModals: Screen {
    let appState: AppState

    private var tb: TimbuktuService { appState.timbuktuService }

    @UIBuilder var body: Void {
        renderAuthModal()
        renderFlashNoteModal()
    }

    @UIBuilder private func renderAuthModal() -> Void {
        OpenPopupTrigger("Connect to Timbuktu Host###timbuktu_auth_modal", trigger: tb.$showAuthModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Connect to Timbuktu Host###timbuktu_auth_modal", flags: modalFlags) { [self] in
            let startX = UI.cursorPos.x
            let modalW: Float = 368
            let fieldColX = startX + 74
            let entry = tb.hosts.first(where: { $0.id == tb.authHostID })
            let name = entry?.endpoint.name ?? "Timbuktu Host"

            Image(textureID: SystemIconTextures.shared.monitor32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Connect to \"\(name)\"")
                Caption("Select Guest or Registered User credentials:")
            }
            Spacing()

            let guestBinding = Binding<Int32>(
                get: { tb.authUseGuest ? 0 : 1 },
                set: { tb.authUseGuest = ($0 == 0) }
            )
            RadioButtonInt("Guest", value: guestBinding, buttonValue: 0)
            SameLine(spacing: 16)
            RadioButtonInt("Registered User", value: guestBinding, buttonValue: 1)

            Spacing()
            BeginDisabled(tb.authUseGuest) { [self] in
                Text("Name:").alignTextToFramePadding()
                SameLine(offsetFromStartX: fieldColX)
                SetNextItemWidth(modalW - 74)
                InputText("##tb_auth_user", text: tb.$authUsernameDraft)

                Text("Password:").alignTextToFramePadding()
                SameLine(offsetFromStartX: fieldColX)
                SetNextItemWidth(modalW - 74)
                InputText(
                    "##tb_auth_pass",
                    text: tb.$authPasswordDraft,
                    flags: ImGuiInputTextFlags(ImGuiInputTextFlags_Password.rawValue)
                )
            }

            if !tb.authErrorText.isEmpty {
                Spacing()
                Caption(tb.authErrorText)
            }

            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 84) { [self] in
                        tb.showAuthModal = false
                        CloseCurrentPopup.now()
                    },
                    DialogButton("Connect", minWidth: 84, isDefault: true) { [self] in
                        tb.submitAuthModal()
                        CloseCurrentPopup.now()
                    },
                ],
                width: modalW
            )
        }
    }

    @UIBuilder private func renderFlashNoteModal() -> Void {
        OpenPopupTrigger("Send FlashNote###timbuktu_flashnote_modal", trigger: tb.$showFlashNoteModal)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal("Send FlashNote###timbuktu_flashnote_modal", flags: modalFlags) { [self] in
            let modalW: Float = 380
            let entry = tb.hosts.first(where: { $0.id == tb.flashNoteHostID })
            let name = entry?.endpoint.name ?? "Timbuktu Host"

            Text("Send a FlashNote to \"\(name)\":")
            Spacing()
            if UI.isWindowAppearing {
                SetKeyboardFocusHere()
            }
            SetNextItemWidth(modalW)
            InputTextWithHint("##tb_fn_body", hint: "Message text...", text: tb.$flashNoteDraft)

            if !tb.flashNoteErrorText.isEmpty {
                Spacing()
                TextWrapped(tb.flashNoteErrorText)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            let canSend = !tb.flashNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            DialogButtonBar(
                trailing: [
                    DialogButton("Cancel", minWidth: 84) { [self] in
                        tb.showFlashNoteModal = false
                        CloseCurrentPopup.now()
                    },
                    DialogButton("Send", minWidth: 84, enabled: canSend, isDefault: true) { [self] in
                        if let entry {
                            tb.sendFlashNote(to: entry, message: tb.flashNoteDraft)
                        }
                        tb.flashNoteDraft = ""
                        tb.flashNoteErrorText = ""
                        tb.showFlashNoteModal = false
                        CloseCurrentPopup.now()
                    },
                ],
                width: modalW
            )
        }
    }
}

// MARK: - Dedicated Platinum Timbuktu Remote Screen Window

@MainActor
struct TimbuktuRemoteScreenView: Screen {
    let window: TimbuktuRemoteScreenWindow
    let appState: AppState

    private var tb: TimbuktuService { appState.timbuktuService }

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let displayW: Float = 640
        let displayH: Float = 480
        let outerW: Float = displayW + 4 + 29

        let capturingRemoteKeys = window.isControlMode && !window.showFlashNoteModal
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
            OnWindowFocused { [self] in appState._focusedWindow = .timbuktuRemoteScreen(window) }

            // Toggle Control -> Observe (Cmd+Shift+O), 1× PNG screenshot (Cmd+Shift+S), GIF record (Cmd+Shift+R)
            KeyboardShortcut(ImGuiKey(ImGuiKey_O.rawValue), modifiers: [.command, .shift]) { [self] in
                if window.isControlMode {
                    window.isControlMode = false
                    window.statusText = "Observing"
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_S.rawValue), modifiers: [.command, .shift]) { [self] in
                _ = window.capture.saveScreenshot(computerName: window.computerName)
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_R.rawValue), modifiers: [.command, .shift]) { [self] in
                window.capture.toggleRecording(computerName: window.computerName)
            }

            let entry = tb.hosts.first(where: { $0.id == window.hostID })
            let icons = SystemIconTextures.shared

            // Single-row Classic Mac OS 9 Platinum icon-only toolbar + 2px etched divider
            RemoteControlToolbarBar(
                windowKey: "tb_\(window.id.uuidString)",
                totalWidth: displayW + 4,
                computerName: window.computerName,
                capture: window.capture,
                isControlMode: window.isControlMode,
                canControl: window.canControl,
                disabledControlTooltip: "Control Mode unavailable (Observe-only session)",
                canSendKeys: window.isControlMode,
                onSelectMode: { [self] control in
                    guard !control || window.canControl else { return }
                    window.isControlMode = control
                    window.statusText = control ? "Controlling" : "Observing"
                },
                onSendKeyCombo: { [self] combo in
                    tb.sendSpecialKeyCombo(combo, to: window)
                },
                canPullClipboard: entry != nil && !window.isClipboardBusy,
                canPushClipboard: entry != nil && !window.isClipboardBusy,
                canTypeClipboard: window.isControlMode && !window.isClipboardBusy,
                canAutoSyncClipboard: entry != nil,
                autoSyncClipboard: window.$autoSyncClipboard,
                onPullClipboard: { [self] in
                    if let entry { tb.pullClipboard(from: entry, window: window) }
                },
                onPushClipboard: { [self] in
                    if let entry { tb.pushClipboard(to: entry, window: window) }
                },
                onTypeClipboard: { [self] in
                    tb.typeClipboard(to: window)
                }
            ) { [self] toolsX, toolsY in
                SetCursorPos(ImVec2(toolsX, toolsY))
                RemoteToolbarIconButton(
                    "##tb_fn_btn_\(window.id.uuidString)",
                    icon: icons.remoteFlashNote16,
                    tooltip: "Send FlashNote…"
                ) { [self] in
                    window.flashNoteDraft = ""
                    window.showFlashNoteModal = true
                }
            }
            tb.pollAutoSyncClipboard(for: window)

            // Crisp Beveled Remote Display Viewport
            let screenOrigin = UI.cursorScreenPos
            TapArea("##tb_remote_canvas_\(window.id.uuidString)", size: ImVec2(displayW + 4, displayH + 4), navFocusable: false) { [self] in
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
                    let borderCol: ImU32 = window.isControlMode ? UI.platinumHighlightU32() : UI.platinumRecessedBorderU32
                    dl.pointee.AddRect(
                        ImVec2(rect.minX, rect.minY),
                        ImVec2(rect.maxX, rect.maxY),
                        borderCol,
                        0, 0,
                        window.isControlMode ? 2.0 : 1.0
                    )
                }
            }
            .onHover { [self] hovered in
                handleMouseInput(hovered: hovered, origin: screenOrigin, displayW: displayW, displayH: displayH)
            }

            OnWindowFocused { [self] in
                handleKeyboardInput()
            }

            // Show an inline caption only when a connection error actually occurs (zero footer chrome during normal sessions)
            if !window.connectionErrorText.isEmpty {
                Spacing()
                GenevaScope {
                    Text(window.connectionErrorText)
                        .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
                }
            }

            // Per-window FlashNote modal
            let popupID = "Send FlashNote###tb_win_fn_\(window.id.uuidString)"
            OpenPopupTrigger(popupID, trigger: window.$showFlashNoteModal)
            PopupModal(popupID, flags: ImGuiWindowFlags(ImGuiWindowFlags_NoResize.rawValue | ImGuiWindowFlags_AlwaysAutoResize.rawValue)) { [self] in
                let modalW: Float = 380
                Text("Send a FlashNote to \"\(window.computerName)\":")
                Spacing()
                if UI.isWindowAppearing {
                    SetKeyboardFocusHere()
                }
                SetNextItemWidth(modalW)
                InputTextWithHint("##tb_wfn_body", hint: "Message text...", text: window.$flashNoteDraft)
                DialogButtonBar(
                    trailing: [
                        DialogButton("Cancel", minWidth: 84) { [self] in
                            window.showFlashNoteModal = false
                            CloseCurrentPopup.now()
                        },
                        DialogButton("Send", minWidth: 84, isDefault: true) { [self] in
                            if let entry {
                                window.connectionErrorText = ""
                                tb.sendFlashNote(to: entry, message: window.flashNoteDraft, window: window)
                                window.flashNoteDraft = ""
                            }
                            window.showFlashNoteModal = false
                            CloseCurrentPopup.now()
                        },
                    ],
                    width: modalW
                )
            }
        }
    }

    // MARK: - Remote Input Mapping (Control Mode)

    private func mappedCoords(origin: ImVec2, displayW: Float, displayH: Float) -> (x: Int16, y: Int16) {
        let mouse = UI.mousePos
        let relX = max(0, min(1, (mouse.x - (origin.x + 2)) / max(1, displayW)))
        let relY = max(0, min(1, (mouse.y - (origin.y + 2)) / max(1, displayH)))
        let rx = Int16(clamping: min(max(0, Int(relX * Float(window.screenWidth))), max(0, window.screenWidth - 1)))
        let ry = Int16(clamping: min(max(0, Int(relY * Float(window.screenHeight))), max(0, window.screenHeight - 1)))
        return (rx, ry)
    }

    private func currentModifiers() -> TimbuktuModifiers {
        var flags: TimbuktuModifiers = []
        let held = UI.heldModifiers
        if held.contains(.command) { flags.insert(.command) }
        if held.contains(.shift) { flags.insert(.shift) }
        if held.contains(.alt) { flags.insert(.option) }
        if held.contains(.ctrl) { flags.insert(.control) }
        return flags
    }

    private func handleMouseInput(hovered: Bool, origin: ImVec2, displayW: Float, displayH: Float) {
        // A drag that leaves the view goes on along its edge, and its release is sent wherever it happens.
        guard window.isControlMode, hovered || window.wasLeftMouseDown else { return }
        let coords = mappedCoords(origin: origin, displayW: displayW, displayH: displayH)
        let mods = currentModifiers()
        let isDown = UI.isMouseDown(0)

        if Int(coords.x) != window.lastPointerX || Int(coords.y) != window.lastPointerY {
            window.lastPointerX = Int(coords.x)
            window.lastPointerY = Int(coords.y)
            tb.forwardInput(.mouseMove(x: coords.x, y: coords.y), to: window)
        }
        if isDown && !window.wasLeftMouseDown {
            window.wasLeftMouseDown = true
            tb.forwardInput(.mouseButton(x: coords.x, y: coords.y, down: true, modifiers: mods), to: window)
        } else if !isDown && window.wasLeftMouseDown {
            window.wasLeftMouseDown = false
            tb.forwardInput(.mouseButton(x: coords.x, y: coords.y, down: false, modifiers: mods), to: window)
        }
    }

    private func handleKeyboardInput() {
        guard window.isControlMode else { return }
        guard UI.isWindowFocused(), !UI.isWantTextInput else { return }
        guard !window.showFlashNoteModal else { return }

        let baseMods = currentModifiers()
        let typed = UI.charactersToForward(exceptCommandShift: "ors")
        for scalar in typed.unicodeScalars {
            let (code, charByte, shiftMod) = TimbuktuADBKeyMap.lookup(scalar)
            let mods = baseMods.union(shiftMod)
            tb.forwardInput(.key(adbKeyCode: code, character: charByte, isKeyUp: false, modifiers: mods), to: window)
            tb.forwardInput(.key(adbKeyCode: code, character: charByte, isKeyUp: true, modifiers: mods), to: window)
        }

        let specialKeys: [(ImGuiKey, UInt8, UInt8)] = [
            (ImGuiKey_Enter, 0x24, 0x0D),
            (ImGuiKey_Backspace, 0x33, 0x08),
            (ImGuiKey_Tab, 0x30, 0x09),
            (ImGuiKey_Escape, 0x35, 0x1B),
            (ImGuiKey_LeftArrow, 0x7B, 0x1C),
            (ImGuiKey_RightArrow, 0x7C, 0x1D),
            (ImGuiKey_DownArrow, 0x7D, 0x1F),
            (ImGuiKey_UpArrow, 0x7E, 0x1E),
        ]
        for (imKey, adbCode, macChar) in specialKeys where UI.isKeyPressed(imKey, repeat: true) {
            tb.forwardInput(.key(adbKeyCode: adbCode, character: macChar, isKeyUp: false, modifiers: baseMods), to: window)
            tb.forwardInput(.key(adbKeyCode: adbCode, character: macChar, isKeyUp: true, modifiers: baseMods), to: window)
        }
    }
}
