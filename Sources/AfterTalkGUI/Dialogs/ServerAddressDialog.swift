// ServerAddressDialog.swift
// AfterTalkGUI
//
// Dedicated fixed Platinum modal for connecting directly by TCP/IP
// or AppleTalk address (net.node.socket).

import Foundation
import SwiftImGui
import CImGui
import AppleTalkCore

/// Connects to a server whose TCP/IP or AppleTalk address is typed.
@MainActor
struct ServerAddressDialog: Screen {
    let state: AppState

    private let dialogWidth: Float = 448

    @UIBuilder var body: Void {
        if state.addressDraft.isOpen {
            Window("Connect To Server\(AfterTalkWindowID.serverAddress)",
                   style: .dialog,
                   open: state.addressDraft.$isOpen,
                   size: ImVec2(dialogWidth, 0),
                   sizeCondition: .always,
                   isModal: true) { [self] in
                OnWindowFocused { [self] in
                    state._focusedWindow = .serverAddress
                }

                KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue), allowInTextInput: true) { [self] in
                    state.addressDraft.close()
                }

                let transportBinding = Binding<Int32>(
                    get: { state.addressDraft.choice },
                    set: { state.addressDraft.choose($0) }
                )

                let form = state.addressDraft.form
                let startX = UI.cursorPos.x
                let availW = UI.contentRegionAvail.x
                let labelColX = PlatinumForm.labelColumnX(
                    labels: ["Connect using:"] + state.addressDraft.forms.flatMap(\.labels),
                    startX: startX
                )
                let fieldWidth = max(120, startX + availW - labelColX)

                Text("Connect using:").alignTextToFramePadding()
                SameLine(offsetFromStartX: labelColX)
                Combo("##addr_transport",
                      currentItem: transportBinding,
                      items: state.addressDraft.forms.map(\.title))
                    .itemWidth(fieldWidth)

                Spacing()

                form.fields(
                    AddressFieldLayout(labelColX: labelColX, fieldWidth: fieldWidth, submit: { [self] in submitIfValid() }),
                    state: state
                )

                Spacing()
                Caption(form.caption, wrapped: true)

                if !state.addressDraft.error.isEmpty {
                    Spacing()
                    ErrorText(state.addressDraft.error)
                }

                let canSubmit = (try? form.server()) != nil
                DialogButtonBar(
                    trailing: [
                        DialogButton("Cancel", minWidth: 84) { [self] in
                            state.addressDraft.close()
                        },
                        DialogButton("Connect", minWidth: 92, enabled: canSubmit, isDefault: true) { [self] in
                            submitIfValid()
                        },
                    ],
                    width: availW
                )
            }
        }
    }

    private func submitIfValid() {
        let selection: ServerSelection
        do { selection = try state.addressDraft.form.server() } catch {
            state.addressDraft.error = error.message
            return
        }
        if let reason = PlatformBridge.validateServerSelection(selection) {
            state.addressDraft.error = reason
            return
        }
        state.addressDraft.close()
        state.login.begin(for: selection)
    }
}
