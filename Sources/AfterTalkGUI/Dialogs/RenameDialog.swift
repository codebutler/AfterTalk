// RenameDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui
import AFPProtocol
import Foundation

/// Asks for a new name of a file or folder on a server.
@MainActor
struct RenameDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        OpenPopupTrigger("Rename", trigger: session.$showRenameDialog) { [self] in
            session.dialogItems = session.selectedItem.map { [$0] } ?? []
            session.renameName = session.dialogItems.first?.name ?? ""
            session.beginDialog()
        }
        PopupModal("Rename",
                   size: ImVec2(310, 0),
                   sizeCondition: .always,
                   onDismiss: { [self] in session.beginDialog() }) { [self] in
            if session.isDialogFinished.value {
                let _ = { session.isDialogFinished.value = false }()
                CloseCurrentPopup()
            }

            let canSubmit = !session.isOperationRunning && !session.renameName.isEmpty

            Text("New name:")
            if UI.isWindowAppearing {
                SetKeyboardFocusHere()
            }
            SetNextItemWidth(-1)
            InputText("##rename_input", text: session.$renameName)
                .onSubmit { [self] in
                    if canSubmit { rename() }
                }

            if !session.operationError.isEmpty {
                Spacing()
                ErrorText(session.operationError)
            }

            DialogButtonBar(trailing: [
                DialogButton("Cancel", minWidth: 82) { [self] in
                    session.beginDialog()
                    CloseCurrentPopup.now()
                },
                DialogButton(
                    session.isOperationRunning ? "Renaming..." : "OK",
                    minWidth: 88,
                    enabled: canSubmit,
                    isDefault: true
                ) { [self] in
                    rename()
                },
            ])
        }
    }

    private func rename() {
        guard let item = session.dialogItems.first else { return }
        if session.renameName == item.name {
            session.finishChange(inDialog: session.dialogNumber)
        } else {
            session.renameItem(item, to: session.renameName, inDialog: session.dialogNumber)
        }
    }
}
