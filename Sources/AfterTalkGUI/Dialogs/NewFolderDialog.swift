// NewFolderDialog.swift
// AfterTalkGUI

import SwiftImGui
import CImGui
import Foundation

/// Asks for the name of a new folder on a server.
@MainActor
struct NewFolderDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        OpenPopupTrigger("New Folder", trigger: session.$showNewFolderDialog) { [self] in
            session.newFolderName = "untitled folder"
            session.beginDialog()
        }
        PopupModal("New Folder",
                   size: ImVec2(300, 0),
                   sizeCondition: .always,
                   onDismiss: { [self] in session.beginDialog() }) { [self] in
            if session.isDialogFinished.value {
                let _ = { session.isDialogFinished.value = false }()
                CloseCurrentPopup()
            }

            let canSubmit = !session.isOperationRunning && !session.newFolderName.isEmpty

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
                ErrorText(session.operationError)
            }

            DialogButtonBar(trailing: [
                DialogButton("Cancel", minWidth: 82) { [self] in
                    session.beginDialog()
                    CloseCurrentPopup.now()
                },
                DialogButton(
                    session.isOperationRunning ? "Creating..." : "Create",
                    minWidth: 88,
                    enabled: canSubmit,
                    isDefault: true
                ) { [self] in
                    session.createFolder(name: session.newFolderName)
                },
            ])
        }
    }
}
