// NewFolderDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui

@MainActor
struct NewFolderDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        OpenPopupTrigger("New Folder", trigger: session.$showNewFolderDialog) { [self] in
            session.newFolderName = "untitled folder"
            session.operationError = ""
            session.shouldCloseActiveModal = false
        }
        SetNextWindowSize(ImVec2(280, 145))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        PopupModal("New Folder", flags: Int32(ImGuiWindowFlags_NoResize.rawValue)) { [self] in
            if session.shouldCloseActiveModal {
                let _ = { session.shouldCloseActiveModal = false }()
                CloseCurrentPopup()
            }

            Text("Name for new folder:")
            SetNextItemWidth(-1)
            InputText("##newfolder_name", text: session.$newFolderName)

            if !session.operationError.isEmpty {
                TextWrapped(session.operationError)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), ImVec4(1, 0.2, 0.2, 1))
            }

            Spacing()
            ContentRegion { avail in SetCursorPosX(avail.x - 160) }

            Button("Cancel", size: ImVec2(75, 0)) { [self] in
                session.operationError = ""
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            BeginDisabled(session.isOperationRunning || session.newFolderName.trimmingCharacters(in: .whitespaces).isEmpty) {
                Button(session.isOperationRunning ? "..." : "Create", size: ImVec2(75, 0)) { [self] in
                    session.createFolder(name: session.newFolderName)
                }
            }
        }
    }
}
