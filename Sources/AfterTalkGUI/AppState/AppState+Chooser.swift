// AppState+Chooser.swift
// AfterTalkGUI
//
// Unified Chooser server list deduplication, selection reconciliation, and AppleTalk PAP printing.

import Foundation
import SwiftImGui
import AFPSession
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import PAPProtocol
import Shared

extension AppState {
    func selectChooserService(_ service: ChooserServiceKind) {
        guard selectedChooserService != service else { return }
        selectedChooserService = service
        switch service {
        case .appleShare, .chat:
            break
        case .printers:
            chooserPrinters.reconcileSelection()
            if chooserPrinters.selected != nil && chooserPrinters.status.isEmpty && !chooserPrinters.isQueryingStatus {
                chooserPrinters.refreshStatus()
            }
        case .remoteControl:
            if (anaService.machines.isEmpty || ppcService.hosts.isEmpty)
                && !isDiscoveringRemoteControl
                && !anaService.isDemoMode
                && !ppcService.isDemoMode {
                refreshRemoteControlHosts()
            }
        }
    }

}
