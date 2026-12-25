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

@MainActor
struct ToolbarScreen: Screen {
    let appState: AppState

    private let windowFlags = ImGuiWindowFlags(
        ImGuiWindowFlags_NoResize.rawValue |
        ImGuiWindowFlags_NoCollapse.rawValue |
        ImGuiWindowFlags_NoDocking.rawValue |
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

            // 3. AppleShare (AFP 2.x Server)
            let sharing = appState.fileSharingService
            let sharingToggle = Binding<Bool>(
                get: { sharing.isRunning },
                set: { _ in }
            )
            let canToggleAppleShare = sharing.isRunning || (!sharing.isStarting && !sharing.volumes.isEmpty)
            PlatinumBevelButton(
                "tb_filesharing",
                icon: icons.appleShare32,
                size: btnSize,
                toggled: sharing.isRunning,
                tooltip: sharing.isRunning ? "AppleShare (Running)" : "AppleShare"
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
                Separator()
                MenuItem("AppleShare Settings...") {
                    appState.openAppleShareSettingsWindow()
                }
            }

            SameLine(spacing: 0)

            // 4. Network Utilities & Settings
            PlatinumBevelButton(
                "tb_utilities",
                icon: icons.appleTalk32,
                size: btnSize,
                toggled: appState.showAppleTalkTools || appState.showHelperMonitor,
                tooltip: "Network Utilities"
            ) { [self] in
                MenuItem("AppleTalk Tools...") {
                    appState.openAppleTalkToolsWindow()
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
