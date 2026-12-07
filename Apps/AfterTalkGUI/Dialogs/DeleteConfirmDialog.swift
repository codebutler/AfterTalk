// DeleteConfirmDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui

@MainActor
struct DeleteConfirmDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        OpenPopupTrigger("Delete", trigger: session.$showDeleteDialog) { [self] in
            session.operationError = ""
            session.shouldCloseActiveModal = false
        }
        SetNextWindowSize(ImVec2(330, 0))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        PopupModal("Delete", flags: Int32(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )) { [self] in
            if session.shouldCloseActiveModal {
                let _ = { session.shouldCloseActiveModal = false }()
                CloseCurrentPopup()
            }

            let targets = session.selectedItems

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInPopup: true, allowInTextInput: true) { [self] in
                session.operationError = ""
                CloseCurrentPopup.now()
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), allowInPopup: true) { [self] in
                if !session.isOperationRunning && !targets.isEmpty {
                    session.deleteItems(targets)
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), allowInPopup: true) { [self] in
                if !session.isOperationRunning && !targets.isEmpty {
                    session.deleteItems(targets)
                }
            }

            if targets.count > 1 {
                TextWrapped("Are you sure you want to permanently delete \(targets.count) selected items?")
            } else if let item = targets.first {
                let kind = item.isDirectory ? "folder" : "file"
                if item.isDirectory {
                    TextWrapped("Are you sure you want to permanently delete the \(kind) \"\(item.name)\" and all of its contents?")
                } else {
                    TextWrapped("Are you sure you want to permanently delete the \(kind) \"\(item.name)\"?")
                }
            }

            if !session.operationError.isEmpty {
                Spacing()
                TextWrapped(session.operationError)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(0.85, 0.1, 0.1, 1))
            }

            Spacing()
            Separator()
            Spacing()
            ContentRegion { avail in SetCursorPosX(max(8, avail.x - 172)) }

            Button("Cancel", size: ImVec2(76, 0)) { [self] in
                session.operationError = ""
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 12)
            BeginDisabled(session.isOperationRunning || targets.isEmpty) {
                Button(session.isOperationRunning ? "..." : "Delete", size: ImVec2(76, 0)) { [self] in
                    session.deleteItems(targets)
                }
                .isDefault(!session.isOperationRunning && !targets.isEmpty)
            }
            Spacing()
        }
    }
}
