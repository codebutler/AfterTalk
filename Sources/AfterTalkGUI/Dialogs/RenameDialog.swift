// RenameDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui
import AFPProtocol
import Foundation

@MainActor
struct RenameDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        OpenPopupTrigger("Rename", trigger: session.$showRenameDialog) { [self] in
            session.renameName = session.selectedItem?.name ?? ""
            session.operationError = ""
            session.shouldCloseActiveModal = false
        }
        PopupModal("Rename",
                   size: ImVec2(310, 0),
                   sizeCondition: .always,
                   flags: Int32(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )) { [self] in
            if session.shouldCloseActiveModal {
                let _ = { session.shouldCloseActiveModal = false }()
                CloseCurrentPopup()
            }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInPopup: true, allowInTextInput: true) { [self] in
                session.operationError = ""
                CloseCurrentPopup.now()
            }

            let trimmed = session.renameName.trimmingCharacters(in: .whitespaces)
            let canSubmit = !session.isOperationRunning && !trimmed.isEmpty

            Text("New name:")
            if UI.isWindowAppearing {
                SetKeyboardFocusHere()
            }
            SetNextItemWidth(-1)
            InputText("##rename_input", text: session.$renameName)
                .onSubmit { [self] in
                    if canSubmit, let item = session.selectedItem {
                        session.renameItem(item, to: session.renameName)
                    }
                }

            if !session.operationError.isEmpty {
                Spacing()
                TextWrapped(session.operationError)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            Spacing()
            Separator()
            Spacing()
            ContentRegion { avail in SetCursorPosX(max(8, avail.x - 188)) }

            Button("Cancel", size: ImVec2(82, 0)) { [self] in
                session.operationError = ""
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 12)
            BeginDisabled(!canSubmit) {
                Button(session.isOperationRunning ? "Renaming..." : "OK", size: ImVec2(88, 0)) { [self] in
                    if let item = session.selectedItem {
                        session.renameItem(item, to: session.renameName)
                    }
                }
                .isDefault(canSubmit)
            }
            Spacing()
        }
    }
}
