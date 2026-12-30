// ANACopyItemsDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum "Copy Items" modal dialog matching authentic Apple Network
// Assistant 4.0 (`DLOG 5800` / `DITL 5800` / `MENU 2900` in `Network_Assistant.pef`).
// Shared by both Chooser -> Remote Control (`ANAActionModals`) and the live
// `ANARemoteScreenView` toolbar.
//
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG and never calls
// `ImGui.` directly.

import Foundation
import SwiftImGui
import CImGui
import AppleNetworkAssistant

/// Reusable Classic Mac OS 9 Platinum Copy Items modal dialog.
@MainActor
struct ANACopyItemsModal: Screen {
    let appState: AppState
    let popupID: String
    let trigger: Binding<Bool>
    let targetMachine: ANALabMachine?

    private var ana: ANAService { appState.anaService }

    private func useHelper(for machine: ANALabMachine?) -> Bool {
        guard let iface = machine?.endpoint.interface, !iface.isEmpty, iface != "udp" else {
            return false
        }
        return appState.shouldUseHelper(forInterface: iface)
    }

    @UIBuilder var body: Void {
        OpenPopupTrigger(popupID, trigger: trigger)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(popupID, flags: modalFlags, onDismiss: { ana.discardStagedCopyItem() }) { [self] in
            let modalW: Float = 468
            let resolvedMachine = targetMachine
                ?? ana.machines.first(where: { $0.id == ana.copyItemsTargetMachineID })
                ?? ana.selectedMachine
            let targetName = resolvedMachine?.endpoint.name ?? "Selected Computer"

            // Classic Mac OS 9 dialog header with 32x32 folder icon + Charcoal/Geneva text
            Image(textureID: SystemIconTextures.shared.folder32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                Text("Copy Items to \"\(targetName)\"")
                Caption("Preserves Classic Mac Data & Resource forks and FinderInfo (works without File Sharing).")
            }

            Spacing()

            // Shared label column relative to PlatinumGroupBox's inner origin (windowPadX + 10)
            // so Local Path input, Choose File... button, Place items in combo, and radio buttons
            // align to the exact pixel across both group boxes.
            let relLabelCol = ceil(max(
                max(UI.calcTextSize("Local Path:").x, UI.calcTextSize("Place items in:").x),
                max(UI.calcTextSize("HFS Path:").x, UI.calcTextSize("If item exists:").x)
            )) + 10
            let fieldW = max(180, (modalW - 20) - relLabelCol)

            // Source item group box
            PlatinumGroupBox("Item to Copy", width: modalW) { [self] in
                let groupOriginX = UI.cursorPos.x
                Text("Local Path:").alignTextToFramePadding()
                SameLine(offsetFromStartX: relLabelCol)
                if UI.isWindowAppearing {
                    SetKeyboardFocusHere()
                }
                SetNextItemWidth(fieldW)
                InputTextWithHint(
                    "##ana_copy_local_path",
                    hint: "/path/to/App.bin, .hqx, file, or folder",
                    text: ana.$copyItemsSourcePathDraft
                )

                SetCursorPosX(groupOriginX + relLabelCol)
                Button("Choose File...", size: ImVec2(114, 0)) { [self] in
                    let ana = self.ana
                    PlatformBridge.chooseOpenURLsAsync(
                        title: "Choose File to Copy",
                        prompt: "Choose",
                        canChooseFiles: true,
                        canChooseDirectories: false,
                        allowsMultipleSelection: false
                    ) { urls in
                        if let first = urls.first {
                            ana.copyItemsSourcePathDraft = first.path
                        }
                    }
                }
                SameLine(spacing: 8)
                Button("Choose Folder...", size: ImVec2(124, 0)) { [self] in
                    let ana = self.ana
                    PlatformBridge.chooseOpenURLsAsync(
                        title: "Choose Folder to Copy",
                        prompt: "Choose",
                        canChooseFiles: false,
                        canChooseDirectories: true,
                        allowsMultipleSelection: false
                    ) { urls in
                        if let first = urls.first {
                            ana.copyItemsSourcePathDraft = first.path
                        }
                    }
                }

                Spacing()
                Checkbox(
                    "Unwrap MacBinary (.bin) and BinHex (.hqx) archives",
                    value: ana.$copyItemsUnwrapArchives
                )
            }

            Spacing()

            // Destination & Conflict policy group box (authentic ANA 4.0 MENU 2900 + DITL 5800)
            PlatinumGroupBox("Destination & Options", width: modalW) { [self] in
                Text("Place items in:").alignTextToFramePadding()
                SameLine(offsetFromStartX: relLabelCol)
                SetNextItemWidth(fieldW)
                Combo(
                    "##ana_copy_dest_combo",
                    currentItem: ana.$copyItemsDestIndex,
                    items: ANACopyDestinationChoice.labels,
                    heightInItems: 8
                )

                let destChoice = ANACopyDestinationChoice(rawValue: ana.copyItemsDestIndex) ?? .desktopFolder
                if destChoice == .customPath {
                    Text("HFS Path:").alignTextToFramePadding()
                    SameLine(offsetFromStartX: relLabelCol)
                    SetNextItemWidth(fieldW)
                    InputTextWithHint(
                        "##ana_copy_custom_hfs",
                        hint: "Macintosh HD:Applications",
                        text: ana.$copyItemsCustomPathDraft
                    )
                }

                Spacing()
                Text("If item exists:").alignTextToFramePadding()
                SameLine(offsetFromStartX: relLabelCol)
                RadioButtonInt("Cancel copy", value: ana.$copyItemsConflictMode, buttonValue: 0)
                SameLine(spacing: 14)
                RadioButtonInt("Replace existing item", value: ana.$copyItemsConflictMode, buttonValue: 1)
            }

            Spacing()

            // Authentic ANA 4.0 DITL 5800 button bar: Cancel, Copy and Open, Copy (default)
            let canSubmit = !ana.copyItemsSourcePathDraft
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty && resolvedMachine != nil
            let destChoice = ANACopyDestinationChoice(rawValue: ana.copyItemsDestIndex) ?? .desktopFolder
            let customPathInvalid = (destChoice == .customPath) && ana.copyItemsCustomPathDraft
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
            let enabled = canSubmit && !customPathInvalid

            let cancelW: Float = 84
            let copyOpenW: Float = 124
            let copyW: Float = 84
            let totalBtnsW = cancelW + copyOpenW + copyW + 16
            SetCursorPosX(PlatinumForm.windowPadX + modalW - totalBtnsW)

            Button("Cancel", size: ImVec2(cancelW, 0)) { [self] in
                ana.discardStagedCopyItem()
                trigger.value = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            BeginDisabled(!enabled) { [self] in
                Button("Copy and Open", size: ImVec2(copyOpenW, 0)) { [self] in
                    performCopy(machine: resolvedMachine, copyAndOpen: true)
                }
                SameLine(spacing: 8)
                Button("Copy", size: ImVec2(copyW, 0)) { [self] in
                    performCopy(machine: resolvedMachine, copyAndOpen: false)
                }
                .isDefault(true)
            }
        }
    }

    private func performCopy(machine: ANALabMachine?, copyAndOpen: Bool) {
        guard let machine else { return }
        let choice = ANACopyDestinationChoice(rawValue: ana.copyItemsDestIndex) ?? .desktopFolder
        let dest = choice.destination(customPath: ana.copyItemsCustomPathDraft)
        let policy: ANACopyConflictPolicy = (ana.copyItemsConflictMode == 1) ? .replace : .cancel
        ana.copyItems(
            localPath: ana.copyItemsSourcePathDraft,
            destination: dest,
            conflictPolicy: policy,
            copyAndOpen: copyAndOpen,
            unwrapArchives: ana.copyItemsUnwrapArchives,
            on: machine,
            useHelper: useHelper(for: machine)
        )
        trigger.value = false
        CloseCurrentPopup.now()
    }
}
