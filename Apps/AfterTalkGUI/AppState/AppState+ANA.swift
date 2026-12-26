// AppState+ANA.swift
// AfterTalkGUI
//
// Apple Network Assistant (ANA) window opener & discovery helpers on AppState.

import Foundation
import SwiftImGui

extension AppState {
    /// Open (or focus) the Classic Mac OS 9 Platinum Network Assistant window and start
    /// AppleTalk NBP client discovery if no machines are currently listed.
    func openNetworkAssistantWindow() {
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }
        showNetworkAssistant = true
        if anaService.machines.isEmpty && !anaService.isDiscovering && !anaService.isDemoMode {
            refreshNetworkAssistantClients()
        }
        SetWindowFocus.now(AfterTalkWindowID.networkAssistant)
    }

    /// Trigger NBP discovery for Apple Network Assistant clients on the active AppleTalk interface.
    func refreshNetworkAssistantClients() {
        let iface = selectedInterfaceName.isEmpty ? (availableInterfaces.first ?? "") : selectedInterfaceName
        anaService.discover(
            interface: iface,
            zone: nbpZone,
            useHelper: shouldUseHelper(forInterface: iface)
        )
    }
}
