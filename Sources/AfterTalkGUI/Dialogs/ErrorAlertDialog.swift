// ErrorAlertDialog.swift
// AfterTalkGUI
//
// Mac OS 9 style error alert dialog

import SwiftImGui

/// Shows the app's current error.
@MainActor
struct ErrorAlertDialog: Screen {
    let state: AppState

    @UIBuilder var body: Void {
        if state.showErrorAlert {
            AlertWindow(
                windowID: "###error_alert",
                onFocused: { state._focusedWindow = .errorAlert },
                alert: Alert(
                    icon: .stop,
                    message: state.errorAlertTitle,
                    detail: state.connectionError,
                    dismiss: { state.dismissErrorAlert() }
                )
            )
        }
    }
}
