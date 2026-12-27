// ANAQuitAppsDialog.swift
// AfterTalkGUI
//
// Classic Mac OS 9 Platinum "Quit Applications" confirmation alert matching authentic
// Apple Network Assistant 4.0 (`DLOG 4900` / `DITL 4900` / `STR# 1130 [5]` in
// `Network_Assistant.pef`, wire opcode `0x41` with 0-byte payload).
// Shared by both Chooser -> Remote Control (`ANAActionModals`) and the live
// `ANARemoteScreenView` toolbar.
//
// Strictly follows Classic Mac OS 8/9 Appearance Manager / Platinum HIG and never calls
// `ImGui.` directly.

import Foundation
import SwiftImGui
import CImGui
import AppleNetworkAssistant

/// Reusable Classic Mac OS 9 Platinum Quit Applications confirmation modal.
@MainActor
struct ANAQuitAppsModal: Screen {
    let appState: AppState
    let popupID: String
    let trigger: Binding<Bool>
    let targetMachine: ANALabMachine?

    private var ana: ANAService { appState.anaService }

    private func useHelper(for machine: ANALabMachine?) -> Bool {
        guard let iface = machine?.endpoint.interface, !iface.isEmpty, iface != "udp" else {
            return false
        }
        return appState.shouldUseHelper(forInterface: iface)
    }

    @UIBuilder var body: Void {
        OpenPopupTrigger(popupID, trigger: trigger)
        let modalFlags = ImGuiWindowFlags(
            ImGuiWindowFlags_NoResize.rawValue |
            ImGuiWindowFlags_AlwaysAutoResize.rawValue
        )
        PopupModal(popupID, flags: modalFlags) { [self] in
            let modalW: Float = 420
            let resolvedMachine = targetMachine
                ?? ana.machines.first(where: { $0.id == ana.quitAppsTargetMachineID })
                ?? ana.selectedMachine
            let targetName = resolvedMachine?.endpoint.name ?? "Selected Computer"

            Image(textureID: SystemIconTextures.shared.stop32, size: ImVec2(32, 32))
            SameLine(spacing: 12)
            Group {
                let wrapX = PlatinumForm.windowPadX + modalW
                Text("Are you sure you want to quit all the applications running on workstation \"\(targetName)\"?")
                    .wrapped(at: wrapX)
                Spacing()
                GenevaScope {
                    Text("Sends a Quit Apple Event to every running application on Classic Mac OS (Finder stays open). On Mac OS X ARD, logs out the current console user.")
                        .wrapped(at: wrapX)
                }
            }

            Spacing()
            Spacing()

            let cancelW: Float = 84
            let quitW: Float = 84
            SetCursorPosX(PlatinumForm.windowPadX + modalW - cancelW - quitW - 8)
            Button("Cancel", size: ImVec2(cancelW, 0)) { [self] in
                trigger.value = false
                CloseCurrentPopup.now()
            }
            SameLine(spacing: 8)
            BeginDisabled(resolvedMachine == nil) { [self] in
                Button("Quit", size: ImVec2(quitW, 0)) { [self] in
                    if let m = resolvedMachine {
                        ana.quitApplications(on: m, useHelper: useHelper(for: m))
                    }
                    trigger.value = false
                    CloseCurrentPopup.now()
                }
                .isDefault(true)
            }
        }
    }
}
