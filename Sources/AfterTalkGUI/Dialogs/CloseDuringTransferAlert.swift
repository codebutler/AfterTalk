// CloseDuringTransferAlert.swift
// AfterTalkGUI
//
// Mac OS 9 style caution alert shown before closing a window stops its transfer

import SwiftImGui

/// Finder windows that the user asked to close while at least one of them is transferring files.
@MainActor
struct CloseDuringTransferPrompt {
    let sessions: [BrowserSession]
    let message: String
    let detail: String

    /// `nil` when none of `sessions` is transferring, so they can be closed without asking.
    init?(closing sessions: [BrowserSession]) {
        guard let busy = sessions.first(where: \.isTransferring) else { return nil }
        self.sessions = sessions
        message = sessions.count == 1
            ? "Files are still being transferred. If you close this window, the transfer will stop."
            : "Files are still being transferred. If you close these windows, the transfer will stop."
        detail = busy.transferFileName.isEmpty ? busy.volumeName : busy.transferFileName
    }
}

/// Asks whether to stop a running transfer by closing its window. Cancel is the default.
@MainActor
struct CloseDuringTransferAlert: Screen {
    let state: AppState

    @UIBuilder var body: Void {
        if let prompt = state.closeDuringTransferPrompt {
            CautionAlert(
                windowID: AfterTalkWindowID.closeDuringTransfer,
                message: prompt.message,
                detail: prompt.detail,
                actionTitle: "Close",
                onFocused: { state._focusedWindow = .closeDuringTransfer },
                answer: { state.answerCloseDuringTransferPrompt($0) }
            )
        }
    }
}
