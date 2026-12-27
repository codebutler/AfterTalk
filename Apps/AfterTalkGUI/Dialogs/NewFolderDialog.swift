// NewFolderDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui
import Foundation

@MainActor
struct NewFolderDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        OpenPopupTrigger("New Folder", trigger: session.$showNewFolderDialog) { [self] in
            session.newFolderName = "untitled folder"
            session.operationError = ""
            session.shouldCloseActiveModal = false
        }
        PopupModal("New Folder",
                   size: ImVec2(300, 0),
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

            let canSubmit = !session.isOperationRunning
                && !session.newFolderName.trimmingCharacters(in: .whitespaces).isEmpty

            Text("Name for new folder:")
            if UI.isWindowAppearing {
                SetKeyboardFocusHere()
            }
            SetNextItemWidth(-1)
            InputText("##newfolder_name", text: session.$newFolderName)
                .onSubmit { [self] in
                    if canSubmit { session.createFolder(name: session.newFolderName) }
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
                Button(session.isOperationRunning ? "Creating..." : "Create", size: ImVec2(88, 0)) { [self] in
                    session.createFolder(name: session.newFolderName)
                }
                .isDefault(canSubmit)
            }
            Spacing()
        }
    }
}
