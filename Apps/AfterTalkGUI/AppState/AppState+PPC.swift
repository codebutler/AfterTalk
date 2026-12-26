// AppState+PPC.swift
// AfterTalkGUI
//
// Program Linking / PPC Toolbox window opener and AppState integration.

import Foundation
import SwiftImGui

extension AppState {
    /// Open (or bring to front) the Classic Mac OS 9 Program Linking / Remote Control window.
    func openProgramLinkingWindow() {
        if availableInterfaces.isEmpty {
            refreshInterfaces()
        }
        showProgramLinking = true
        SetWindowFocus.now(AfterTalkWindowID.programLinking)
    }

    /// AppleTalk interface(s) currently selected in Settings -> Network for Program Linking.
    ///
    /// Uses `browseInterfaces` (respecting `browseScope` `.automatic` / `.interfaces(...)`
    /// plus enabled LToUDP, TashTalk, and AURP transports). Falls back to
    /// `[selectedInterfaceName]` only when `browseInterfaces` is empty (and the user has
    /// not explicitly disabled all interfaces) and `selectedInterfaceName` is non-empty.
    var programLinkingInterfaces: [String] {
        let configured = browseInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        if !configured.isEmpty {
            return configured
        }
        if case .interfaces(let selected) = browseScope, selected.isEmpty {
            return []
        }
        if !selectedInterfaceName.isEmpty && selectedInterfaceName != "(none)" {
            return [selectedInterfaceName]
        }
        return []
    }

    /// Settings-configured Program Linking interface targets paired with per-interface Helper routing.
    var programLinkingInterfaceTargets: [PPCInterfaceTarget] {
        programLinkingInterfaces.map { iface in
            PPCInterfaceTarget(interface: iface, useXPC: shouldUseHelper(forInterface: iface))
        }
    }
}
