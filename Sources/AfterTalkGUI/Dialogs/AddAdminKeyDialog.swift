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
import AfterTalkDaemon

@MainActor
struct AddAdminKeyDialog: Screen {
    let appState: AppState

    private let dialogWidth: Float = 480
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
            // Auto-generate a fresh single-use pairing key immediately when opened.
            let _ = {
                if rm.generatedAdminKey.isEmpty && rm.errorMessage.isEmpty {
                    rm.generateAdminKey(hostName: appState.resolvedNetworkMapHubName())
                }
            }()

            KeyboardShortcut(ImGuiKey(ImGuiKey_Escape.rawValue)) {
                syncPendingInviteMetadata(rm: rm)
                rm.showAddAdminKeyModal = false
            }

            let innerW = UI.contentRegionAvail.x
            let startX = UI.cursorPos.x
            let rightEdge = startX + innerW
            let labelColX = PlatinumForm.labelColumnX(labels: ["Label:", "Role:"], startX: startX, gap: 10)
            let fieldW = max(160, rightEdge - labelColX)

            let labelBinding = Binding<String>(
                get: { rm.inviteLabel },
                set: { [self] newValue in
                    guard rm.inviteLabel != newValue else { return }
                    rm.inviteLabel = newValue
                    syncPendingInviteMetadata(rm: rm)
                }
            )
            let roleBinding = Binding<Int32>(
                get: { rm.inviteRoleIndex },
                set: { [self] newValue in
                    guard rm.inviteRoleIndex != newValue else { return }
                    rm.inviteRoleIndex = newValue
                    syncPendingInviteMetadata(rm: rm)
                }
            )

            Caption("Create a single-use pairing key for a remote client. Keys expire after 10 minutes.", wrapped: true)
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
            Combo("##add_key_role", currentItem: roleBinding, items: ["Admin", "Read-Only"])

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
                let hintText = rm.errorMessage.isEmpty
                    ? "Preparing single-use admin key..."
                    : rm.errorMessage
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

            let copyLabel = rm.adminKeyCopied ? "Copied!" : "Copy Key"
            DialogButtonBar(
                leading: [
                    DialogButton(copyLabel, minWidth: 92, enabled: !rm.generatedAdminKey.isEmpty) { [self] in
                        syncPendingInviteMetadata(rm: rm)
                        rm.copyGeneratedKey()
                    },
                ],
                trailing: [
                    DialogButton("Done", minWidth: 82, isDefault: true) { [self] in
                        syncPendingInviteMetadata(rm: rm)
                        rm.showAddAdminKeyModal = false
                    },
                ],
                width: innerW
            )
        }
        .dialogPadding()
    }

    /// Updates the matching pending invite's role and label in `daemon.json` in place
    /// whenever the user edits `Label` or changes `Role` while the modal is open, keeping
    /// the auto-generated `aftadmin1...` key live and stable.
    private func syncPendingInviteMetadata(rm: RemoteManagementService) {
        #if !os(WASI)
        guard !rm.generatedAdminKey.isEmpty,
              let parsed = try? AdminPairingKey.parse(rm.generatedAdminKey) else {
            return
        }
        let secretHash = AdminPairingAuthority.sha256Hex(parsed.oneTimeSecret)
        let configURL = DaemonConfigStore.defaultConfigURL()
        guard var cfg = try? DaemonConfigStore.load(from: configURL),
              let idx = cfg.remoteManagement.pendingInvites.lastIndex(where: { $0.secretHashHex == secretHash }) else {
            return
        }
        let role: AdminRole = rm.inviteRoleIndex == 1 ? .readOnly : .admin
        let trimmedLabel = rm.inviteLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cfg.remoteManagement.pendingInvites[idx].role != role
                || cfg.remoteManagement.pendingInvites[idx].label != trimmedLabel else {
            return
        }
        cfg.remoteManagement.pendingInvites[idx].role = role
        cfg.remoteManagement.pendingInvites[idx].label = trimmedLabel
        try? DaemonConfigStore.save(cfg, to: configURL)
        #else
        _ = rm
        #endif
    }
}
