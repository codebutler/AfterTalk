// CleartextPasswordAlert.swift
// AfterTalkGUI
//
// Mac OS 9 style caution alert shown before a password is sent unencrypted

import Foundation
import SwiftImGui

/// A login that is waiting for the user to allow or refuse sending the password unencrypted.
struct CleartextPasswordPrompt {
    let id: UUID
    let serverName: String
    let answer: CheckedContinuation<Bool, Never>
}

/// Caution alert for a server whose only shared login method is `Cleartxt Passwrd`
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 13, user authentication methods). Cancel is the default.
@MainActor
struct CleartextPasswordAlert: Screen {
    let state: AppState

    @UIBuilder var body: Void {
        if let prompt = state.cleartextPasswordPrompt {
            CautionAlert(
                windowID: AfterTalkWindowID.cleartextPassword,
                message: "This server accepts passwords only unencrypted. Anyone on the network could read yours.",
                detail: prompt.serverName,
                actionTitle: "Connect",
                onFocused: { state._focusedWindow = .cleartextPassword },
                answer: { state.answerCleartextPasswordPrompt($0) }
            )
        }
    }
}
