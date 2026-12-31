// CleartextPasswordAlert.swift
// AfterTalkGUI
//
// Mac OS 9 style caution alert shown before a password is sent unencrypted

import Foundation
import AFPProtocol
import SwiftImGui

/// Decides when a password may be sent unencrypted (GUI login).
enum CleartextLogin {
    /// Log in without allowing `Cleartxt Passwrd`. Only when the server offers nothing else, ask the user,
    /// and only after a yes log in again with it allowed. A no throws `CancellationError`.
    @MainActor
    static func run(
        login: @MainActor (_ allowCleartext: Bool) async throws -> Void,
        confirm: @MainActor () async -> Bool
    ) async throws {
        do {
            try await login(false)
        } catch AFPError.cleartextPasswordRequired {
            guard await confirm() else { throw CancellationError() }
            try Task.checkCancellation()
            try await login(true)
        }
    }
}

/// A login that is waiting for the user to allow or refuse sending the password unencrypted.
struct CleartextPasswordPrompt {
    let id: UUID
    let serverName: String
    let answer: CheckedContinuation<Bool, Never>
}

/// Caution alert for a server whose only shared login method is `Cleartxt Passwrd`
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 13, user authentication methods), or an old Timbuktu host that takes only
/// reversible passwords (`docs/reverse-engineering/11-timbuktu.md` §4.1). Cancel is the default.
@MainActor
struct CleartextPasswordAlert: Screen {
    let state: AppState

    @UIBuilder var body: Void {
        if let prompt = state.login.cleartextPasswordPrompt {
            AlertWindow(
                windowID: AfterTalkWindowID.cleartextPassword,
                onFocused: { state._focusedWindow = .cleartextPassword },
                alert: Alert(
                    icon: .caution,
                    message: "This server accepts passwords only in a form others can read. Anyone on the network could read yours.",
                    detail: prompt.serverName,
                    action: Alert.Action(title: "Connect") { state.login.answerCleartextPasswordPrompt(true) },
                    dismiss: { state.login.answerCleartextPasswordPrompt(false) }
                )
            )
        }
    }
}
