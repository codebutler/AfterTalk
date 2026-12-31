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
        AlertModal(name: popupID, trigger: trigger) { [self] in
            let machine = targetMachine
                ?? ana.machines.first(where: { $0.id == ana.quitAppsTargetMachineID })
                ?? ana.selectedMachine
            return Alert(
                icon: .caution,
                message: "Are you sure you want to quit all the applications running on workstation \"\(machine?.endpoint.name ?? "Selected Computer")\"?",
                detail: "Sends a Quit Apple Event to every running application on Classic Mac OS (Finder stays open). On Mac OS X ARD, logs out the current console user.",
                action: Alert.Action(title: "Quit", isEnabled: machine != nil) { [self] in
                    guard let machine else { return }
                    ana.quitApplications(on: machine, useHelper: useHelper(for: machine))
                },
                dismiss: {}
            )
        }
    }
}
