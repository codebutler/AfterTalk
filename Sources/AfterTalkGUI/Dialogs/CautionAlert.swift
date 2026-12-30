// CautionAlert.swift
// AfterTalkGUI
//
// Mac OS 9 style caution alert: one action that loses something, and Cancel as the default

import SwiftImGui
import CImGui

/// Caution alert with an action button and a default Cancel button. Return and Escape both cancel.
@MainActor
struct CautionAlert: Screen {
    /// `AfterTalkWindowID` of this alert.
    let windowID: String
    let message: String
    let detail: String
    let actionTitle: String
    let onFocused: () -> Void
    /// Called with `true` for the action and `false` for Cancel.
    let answer: (Bool) -> Void

    @UIBuilder var body: Void {
        Window("Alert\(windowID)",
               size: ImVec2(360, 0),
               sizeCondition: .always,
               isModal: true,
               flags: ImGuiWindowFlags(
            ImGuiWindowFlags_NoCollapse.rawValue |
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_NoScrollbar.rawValue |
            ImGuiWindowFlags_NoScrollWithMouse.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )) { [self] in
            OnWindowFocused { onFocused() }

            KeyboardShortcut(ImGuiKey(ImGuiKey_Enter.rawValue), allowInTextInput: true) { answer(false) }
            KeyboardShortcut(ImGuiKey(ImGuiKey_KeypadEnter.rawValue), allowInTextInput: true) { answer(false) }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { answer(false) }

            Spacing()
            Spacing()

            Image(textureID: SystemIconTextures.shared.caution32, size: ImVec2(32, 32))
            SameLine(spacing: 12)

            Group {
                TextWrapped(message)
                Spacing()
                Caption(detail, wrapped: true)
            }

            Spacing()
            Spacing()
            Separator()
            Spacing()

            DialogButtonBar(trailing: [
                DialogButton(actionTitle, minWidth: 80) { answer(true) },
                DialogButton("Cancel", minWidth: 80, isDefault: true) { answer(false) }
            ])
            Spacing()
        }
    }
}
