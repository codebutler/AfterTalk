// DeleteConfirmDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui
import AFPProtocol

@MainActor
struct DeleteConfirmDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        OpenPopupTrigger("Delete", trigger: session.$showDeleteDialog) { [self] in
            session.operationError = ""
            session.shouldCloseActiveModal = false
        }
        PopupModal("Delete",
                   size: ImVec2(330, 0),
                   sizeCondition: .always,
                   flags: Int32(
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
            .isDefault(true)
            SameLine(spacing: 12)
            BeginDisabled(session.isOperationRunning || targets.isEmpty) {
                Button(session.isOperationRunning ? "Deleting..." : "Delete", size: ImVec2(88, 0)) { [self] in
                    session.deleteItems(targets)
                }
            }
            Spacing()
        }
    }
}
