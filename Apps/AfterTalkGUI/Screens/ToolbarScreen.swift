// ToolbarScreen.swift
// AfterTalkGUI
//
// Floating Classic Mac OS 9 AppleShare IP–style icon toolbar palette.
// Four focused buttons with clear visual semantics:
// 1. Chooser       — Open Chooser, Server Address..., Saved Servers
// 2. Finder        — Mounted Volumes, Mount in Finder, live mounted volumes, Finder Settings
// 3. AppleShare    — Toggle AppleShare, AppleShare Activity monitor, AppleShare Settings
// 4. Utilities     — AppleTalk Tools, Helper Monitor, AppleTalk Settings

import SwiftImGui
import CImGui
import AppleTalkP2P

@MainActor
struct ToolbarScreen: Screen {
    let appState: AppState

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoScrollbar.rawValue |
        ImGuiWindowFlags_NoScrollWithMouse.rawValue |
        ImGuiWindowFlags_AlwaysAutoResize.rawValue
    )

    @UIBuilder var body: Void {
        let icons = SystemIconTextures.shared
        let btnSize = ImVec2(48, 42)

        Window("AfterTalk\(AfterTalkWindowID.toolbar)", open: appState.$showToolbar, isPalette: true, flags: windowFlags) { [self] in
            OnWindowFocused { [self] in appState._focusedWindow = .toolbar }
            if let popupID = appState.demoOpenToolbarPopupID {
                OpenPopup(popupID)
                let _ = { appState.demoOpenToolbarPopupID = nil }()
            }

            // 1. Chooser / Saved Servers
            PlatinumBevelButton(
                "tb_chooser",
                icon: icons.chooser32,
                size: btnSize,
                toggled: appState.showChooser,
                tooltip: "Chooser & Saved Servers"
            ) { [self] in
                MenuItem("Chooser...") {
                    appState.openChooserWindow()
                }
                MenuItem("Server Address...") {
                    appState.openServerAddressModal()
                }
                if !appState.savedServerStore.servers.isEmpty {
                    Separator()
                    ForEachIndex(0..<min(8, appState.savedServerStore.servers.count)) { i in
                        let saved = appState.savedServerStore.servers[i]
                        MenuItem(PlatinumForm.formatSavedServer(saved)) {
                            appState.connectSavedServer(saved)
                        }
                    }
                }
            }

            SameLine(spacing: 0)

            // 2. Finder & Mounted Volumes
            let mounted = appState.fskitService.mountedVolumes
            let canMountActive = appState.fskitService.extensionStatus.isWorking && appState.activeBrowserSession != nil
            PlatinumBevelButton(
                "tb_finder",
                icon: icons.finder32,
                size: btnSize,
                toggled: !mounted.isEmpty,
                tooltip: mounted.isEmpty ? "Finder & Mounted Volumes" : "Finder (\(PlatinumForm.plural(mounted.count, "Mounted Volume")))"
            ) { [self] in
                MenuItem("Mounted Volumes...") {
                    appState.openMountedVolumesWindow()
                }
                MenuItem("Mount Current Volume in Finder", enabled: canMountActive) {
                    appState.mountFocusedSessionInFinder()
                }
                if !mounted.isEmpty {
                    Separator()
                    ForEachIndex(0..<min(8, mounted.count)) { i in
                        let entry = mounted[i]
                        MenuItem(entry.name) {
                            appState.fskitService.revealInFinder(entry)
                        }
                    }
                }
                Separator()
                MenuItem("Finder Settings...") {
                    appState.openFinderIntegrationWindow()
                }
            }

            SameLine(spacing: 0)

            // 3. AppleShare & Print Sharing (AFP 2.x Server + Virtual LaserWriter)
            let sharing = appState.fileSharingService
            let printing = appState.printSharingService
            let sharingToggle = Binding<Bool>(
                get: { sharing.isRunning },
                set: { _ in }
            )
            let printingToggle = Binding<Bool>(
                get: { printing.isRunning },
                set: { _ in }
            )
            let canToggleAppleShare = sharing.isRunning || (!sharing.isStarting && !sharing.volumes.isEmpty)
            let printInterfaces = appState.printSharingInterfaces
            let canTogglePrinting = printing.isRunning || (!printing.isStarting && !printInterfaces.isEmpty && printing.currentOutputMode != nil)
            PlatinumBevelButton(
                "tb_filesharing",
                icon: icons.appleShare32,
                size: btnSize,
                toggled: sharing.isRunning || printing.isRunning,
                tooltip: (sharing.isRunning || printing.isRunning) ? "AppleShare & Printing (Running)" : "AppleShare & Printing"
            ) { [self] in
                MenuItem("AppleShare", selected: sharingToggle, enabled: canToggleAppleShare) {
                    if sharing.isRunning {
                        sharing.stop()
                    } else {
                        let iface = sharing.selectedInterface.isEmpty ? appState.selectedInterfaceName : sharing.selectedInterface
                        sharing.start(
                            availableInterfaces: appState.availableInterfaces,
                            useXPC: appState.shouldUseHelper(forInterface: iface)
                        )
                    }
                }
                MenuItem("AppleShare Activity...") {
                    appState.openAppleShareActivityWindow()
                }
                MenuItem("AppleShare Settings...") {
                    appState.openAppleShareSettingsWindow()
                }
                Separator()
                MenuItem("Virtual LaserWriter", selected: printingToggle, enabled: canTogglePrinting) {
                    if printing.isRunning {
                        printing.stop()
                    } else {
                        let iface = (!printing.selectedInterface.isEmpty && printInterfaces.contains(printing.selectedInterface))
                            ? printing.selectedInterface
                            : (appState.selectedInterfaceName.isEmpty ? (printInterfaces.first ?? "") : appState.selectedInterfaceName)
                        printing.start(
                            availableInterfaces: printInterfaces,
                            useXPC: appState.shouldUseHelper(forInterface: iface)
                        )
                    }
                }
                MenuItem("Printing Settings...") {
                    appState.openPrintingSettingsWindow()
                }
                Separator()
                MenuItem("MacIP Gateway Settings...") {
                    appState.openMacIPSettingsWindow()
                }
            }

            SameLine(spacing: 0)

            // 4. Peers (Serverless P2P Trusted Peers + pending-request badge)
            let p2p = appState.p2pService
            let p2pSnap = p2p.snapshot
            let pendingCount = p2pSnap.pendingRequestCount
            let peersTooltip: String = {
                if pendingCount > 0 {
                    return "Peers (\(PlatinumForm.plural(pendingCount, "Pending Request")))"
                }
                if p2pSnap.isRunning {
                    return "Peers (\(PlatinumForm.plural(p2pSnap.onlineTrustedCount, "Online")))"
                }
                return "Peers"
            }()
            PlatinumBevelButton(
                "tb_peers",
                icon: icons.peers32,
                size: btnSize,
                toggled: appState.showPeers || p2pSnap.isRunning,
                badgeCount: pendingCount,
                tooltip: peersTooltip
            ) { [self] in
                MenuItem("Open Peers...") {
                    appState.openPeersWindow(tab: 0)
                }
                if pendingCount > 0 {
                    MenuItem("Pending Requests (\(pendingCount))...") {
                        appState.openPeersWindow(tab: 1)
                    }
                }
                Separator()
                MenuItem("Copy My Peer Code") {
                    p2p.copyMyPeerCode()
                }
                MenuItem("Create Invite Link...") {
                    appState.openPeersWindow(tab: 0)
                    p2p.openCreateInviteModal()
                }
                Separator()
                ForEachIndex(PeerVisibility.allCases.indices) { vi in
                    let vis = PeerVisibility.allCases[vi]
                    let isSel = Binding<Bool>(get: { p2pSnap.visibility == vis }, set: { _ in })
                    MenuItem("Visibility: \(vis.displayLabel)", selected: isSel) {
                        p2p.setVisibility(vis)
                    }
                }
                let onlineTrusted = p2pSnap.trustedPeers.filter { p2pSnap.connectionStates[$0.peerID]?.isConnected == true }
                if !onlineTrusted.isEmpty {
                    Separator()
                    ForEachIndex(0..<min(6, onlineTrusted.count)) { pi in
                        let peer = onlineTrusted[pi]
                        MenuItem("Browse \(peer.displayName)") {
                            appState.openChooserForP2PPeer(peerID: peer.peerID, displayName: peer.displayName)
                        }
                    }
                }
            }

            SameLine(spacing: 0)

            // 5. Network Utilities & Settings
            let router = appState.routerService
            PlatinumBevelButton(
                "tb_utilities",
                icon: icons.appleTalk32,
                size: btnSize,
                toggled: appState.showAppleTalkTools || appState.showAppleTalkRouter || appState.showHelperMonitor || router.isRunning,
                tooltip: router.isRunning ? "Network Utilities (Router Running)" : "Network Utilities"
            ) { [self] in
                MenuItem("AppleTalk Tools...") {
                    appState.openAppleTalkToolsWindow()
                }
                MenuItem("AppleTalk Router...") {
                    appState.openAppleTalkRouterWindow()
                }
                MenuItem("Helper Monitor...") {
                    appState.openHelperMonitorWindow()
                }
                Separator()
                MenuItem("AppleTalk Settings...") {
                    appState.openAppleTalkSettingsWindow()
                }
            }
        }
        .styleVar(ImGuiStyleVar(ImGuiStyleVar_WindowPadding.rawValue), ImVec2(4, 4))
    }
}
