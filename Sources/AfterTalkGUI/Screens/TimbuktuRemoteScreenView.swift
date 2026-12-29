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
            let modalW: Float = 368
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
                SameLine(offsetFromStartX: 82)
                SetNextItemWidth(modalW - 82)
                InputText("##tb_auth_user", text: tb.$authUsernameDraft)

                Text("Password:").alignTextToFramePadding()
                SameLine(offsetFromStartX: 82)
                SetNextItemWidth(modalW - 82)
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

            Spacing()
            let btnW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - btnW * 2 - 8)
            Button("Cancel", size: ImVec2(btnW, 0)) { [self] in
                tb.showAuthModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            Button("Connect", size: ImVec2(btnW, 0)) { [self] in
                tb.submitAuthModal()
                CloseCurrentPopup.now()
            }
            .isDefault(true)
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

            Spacing()
            let btnW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - btnW * 2 - 8)
            Button("Cancel", size: ImVec2(btnW, 0)) { [self] in
                tb.showFlashNoteModal = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            BeginDisabled(tb.flashNoteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) { [self] in
                Button("Send", size: ImVec2(btnW, 0)) { [self] in
                    if let entry {
                        tb.sendFlashNote(to: entry, message: tb.flashNoteDraft)
                    }
                    tb.flashNoteDraft = ""
                    tb.showFlashNoteModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            }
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

            // 1× native PNG screenshot (Cmd+Shift+S) and live GIF recording toggle (Cmd+Shift+R)
            KeyboardShortcut(ImGuiKey(ImGuiKey_S.rawValue), modifiers: [.command, .shift]) { [self] in
                _ = window.capture.saveScreenshot(computerName: window.computerName)
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_R.rawValue), modifiers: [.command, .shift]) { [self] in
                window.capture.toggleRecording(computerName: window.computerName)
            }

            let entry = tb.hosts.first(where: { $0.id == window.hostID })

            // Top Classic Platinum Control Strip (Observe vs Control + FlashNote + Disconnect)
            let modeLabel = window.isControlMode ? "Control Mode (Timbuktu)" : "Observe Mode (Timbuktu)"
            let rowOrigin = UI.cursorPos
            let frameH = UI.frameHeight
            let iconSize: Float = 16
            let iconOffsetY = max(0, ((frameH - iconSize) * 0.5).rounded())
            SetCursorPosY(rowOrigin.y + iconOffsetY)
            Image(textureID: SystemIconTextures.shared.monitor16, size: ImVec2(iconSize, iconSize))
            SameLine(spacing: 6)
            SetCursorPosY(rowOrigin.y)
            Text(modeLabel).alignTextToFramePadding()

            let rightBtnsW: Float = 96 + 8 + 86
            SameLine(offsetFromStartX: PlatinumForm.windowPadX + displayW + 4 - rightBtnsW)
            SetCursorPosY(rowOrigin.y)
            Button("FlashNote...", size: ImVec2(96, 0)) { [self] in
                window.flashNoteDraft = ""
                window.showFlashNoteModal = true
            }
            SameLine(spacing: 8)
            SetCursorPosY(rowOrigin.y)
            Button("Disconnect", size: ImVec2(86, 0)) { [self] in
                tb.disconnectRemoteWindow(window)
            }

            // Compact Platinum Clipboard + Capture & Keys Strip (matches ANARemoteScreenView)
            Spacing()
            let row2Y = UI.cursorPos.y
            Text("Clipboard:").alignTextToFramePadding()
            SameLine(spacing: 6)
            BeginDisabled(entry == nil || window.isClipboardBusy) { [self] in
                Button("Pull", size: ImVec2(48, 0)) { [self] in
                    if let entry {
                        tb.pullClipboard(from: entry, window: window)
                    }
                }
                SameLine(spacing: 6)
                Button("Push", size: ImVec2(48, 0)) { [self] in
                    if let entry {
                        tb.pushClipboard(to: entry, window: window)
                    }
                }
            }
            SameLine(spacing: 6)
            BeginDisabled(!window.isControlMode || window.isClipboardBusy) { [self] in
                Button("Type", size: ImVec2(48, 0)) { [self] in
                    tb.typeClipboard(to: window)
                }
            }
            SameLine(spacing: 8)
            Checkbox("Auto-Sync", value: window.$autoSyncClipboard)

            let captureStripW = RemoteCaptureAndKeysStrip.totalWidth(capture: window.capture)
            SameLine(offsetFromStartX: PlatinumForm.windowPadX + displayW + 4 - captureStripW)
            SetCursorPosY(row2Y)
            RemoteCaptureAndKeysStrip(
                windowKey: "tb_\(window.id.uuidString)",
                computerName: window.computerName,
                capture: window.capture,
                canSendKeys: window.isControlMode,
                onSendKeyCombo: { [self] combo in
                    tb.sendSpecialKeyCombo(combo, to: window)
                }
            )
            tb.pollAutoSyncClipboard(for: window)

            Spacing()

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
            .onDoubleTap { [self] in
                let coords = mappedCoords(origin: screenOrigin, displayW: displayW, displayH: displayH)
                tb.forwardDoubleClick(x: coords.x, y: coords.y, modifiers: currentModifiers(), to: window)
            }

            OnWindowFocused { [self] in
                handleKeyboardInput()
            }

            Spacing()

            // Classic Platinum Footer Status Line
            GenevaScope {
                let detailHint = !window.capture.statusText.isEmpty
                    ? window.capture.statusText
                    : window.clipboardStatusText
                let leftText = detailHint.isEmpty ? window.statusText : "\(window.statusText) · \(detailHint)"
                Text(leftText)
                let statsText = "\(window.screenWidth)×\(window.screenHeight) (\(window.pixelDepth)-bit) · \(window.addressString) · Frame #\(max(1, window.frameCount))"
                let statsW = UI.calcTextSize(statsText).x
                SameLine(offsetFromStartX: PlatinumForm.windowPadX + displayW + 4 - statsW)
                Text(statsText)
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
                Spacing()
                let btnW: Float = 84
                SetCursorPosX(PlatinumForm.windowPadX + modalW - btnW * 2 - 8)
                Button("Cancel", size: ImVec2(btnW, 0)) { [self] in
                    window.showFlashNoteModal = false
                    CloseCurrentPopup.now()
                }
                SameLine(spacing: 8)
                Button("Send", size: ImVec2(btnW, 0)) { [self] in
                    if let entry {
                        tb.sendFlashNote(to: entry, message: window.flashNoteDraft)
                    }
                    window.showFlashNoteModal = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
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
        let io = UI.io.pointee
        if io.KeySuper { flags.insert(.command) }
        if io.KeyShift { flags.insert(.shift) }
        if io.KeyAlt { flags.insert(.option) }
        if io.KeyCtrl { flags.insert(.control) }
        return flags
    }

    private func handleMouseInput(hovered: Bool, origin: ImVec2, displayW: Float, displayH: Float) {
        guard window.isControlMode, hovered else { return }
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
        let typed = UI.typedCharacters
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
            (ImGuiKey_DownArrow, 0x7D, 0x1E),
            (ImGuiKey_UpArrow, 0x7E, 0x1F),
        ]
        for (imKey, adbCode, macChar) in specialKeys where UI.isKeyPressed(imKey, repeat: true) {
            tb.forwardInput(.key(adbKeyCode: adbCode, character: macChar, isKeyUp: false, modifiers: baseMods), to: window)
            tb.forwardInput(.key(adbKeyCode: adbCode, character: macChar, isKeyUp: true, modifiers: baseMods), to: window)
        }
    }
}
