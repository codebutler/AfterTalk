// RenameTunnelGroupDialog.swift
// AfterTalkGUI

import AfterTalkClient
import CImGui
import SwiftImGui

/// Asks for a name for the Network Map's item with all AURP tunnels, such as "GlobalTalk".
@MainActor
struct RenameTunnelGroupDialog: Screen {
    let state: AppState

    private static let popupID = "Rename###network_map_rename_tunnels"

    @UIBuilder var body: Void {
        let map = state.networkMapState
        OpenPopupTrigger(Self.popupID, trigger: map.$showRenameTunnelGroup) {
            map.newTunnelGroupName = map.tunnelGroupName ?? NetworkMapSnapshot.defaultTunnelGroupName
        }
        PopupModal(Self.popupID, size: ImVec2(310, 0), sizeCondition: .always) { [self] in
            Text("New name:")
            if UI.isWindowAppearing {
                SetKeyboardFocusHere()
            }
            SetNextItemWidth(-1)
            InputTextWithHint(
                "##tunnel_group_name", hint: NetworkMapSnapshot.defaultTunnelGroupName, text: map.$newTunnelGroupName
            )
            .onSubmit { [self] in rename() }

            DialogButtonBar(trailing: [
                DialogButton("Cancel", minWidth: 82) { CloseCurrentPopup.now() },
                DialogButton("OK", minWidth: 88, isDefault: true) { [self] in rename() },
            ])
        }
    }

    private func rename() {
        state.renameNetworkMapTunnelGroup(state.networkMapState.newTunnelGroupName)
        CloseCurrentPopup.now()
    }
}
