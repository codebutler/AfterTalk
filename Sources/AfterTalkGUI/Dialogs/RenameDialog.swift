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
            session.dialogItems = session.selectedItem.map { [$0] } ?? []
            session.renameName = session.dialogItems.first?.name ?? ""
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
                    if canSubmit, let item = session.dialogItems.first {
                        session.renameItem(item, to: session.renameName)
                    }
                }

            if !session.operationError.isEmpty {
                Spacing()
                TextWrapped(session.operationError)
                    .styleColor(ImGuiCol(ImGuiCol_Text.rawValue), UI.platinumErrorTextColor)
            }

            DialogButtonBar(trailing: [
                DialogButton("Cancel", minWidth: 82) { [self] in
                    session.operationError = ""
                    CloseCurrentPopup.now()
                },
                DialogButton(
                    session.isOperationRunning ? "Renaming..." : "OK",
                    minWidth: 88,
                    enabled: canSubmit,
                    isDefault: true
                ) { [self] in
                    if let item = session.dialogItems.first {
                        session.renameItem(item, to: session.renameName)
                    }
                },
            ])
        }
    }
}
