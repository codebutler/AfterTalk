// StatusBarController.swift
// AfterTalkGUI
//
// Owns the macOS menu bar item (NSStatusItem) / Linux system tray icon (SDL3 SDL_Tray)
// and builds its dynamic menu from live AppState.

import Foundation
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
        return decodeBundledIcon("appleTalk_32", isTemplate: false)
        #else
        return decodeBundledIcon("appleTalk_32", isTemplate: false)
        #endif
    }

    private static func decodeBundledIcon(_ name: String, isTemplate: Bool) -> TrayIcon? {
        guard let url = AppResources.bundle.url(forResource: name, withExtension: "png", subdirectory: "Icons"),
              let data = try? Data(contentsOf: url),
              let decoded = PlatformBridge.decodePNG(data) else {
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
        var items: [TrayMenuItem] = []

        // Quick window access
        items.append(.action(title: "Chooser...") {
            Application.activate()
            appState.openChooserWindow()
        })
        items.append(.action(title: "Server Address...") {
            Application.activate()
            appState.openServerAddressModal()
        })
        if !appState.savedServerStore.servers.isEmpty {
            let savedItems: [TrayMenuItem] = appState.savedServerStore.servers.prefix(12).map { saved in
                .action(title: PlatinumForm.formatSavedServer(saved)) {
                    Application.activate()
                    appState.connectSavedServer(saved)
                }
            }
            items.append(.submenu(title: "Saved Servers", items: savedItems))
        }
        items.append(.action(title: "Show Toolbar", isChecked: appState.showToolbar) {
            if appState.showToolbar {
                appState.showToolbar = false
            } else {
                Application.activate()
                appState.openToolbarWindow()
            }
        })

        // Mounted volumes
        items.append(.separator)
        items.append(.action(title: "Mounted Volumes...") {
            Application.activate()
            appState.openMountedVolumesWindow()
        })
        let mounted = appState.fskitService.mountedVolumes
        if !mounted.isEmpty {
            for entry in mounted.prefix(8) {
                items.append(.action(title: "  \(entry.name)") {
                    appState.fskitService.revealInFinder(entry)
                })
            }
        }

        // Background AppleTalk services (toggleable without stealing focus)
        items.append(.separator)

        let sharing = appState.fileSharingService
        let canToggleAppleShare = sharing.isRunning || (!sharing.isStarting && !sharing.volumes.isEmpty)
        items.append(.action(
            title: sharing.isStarting ? "AppleShare (Starting...)" : "AppleShare",
            isChecked: sharing.isRunning,
            isEnabled: canToggleAppleShare
        ) {
            if sharing.isRunning {
                sharing.stop()
            } else {
                let iface = sharing.selectedInterface.isEmpty ? appState.selectedInterfaceName : sharing.selectedInterface
                sharing.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )
            }
        })

        let printing = appState.printSharingService
        let printInterfaces = appState.printSharingInterfaces
        let canTogglePrinting = printing.isRunning || (!printing.isStarting && (!printInterfaces.isEmpty || printing.enableLPR) && printing.currentOutputMode != nil)
        items.append(.action(
            title: printing.isStarting ? "Virtual Printers (Starting...)" : "Virtual Printers",
            isChecked: printing.isRunning,
            isEnabled: canTogglePrinting
        ) {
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
        })

        let macip = appState.macIPGatewayService
        let macipInterfaces = appState.printSharingInterfaces
        let canToggleMacIP = macip.isRunning || (!macip.isStarting && !macipInterfaces.isEmpty && macip.parsedSubnet != nil && macip.parsedDNS != nil)
        items.append(.action(
            title: macip.isStarting ? "MacIP Gateway (Starting...)" : "MacIP Gateway",
            isChecked: macip.isRunning,
            isEnabled: canToggleMacIP
        ) {
            if macip.isRunning {
                macip.stop()
            } else {
                let iface = (!macip.selectedInterface.isEmpty && macipInterfaces.contains(macip.selectedInterface))
                    ? macip.selectedInterface
                    : (appState.selectedInterfaceName.isEmpty ? (macipInterfaces.first ?? "") : appState.selectedInterfaceName)
                macip.start(
                    availableInterfaces: macipInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )
            }
        })

        let router = appState.routerService
        let canToggleRouter = router.isRunning || !router.isStarting
        items.append(.action(
            title: router.isStarting ? "AppleTalk Router (Starting...)" : "AppleTalk Router",
            isChecked: router.isRunning,
            isEnabled: canToggleRouter
        ) {
            if router.isRunning {
                router.stop()
            } else {
                router.ensureDefaultPorts(defaultInterface: appState.selectedInterfaceName)
                router.start()
            }
        })

        // Network tools & utility windows
        items.append(.separator)
        items.append(.submenu(title: "Network & Tools", items: [
            .action(title: "AppleShare Activity...") {
                Application.activate()
                appState.openAppleShareActivityWindow()
            },
            .action(title: "Printing Activity...") {
                Application.activate()
                appState.openPrintersWindow()
            },
            .action(title: "AppleTalk Tools...") {
                Application.activate()
                appState.openAppleTalkToolsWindow()
            },
            .action(title: "Peers Activity...") {
                Application.activate()
                appState.openP2PActivityWindow()
            },
            .action(title: "Router Activity...") {
                Application.activate()
                appState.openRouterActivityWindow()
            },
            .action(title: "Helper Monitor...") {
                Application.activate()
                appState.openHelperMonitorWindow()
            },
            .separator,
            .action(title: "Bring All to Front") {
                Application.activate()
                Application.bringAllWindowsToFront()
            },
        ]))

        // Settings & Quit
        items.append(.separator)
        items.append(.action(title: "Setup Assistant...") {
            Application.activate()
            appState.openSetupWizard()
        })
        items.append(.action(title: "Settings...") {
            Application.activate()
            appState.openSettingsWindow()
        })
        items.append(.action(title: "Quit AfterTalk") {
            onQuit()
        })

        return items
    }
}
