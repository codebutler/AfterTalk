// Alert.swift
// AfterTalkGUI
//
// The one way to show an alert: icon, message, detail, and at most one action beside the default button.
// `AlertWindow` shows it in its own window, `AlertModal` over the window that opened it.

import SwiftImGui
import CImGui

/// What an alert says and which buttons it has.
///
/// Return and Escape both press the dismiss button, so a stray key never loses anything
/// (*Mac OS 8 Human Interface Guidelines*, alert boxes: a destructive action is not the default button).
@MainActor
struct Alert {
    enum Icon {
        /// The action can lose something, or needs a second thought.
        case caution
        /// Something failed.
        case stop
        /// A picture of what a plain notice is about.
        case picture(ImTextureID)

        @MainActor var texture: ImTextureID {
            switch self {
            case .caution: SystemIconTextures.shared.caution32
            case .stop: SystemIconTextures.shared.stop32
            case .picture(let texture): texture
            }
        }
    }

    struct Action {
        let title: String
        var isEnabled = true
        let perform: () -> Void
    }

    static let width: Float = 360

    let icon: Icon
    let message: String
    var detail = ""
    /// Why the last attempt at the action failed.
    var error = ""
    var action: Action?
    /// Runs when the alert closes without the action.
    let dismiss: () -> Void

    /// An alert with nothing to decide has only an OK button.
    var dismissTitle: String { action == nil ? "OK" : "Cancel" }

    var buttons: [DialogButton] {
        let dismissButton = DialogButton(dismissTitle, minWidth: 80, isDefault: true, isFocusedFirst: true, action: dismiss)
        guard let action else { return [dismissButton] }
        return [
            DialogButton(action.title, minWidth: 80, enabled: action.isEnabled, action: action.perform),
            dismissButton,
        ]
    }
}

/// Icon, text and buttons of an alert, for a window of its own or a modal dialog.
@MainActor
private struct AlertBody: Screen {
    let alert: Alert

    @UIBuilder var body: Void {
        Image(textureID: alert.icon.texture, size: ImVec2(32, 32))
        SameLine(spacing: 12)
        Group {
            TextWrapped(alert.message)
            if !alert.detail.isEmpty {
                Spacing()
                Caption(alert.detail, wrapped: true)
            }
            if !alert.error.isEmpty {
                Spacing()
                ErrorText(alert.error)
            }
        }
        DialogButtonBar(trailing: alert.buttons)
    }
}

/// An alert in its own window.
@MainActor
struct AlertWindow: Screen {
    var title = "Alert"
    /// `AfterTalkWindowID` of this alert.
    let windowID: String
    var onFocused: () -> Void = {}
    let alert: Alert

    @UIBuilder var body: Void {
        Window("\(title)\(windowID)",
               style: .dialog,
               open: Binding(get: { true }, set: { if !$0 { alert.dismiss() } }),
               size: ImVec2(Alert.width, 0),
               sizeCondition: .always,
               isModal: true) { [self] in
            OnWindowFocused { onFocused() }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { alert.dismiss() }
            AlertBody(alert: alert)
        }
    }
}

/// An alert over the window that opened it. It closes itself after either button.
@MainActor
struct AlertModal: Screen {
    /// Title, with an `###id` where two alerts share one.
    let name: String
    let trigger: Binding<Bool>
    var onOpen: () -> Void = {}
    /// An action that takes a while keeps the alert open until this turns true.
    var isFinished: Binding<Bool>?
    let alert: () -> Alert

    @UIBuilder var body: Void {
        OpenPopupTrigger(name, trigger: trigger) { onOpen() }
        PopupModal(
            name,
            size: ImVec2(Alert.width, 0),
            sizeCondition: .always,
            onDismiss: { alert().dismiss() }
        ) { [self] in
            if let isFinished, isFinished.value {
                let _ = { isFinished.value = false }()
                CloseCurrentPopup()
            }
            AlertBody(alert: closingAlert())
        }
    }

    private func closingAlert() -> Alert {
        let alert = alert()
        return Alert(
            icon: alert.icon,
            message: alert.message,
            detail: alert.detail,
            error: alert.error,
            action: alert.action.map { action in
                Alert.Action(title: action.title, isEnabled: action.isEnabled) {
                    action.perform()
                    if isFinished == nil { CloseCurrentPopup.now() }
                }
            },
            dismiss: {
                alert.dismiss()
                CloseCurrentPopup.now()
            }
        )
    }
}
