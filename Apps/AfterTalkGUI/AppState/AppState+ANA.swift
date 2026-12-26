// AppState+ANA.swift
// AfterTalkGUI
//
// Apple Network Assistant (ANA) Chooser navigation & multi-interface discovery helpers on AppState.

import Foundation
import SwiftImGui

extension AppState {
    /// Open (or focus) the Chooser switched directly to the Network Assistant service
    /// and trigger multi-interface client discovery if no machines are currently listed.
    func openNetworkAssistantWindow() {
        openChooserWindow()
        selectChooserService(.networkAssistant)
        if anaService.machines.isEmpty && !anaService.isDiscovering && !anaService.isDemoMode {
            refreshNetworkAssistantClients()
        }
    }

    /// Trigger multi-interface discovery for Apple Network Assistant / ARD clients across
    /// all interface(s) configured in Settings → Network (plus IPv4 UDP 3283).
    func refreshNetworkAssistantClients() {
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }
        let activeZone = (nbpBrowser.availableZones.count > 1) ? nbpBrowser.selectedZone : "*"
        let targets = browseInterfaces
        anaService.discover(
            interfaces: targets,
            zone: activeZone,
            appleTalkActive: appleTalkBrowsingMode == 1,
            useHelperForInterface: { [weak self] iface in
                self?.shouldUseHelper(forInterface: iface) ?? false
            }
        )
    }
}
