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
        }
        SetNextWindowSize(ImVec2(300, 120))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        PopupModal("Delete", flags: Int32(ImGuiWindowFlags_NoResize.rawValue)) {
            if let item = session.selectedItem {
                let kind = item.isDirectory ? "folder" : "file"
                TextWrapped("Are you sure you want to delete the \(kind) \"\(item.name)\"?")
            }

            if !session.operationError.isEmpty {
                Spacing()
                TextWrapped(session.operationError)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1, 0.2, 0.2, 1))
            }

            Spacing()
            // Right-align buttons
            ContentRegion { avail in SetCursorPosX(avail.x - 160) }

            Button("Cancel", size: ImVec2(75, 0)) {
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            Button("Delete", size: ImVec2(75, 0)) { [self] in
                if let item = session.selectedItem {
                    session.deleteItem(item)
                }
                CloseCurrentPopup.now()
            }
        }
    }
}
