// P2PService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import AppleTalkP2P
import SwiftImGui

extension ToolbarServiceButton {
    static let peers = Self(id: "peers", toolbarLabel: "Peers", menuTitle: "Peer Sharing", isPinnedByDefault: true)
}

extension P2PService: ToolbarService {
    var button: ToolbarServiceButton { .peers }
    var icon: ServiceIcon { ServiceIcon(small: \.peers16, large: \.peers32, largeOff: \.peers32Disabled) }
    /// Quitting only ends the links to peers, so it doesn't ask.
    var nameInQuitAlert: String? { nil }
    /// AppleShare, the router and the chat reach peers through this service.
    var isUsedByOthers: Bool { true }
    var isRunning: Bool { snapshot.isRunning }
    var pendingCount: Int { snapshot.pendingRequestCount }
    var hasError: Bool { !statusError.isEmpty }

    func canStart(in app: AppState) -> Bool { true }
    func start(in app: AppState) { start() }
    func startAtLaunch(in app: AppState) {
        if isEnabled, !demoMode, !isRunning, !isStarting { start() }
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enableP2P }

    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("Peers Activity...") {
            app.openP2PActivityWindow()
        }
        if pendingCount > 0 {
            MenuItem("Pending Requests (\(pendingCount))...") {
                app.openP2PSettingsWindow(tab: 2)
            }
        }
        Separator()
        MenuItem("Create Invite Link...") {
            app.openP2PSettingsWindow(tab: 0)
            self.openCreateInviteModal()
        }
        Separator()
        MenuItem("Peers Settings...") {
            app.openP2PSettingsWindow(tab: 0)
        }
    }
}
