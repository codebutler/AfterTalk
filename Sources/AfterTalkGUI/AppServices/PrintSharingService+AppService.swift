// PrintSharingService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let printing = Self(id: "printing", toolbarLabel: "Virtual Printers", menuTitle: "Virtual Printers", isPinnedByDefault: true)
}

extension PrintSharingService: ToolbarService, ActivityService {
    var button: ToolbarServiceButton { .printing }
    var icon: ServiceIcon { ServiceIcon(small: \.laserWriter16, large: \.laserWriter32, largeOff: \.laserWriter32Disabled) }
    var hasError: Bool { !errorMessage.isEmpty }

    func canStart(in app: AppState) -> Bool { canStartVirtualPrinters }
    func start(in app: AppState) { start(on: app.serviceNetworks) }
    func startAtLaunch(in app: AppState) {
        if autoStart, !isRunning, !isStarting { start(in: app) }
    }

    func isOn(in draft: SetupWizardDraft) -> Bool { draft.enablePrinting }

    @UIBuilder func menuItems(in app: AppState) -> Void {
        MenuItem("Printing Activity...") {
            app.openActivityWindow(of: self)
        }
        MenuItem("LaserWriter Utility...") {
            app.openLaserWriterUtilityWindow()
        }
        Separator()
        MenuItem("Printing Settings...") {
            app.openPrintingSettingsWindow()
        }
    }

    func prepareActivityWindow(in app: AppState) {
        if app.links.interfaces.isEmpty { app.refreshInterfaces() }
    }

    func activityScreen(in app: AppState) -> any Screen { PrintingActivityScreen(appState: app) }
}
