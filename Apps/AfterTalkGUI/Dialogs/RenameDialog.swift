// RenameDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui

@MainActor
struct RenameDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        OpenPopupTrigger("Rename", trigger: session.$showRenameDialog) { [self] in
            session.renameName = session.selectedItem?.name ?? ""
            session.operationError = ""
            session.shouldCloseActiveModal = false
        }
        SetNextWindowSize(ImVec2(300, 145))
            .condition(ImGuiCond(ImGuiCond_Always.rawValue))
        PopupModal("Rename", flags: Int32(ImGuiWindowFlags_NoResize.rawValue)) { [self] in
            if session.shouldCloseActiveModal {
                let _ = { session.shouldCloseActiveModal = false }()
                CloseCurrentPopup()
            }

            Text("New name:")
            SetNextItemWidth(-1)
            InputText("##rename_input", text: session.$renameName)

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
            BeginDisabled(session.isOperationRunning || session.renameName.trimmingCharacters(in: .whitespaces).isEmpty) {
                Button(session.isOperationRunning ? "..." : "OK", size: ImVec2(75, 0)) { [self] in
                    if let item = session.selectedItem {
                        session.renameItem(item, to: session.renameName)
                    }
                }
            }
        }
    }
}
