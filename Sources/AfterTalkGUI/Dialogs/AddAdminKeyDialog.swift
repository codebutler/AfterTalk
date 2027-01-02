// AddAdminKeyDialog.swift
// AfterTalkGUI
//
// Focused Classic Mac OS 8/9 Platinum modal opened from `Settings -> Remote -> Add...`:
// - Auto-generates a fresh single-use `aftadmin1...` pairing key immediately on open
// - Label (`MacBook Pro`, `iPad`, etc.) and full-width Role (`Admin` or `Read-Only`)
//   live-update the pending invite record in place so the key is always immediately
//   ready to copy
// - 3-line wrapping CDEF 17 recessed `InputTextMultiline` well + `Copy Key` + `Done`

import Foundation
import SwiftImGui
import CImGui

/// Makes a key with which another computer can be paired to manage this one.
@MainActor
struct AddAdminKeyDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 480

    @UIBuilder var body: Void {
        let rm = appState.remoteManagementService

        Window(
            "Add Admin Key\(AfterTalkWindowID.addAdminKey)",
            style: .dialog,
            open: rm.$showAddAdminKeyModal,
            size: ImVec2(dialogWidth, 0),
            sizeCondition: .always,
            minSize: ImVec2(dialogWidth, 0),
            maxSize: ImVec2(dialogWidth, 900)
        ) { [self] in
            // Auto-generate a fresh single-use pairing key immediately when opened.
            let _ = {
                if rm.generatedAdminKey.isEmpty && rm.errorMessage.isEmpty {
                    rm.generateAdminKey(hostName: appState.computerName.name)
                }
            }()

            OnWindowFocused {
                appState._focusedWindow = .dialog(id: AfterTalkWindowID.addAdminKey) {
                    rm.updatePendingInvite()
                    rm.showAddAdminKeyModal = false
                }
            }
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) {
                rm.updatePendingInvite()
                rm.showAddAdminKeyModal = false
            }

            let innerW = UI.contentRegionAvail.x
            let startX = UI.cursorPos.x
            let rightEdge = startX + innerW
            let labelColX = PlatinumForm.labelColumnX(labels: ["Label:", "Role:"], startX: startX, gap: 10)
            let fieldW = max(160, rightEdge - labelColX)

            let labelBinding = Binding<String>(
                get: { rm.inviteLabel },
                set: { newValue in
                    guard rm.inviteLabel != newValue else { return }
                    rm.inviteLabel = newValue
                    rm.updatePendingInvite()
                }
            )
            let roleBinding = Binding<Int32>(
                get: { rm.inviteRoleIndex },
                set: { newValue in
                    guard rm.inviteRoleIndex != newValue else { return }
                    rm.inviteRoleIndex = newValue
                    rm.updatePendingInvite()
                }
            )

            Caption("Create a single-use admin key for another computer. Keys expire after 10 minutes.", wrapped: true)
            Spacing()

            Text("Label:").alignTextToFramePadding()
            SameLine()
            SetCursorPosX(labelColX)
            SetNextItemWidth(fieldW)
            InputTextWithHint("##add_key_label", hint: "e.g. MacBook Pro", text: labelBinding)

            Text("Role:").alignTextToFramePadding()
            SameLine()
            SetCursorPosX(labelColX)
            SetNextItemWidth(fieldW)
            Combo("##add_key_role", currentItem: roleBinding, items: ["Admin", "Read-only"])

            Spacing()
            Text("Admin Key:").alignTextToFramePadding()
            let keyWellH: Float = 58
            let readOnlyKey = Binding<String>(
                get: { rm.generatedAdminKey },
                set: { _ in }
            )
            InputTextMultiline(
                "##add_key_output",
                hint: rm.errorMessage.isEmpty ? "Preparing single-use admin key..." : rm.errorMessage,
                text: readOnlyKey,
                bufferSize: 1024,
                size: ImVec2(innerW, keyWellH),
                flags: ImGuiInputTextFlags(
                    ImGuiInputTextFlags_ReadOnly.rawValue |
                    ImGuiInputTextFlags_WordWrap.rawValue
                )
            )

            let copyLabel = rm.adminKeyCopied ? "Copied!" : "Copy Key"
            DialogButtonBar(
                leading: [
                    DialogButton(copyLabel, minWidth: 92, enabled: !rm.generatedAdminKey.isEmpty) {
                        rm.updatePendingInvite()
                        rm.copyGeneratedKey()
                    },
                ],
                trailing: [
                    DialogButton("Done", minWidth: 82, isDefault: true) {
                        rm.updatePendingInvite()
                        rm.showAddAdminKeyModal = false
                    },
                ],
                width: innerW
            )
        }
    }
}
