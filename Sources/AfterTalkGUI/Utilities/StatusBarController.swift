// StatusBarController.swift
// AfterTalkGUI
//
// Owns the macOS menu bar item (NSStatusItem) / Linux system tray icon (SDL3 SDL_Tray)
// and builds its flat section-header menu directly from live AppState.

import Foundation
import AfterTalkClient
import SwiftImGui

@MainActor
final class StatusBarController {
    private let appState: AppState
    private var tray: SystemTray?

    init(appState: AppState) {
        self.appState = appState
    }

    /// Creates and displays the menu bar (macOS) / system tray (Linux) icon.
    func start() {
        guard tray == nil else { return }
        guard let icon = Self.loadTrayIcon() else { return }
        tray = SystemTray(icon: icon, tooltip: "AfterTalk") { [weak self] in
            guard let self else { return [] }
            return Self.buildMenuItems(appState: self.appState) {
                Application.quit()
            }
        }
    }

    /// Removes the menu bar / system tray icon.
    func stop() {
        tray?.destroy()
        tray = nil
    }

    // MARK: - Icon Loading

    private static func loadTrayIcon() -> TrayIcon? {
        #if os(macOS)
        if let icon = decodeBundledIcon("menubar_36", isTemplate: true) {
            return icon
        }
        return decodeBundledIcon("aftertalk_32", isTemplate: false)
        #else
        if let icon = decodeBundledIcon("aftertalk_32", isTemplate: false) {
            return icon
        }
        return decodeBundledIcon("menubar_36", isTemplate: true)
        #endif
    }

    private static func decodeBundledIcon(_ name: String, isTemplate: Bool) -> TrayIcon? {
        guard let decoded = PlatformBridge.loadBundledIconRGBA(named: name) else {
            return nil
        }
        return TrayIcon(
            rgba: decoded.rgba,
            width: decoded.width,
            height: decoded.height,
            isTemplate: isTemplate
        )
    }

    // MARK: - Menu Construction

    static func buildMenuItems(
        appState: AppState,
        onQuit: @escaping @MainActor () -> Void
    ) -> [TrayMenuItem] {
        let savedServers = Array(appState.savedServerStore.servers.prefix(12))
        let mountedVolumes = Array(appState.fskitService.mountedVolumes.prefix(8))
        let serviceStates = appState.allToolbarServiceStates
        let visibleServices = ToolbarServiceButton.visibleServices(
            pinned: appState.pinnedToolbarServices,
            states: serviceStates
        )

        let showsCheckForUpdates: Bool = {
            #if AFTERTALK_MAC_APP_STORE
            return false
            #else
            return appState.updateService.showsUpdateUI
            #endif
        }()

        let snapshot = StatusBarMenuSnapshot(
            isCompactMode: appState.isMainWindowCompact,
            savedServers: savedServers.map {
                StatusBarMenuItemRef(id: $0.key, title: PlatinumForm.formatSavedServer($0))
            },
            mountedVolumes: mountedVolumes.map {
                StatusBarMenuItemRef(id: $0.id, title: $0.name)
            },
            visibleServices: visibleServices,
            serviceStates: serviceStates,
            supportsHelperDaemon: appState.mountLabels.supportsHelperDaemon && PlatformBridge.supportsPrivilegedHelper,
            showsCheckForUpdates: showsCheckForUpdates,
            canCheckForUpdates: PlatformBridge.supportsSoftwareUpdates
        )

        let descriptors = StatusBarMenuBuilder.buildDescriptors(from: snapshot)
        return descriptors.map { descriptor in
            switch descriptor {
            case .separator:
                return .separator

            case .sectionHeader(let title):
                return .sectionHeader(title: title)

            case .action(let id, let title, let isChecked, let isEnabled):
                return .action(title: title, isChecked: isChecked, isEnabled: isEnabled) {
                    switch id {
                    case .openChooser:
                        Application.activate()
                        appState.openChooserWindow()
                    case .openServerAddress:
                        Application.activate()
                        appState.openServerAddressModal()
                    case .toggleCompactMode:
                        Application.activate()
                        appState.toggleMainWindowCompactMode()
                    case .connectSavedServer(let index):
                        if index < savedServers.count {
                            Application.activate()
                            appState.connectSavedServer(savedServers[index])
                        }
                    case .openMountedVolumes:
                        Application.activate()
                        appState.openMountedVolumesWindow()
                    case .revealMountedVolume(let index):
                        if index < mountedVolumes.count {
                            appState.fskitService.revealInFinder(mountedVolumes[index])
                        }
                    case .toggleService(let service):
                        // Toggle background services without stealing window focus.
                        appState.toggleService(service)
                    case .openNetworkInspector:
                        Application.activate()
                        appState.openNetworkInspectorWindow()
                    case .openPacketMonitor:
                        Application.activate()
                        appState.openPacketMonitorWindow()
                    case .openProgramLinking:
                        Application.activate()
                        appState.openProgramLinkingWindow()
                    case .openHelperMonitor:
                        Application.activate()
                        appState.openHelperMonitorWindow()
                    case .bringAllToFront:
                        Application.activate()
                        Application.bringAllWindowsToFront()
                    case .openCustomizeToolbar:
                        Application.activate()
                        appState.openCustomizeToolbarDialog()
                    case .openSetupAssistant:
                        Application.activate()
                        appState.openSetupWizard()
                    case .openSettings:
                        Application.activate()
                        appState.openSettingsWindow()
                    case .checkForUpdates:
                        guard PlatformBridge.supportsSoftwareUpdates else { return }
                        Application.activate()
                        appState.checkForUpdates()
                    case .quit:
                        onQuit()
                    }
                }
            }
        }
    }
}
