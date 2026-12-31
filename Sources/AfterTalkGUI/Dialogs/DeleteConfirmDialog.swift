// DeleteConfirmDialog.swift
// AfterTalkGUI

import SwiftImGui
import AFPProtocol

@MainActor
struct DeleteConfirmDialog: Screen {
    let session: BrowserSession

    @UIBuilder var body: Void {
        AlertModal(
            name: "Delete",
            trigger: session.$showDeleteDialog,
            onOpen: { [self] in
                session.dialogItems = session.selectedItems
                session.operationError = ""
                session.shouldCloseActiveModal = false
            },
            isFinished: session.$shouldCloseActiveModal
        ) { [self] in
            let targets = session.dialogItems
            return Alert(
                icon: .caution,
                message: message(for: targets),
                error: session.operationError,
                action: Alert.Action(
                    title: session.isOperationRunning ? "Deleting..." : "Delete",
                    isEnabled: !session.isOperationRunning && !targets.isEmpty
                ) { [self] in
                    session.deleteItems(targets)
                },
                dismiss: { [self] in session.operationError = "" }
            )
        }
    }

    private func message(for targets: [AFPFileInfo]) -> String {
        guard targets.count == 1, let item = targets.first else {
            return "Are you sure you want to permanently delete \(targets.count) selected items?"
        }
        if item.isDirectory {
            return "Are you sure you want to permanently delete the folder \"\(item.name)\" and all of its contents?"
        }
        return "Are you sure you want to permanently delete the file \"\(item.name)\"?"
    }
}
