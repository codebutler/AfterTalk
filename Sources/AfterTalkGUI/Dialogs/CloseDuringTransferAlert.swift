// CloseDuringTransferAlert.swift
// AfterTalkGUI
//
// Mac OS 9 style caution alert shown before closing a window or quitting stops a transfer or a service

import SwiftImGui

/// Finder windows that the user asked to close, by themselves or by quitting, while at least one of them
/// is transferring files or, when quitting, while a service is running.
@MainActor
struct CloseDuringTransferPrompt {
    let sessions: [BrowserSession]
    private(set) var message: String
    private(set) var detail: String
    let isQuitting: Bool

    /// Asks before quitting. `nil` when nothing would be stopped.
    ///
    /// - Parameter backups: The names of the targets that are being backed up.
    init?(quittingWith sessions: [BrowserSession], services: [String], backups: [String] = []) {
        let others = services
        let services = services + backups.map { "Backup of \u{201C}\($0)\u{201D}" }
        if let transfer = Self(closing: sessions, isQuitting: true) {
            self = transfer
            if !services.isEmpty {
                message = "Files are still being transferred and \(others.isEmpty ? "a backup is" : "services are") running. If you quit AfterTalk, "
                    + "all of them will stop\(others.isEmpty ? "" : " and connected computers will be disconnected")."
                detail = ([transfer.detail] + services).joined(separator: ", ")
            }
            return
        }
        guard !services.isEmpty else { return nil }
        self.sessions = sessions
        isQuitting = true
        message = others.isEmpty
            ? "A backup is running. If you quit AfterTalk, it will stop and nothing of it will be kept."
            : "Services are running. If you quit AfterTalk, they will stop and connected computers will be disconnected."
        detail = services.joined(separator: ", ")
    }

    /// `nil` when none of `sessions` is transferring, so they can be closed without asking.
    init?(closing sessions: [BrowserSession], isQuitting: Bool = false) {
        guard let busy = sessions.first(where: \.isTransferring) else { return nil }
        self.sessions = sessions
        self.isQuitting = isQuitting
        let action = isQuitting ? "quit AfterTalk" : (sessions.count == 1 ? "close this window" : "close these windows")
        message = "Files are still being transferred. If you \(action), the transfer will stop."
        detail = busy.transferFileName.isEmpty ? busy.volumeName : busy.transferFileName
    }
}

/// Asks whether to stop a running transfer or service by closing a window or quitting. Cancel is the default.
@MainActor
struct CloseDuringTransferAlert: Screen {
    let state: AppState

    @UIBuilder var body: Void {
        if let prompt = state.closeDuringTransferPrompt {
            AlertWindow(
                windowID: AfterTalkWindowID.closeDuringTransfer,
                onFocused: { state._focusedWindow = .closeDuringTransfer },
                alert: Alert(
                    icon: .caution,
                    message: prompt.message,
                    detail: prompt.detail,
                    action: Alert.Action(title: prompt.isQuitting ? "Quit" : "Close") {
                        state.answerCloseDuringTransferPrompt(true)
                    },
                    dismiss: { state.answerCloseDuringTransferPrompt(false) }
                )
            )
        }
    }
}
