// AddAdminKeyDialog.swift
// AfterTalkGUI
//
// Focused Classic Mac OS 8/9 Platinum modal opened from `Settings -> Remote -> Add...`:
// - Label (`MacBook Pro`, `iPad`, etc.)
// - Role (`Admin` or `Read-Only`)
// - `Generate` button producing a single-use `aftadmin1...` key displayed in a
//   3-line wrapping CDEF 17 recessed `InputTextMultiline` well + `Copy Key` + `Done`

import Foundation
import SwiftImGui
import CImGui

@MainActor
struct AddAdminKeyDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 472
    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let rm = appState.remoteManagementService

        Window(
            "Add Admin Key\(AfterTalkWindowID.addAdminKey)",
            open: rm.$showAddAdminKeyModal,
            size: ImVec2(dialogWidth, 0),
            sizeCondition: .always,
            minSize: ImVec2(dialogWidth, 0),
            maxSize: ImVec2(dialogWidth, 900),
            flags: windowFlags
        ) { [self] in
            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) {
                rm.showAddAdminKeyModal = false
            }

            let innerW = dialogWidth - 28
            let startX = UI.cursorPos.x
            let rightEdge = startX + innerW
            let labelColX = PlatinumForm.labelColumnX(labels: ["Label:", "Role:"], startX: startX, gap: 10)
            let fieldW = max(160, rightEdge - labelColX)

            Caption("Create a single-use pairing key for a remote client. Keys expire after 10 minutes.", wrapped: true)
            Spacing()

            Text("Label:").alignTextToFramePadding()
            SameLine()
            SetCursorPosX(labelColX)
            SetNextItemWidth(fieldW)
            InputTextWithHint("##add_key_label", hint: "e.g. MacBook Pro", text: rm.$inviteLabel)

            let genBtnW: Float = 104
            Text("Role:").alignTextToFramePadding()
            SameLine()
            SetCursorPosX(labelColX)
            SetNextItemWidth(max(120, fieldW - genBtnW - 8))
            Combo("##add_key_role", currentItem: rm.$inviteRoleIndex, items: ["Admin", "Read-Only"])
            SameLine()
            SetCursorPosX(rightEdge - genBtnW)
            Button("Generate", size: ImVec2(genBtnW, 0)) { [self] in
                rm.generateAdminKey(hostName: appState.resolvedNetworkMapHubName())
            }

            Spacing()
            Text("Admin Key:").alignTextToFramePadding()

            let keyWellOrigin = UI.cursorScreenPos
            let keyWellH: Float = 58
            let readOnlyKey = Binding<String>(
                get: { rm.generatedAdminKey },
                set: { _ in }
            )
            InputTextMultiline(
                "##add_key_output",
                text: readOnlyKey,
                bufferSize: 1024,
                size: ImVec2(innerW, keyWellH),
                flags: ImGuiInputTextFlags(
                    ImGuiInputTextFlags_ReadOnly.rawValue |
                    ImGuiInputTextFlags_WordWrap.rawValue
                )
            )
            if rm.generatedAdminKey.isEmpty {
                let hintText = "Click Generate to create an admin key..."
                let dark = UI.isDarkMode
                let hintCol: ImU32 = dark ? IM_COL32(0x88, 0x88, 0x98, 255) : IM_COL32(0x88, 0x88, 0x88, 255)
                DrawList(.window) { dl in
                    hintText.withCString { cstr in
                        dl.pointee.AddText(
                            AppFonts.geneva,
                            12.0,
                            ImVec2((keyWellOrigin.x + 7).rounded(), (keyWellOrigin.y + 5).rounded()),
                            hintCol,
                            cstr,
                            nil,
                            0,
                            nil
                        )
                    }
                }
            }

            Spacing()
            let copyLabel = rm.adminKeyCopied ? "Copied!" : "Copy Key"
            DialogButtonBar(
                leading: [
                    DialogButton(copyLabel, minWidth: 92, enabled: !rm.generatedAdminKey.isEmpty) {
                        rm.copyGeneratedKey()
                    },
                ],
                trailing: [
                    DialogButton("Done", minWidth: 82, isDefault: true) {
                        rm.showAddAdminKeyModal = false
                    },
                ],
                width: innerW
            )
        }
    }
}
