// PrintSharingService+AppService.swift
// AfterTalkGUI

import AfterTalkClient
import SwiftImGui

extension ToolbarServiceButton {
    static let printing = Self(id: "printing", toolbarLabel: "Virtual Printers", menuTitle: "Virtual Printers", isPinnedByDefault: true)
}

extension SettingsPane {
    static let printing = Self(rawValue: 3)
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
            app.openSettingsWindow(.printing)
        }
    }

    func prepareActivityWindow(in app: AppState) {
        if app.links.interfaces.isEmpty { app.refreshInterfaces() }
    }

    func activityScreen(in app: AppState) -> any Screen { PrintingActivityScreen(appState: app) }

    var settingsPane: SettingsPane { .printing }
    var settingsTitle: String { "Printing" }

    func prepareSettings(in app: AppState) {
        if app.links.interfaces.isEmpty { app.refreshInterfaces() }
        refreshCUPSPrinters()
    }

    @UIBuilder func settingsHeader(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderPrintingHeader(width: width)
    }

    @UIBuilder func settingsBody(in screen: SettingsScreen, width: Float) -> Void {
        screen.renderPrintingBody(width: width)
    }

    /// The page is also the one of the AirPrint bridge.
    var settingsStatus: StatusDot.State {
        if isAnyRunning { return .active }
        if isAnyStarting { return .caution }
        return hasAnyError ? .error : .inactive
    }

    func networkMenuItems(in app: AppState) -> [any MenuBarElement] {
        [
            activityMenuItem(in: app),
            MenuBarItem("LaserWriter Utility...") { app.openLaserWriterUtilityWindow() },
            settingsMenuItem(in: app),
        ]
    }
}
