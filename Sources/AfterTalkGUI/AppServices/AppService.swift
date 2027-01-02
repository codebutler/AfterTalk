// AppService.swift
// AfterTalkGUI
//
// What every service of the app has in common. To add a service, let its class conform to `SettingsService`,
// `ActivityService` and `ToolbarService`, as they apply, in a file of this folder and add it to
// `AppState.makeServices()`. What AI assistants can do with it is `MCPService`, in `MCP/AppServices`.

import AfterTalkClient
import CImGui
import Foundation
import SwiftImGui

/// A service that the app runs, such as AppleShare. It describes itself here for all parts of the app
/// that show, start or stop services.
///
/// The daemon has the same idea in `ManagedService`.
@MainActor
protocol AppService: AnyObject {
    var isRunning: Bool { get }
    var isStarting: Bool { get }
    var hasError: Bool { get }

    /// The number of things that wait for the user, such as requests.
    var pendingCount: Int { get }

    /// The name in the alert that asks before the app quits. Nil if the app needs no permission to stop
    /// this service.
    var nameInQuitAlert: String? { get }

    /// Whether other services use this one. It then starts before them and stops after them.
    var isUsedByOthers: Bool { get }

    /// Starts the service if it ran when the app was last used.
    func startAtLaunch(in app: AppState)

    /// Stops the service because the app quits. It is on again when the app is opened the next time.
    func stopForQuitting()
}

extension AppService {
    var pendingCount: Int { 0 }
    var isUsedByOthers: Bool { false }
}

/// A service with a button on the toolbar and a line in the menu of the menu bar icon.
@MainActor
protocol ToolbarService: SettingsService {
    /// Its names there.
    var button: ToolbarServiceButton { get }
    var icon: ServiceIcon { get }

    /// Whether the settings are complete enough to start.
    func canStart(in app: AppState) -> Bool

    func start(in app: AppState)

    /// Stops the service, also while it is starting.
    ///
    /// - Parameter persistStop: Whether it stays off when the app is opened the next time.
    func stop(persistStop: Bool)

    /// What its menu on the toolbar has below the line that turns it on and off.
    @UIBuilder func menuItems(in app: AppState) -> Void

    /// Whether the user turned the service on in the Setup Assistant.
    func isOn(in draft: SetupWizardDraft) -> Bool
}

extension ToolbarService {
    var nameInQuitAlert: String? { button.menuTitle }
    func stopForQuitting() { stop(persistStop: false) }

    /// Starts the service, or stops it if it runs or is starting.
    func toggle(in app: AppState) {
        if isRunning || isStarting {
            stop(persistStop: true)
        } else {
            start(in: app)
        }
    }

    func runtimeState(in app: AppState) -> ToolbarServiceRuntimeState {
        ToolbarServiceRuntimeState(
            isRunning: isRunning,
            isStarting: isStarting,
            hasError: hasError,
            pendingBadgeCount: pendingCount,
            canToggle: isRunning || isStarting || canStart(in: app)
        )
    }
}

/// The pictures of a service.
struct ServiceIcon {
    typealias Picture = KeyPath<SystemIconTextures, ImTextureID>

    /// 16 x 16.
    let small: Picture
    /// 32 x 32.
    let large: Picture
    /// 32 x 32, for a service that is off.
    let largeOff: Picture
}

extension AppState {
    /// Every service of the app. Those with a button on the toolbar are there in this order.
    func makeServices() -> [any AppService] {
        [
            fileSharingService,
            backupService,
            printSharingService,
            AirPrintAppService(printing: printSharingService),
            p2pService,
            retroProxyService,
            routerService,
            macIPGatewayService,
            timeServerService,
            chatRoomService,
            netBootService,
            arapService,
            mcpService,
            remoteManagementService,
        ]
    }

    /// The services in the order in which they start. They stop in the opposite order.
    private var servicesToStart: [any AppService] {
        services.filter(\.isUsedByOthers) + services.filter { !$0.isUsedByOthers }
    }

    /// Starts every service that was on when the app was last used.
    func startPersistedBackgroundServices() {
        if ProcessInfo.processInfo.environment["AFTERTALK_MOCK"] == "1"
            || CommandLine.arguments.contains("--mock") {
            return
        }
        if links.interfaces.isEmpty {
            refreshInterfaces()
        }
        for service in servicesToStart { service.startAtLaunch(in: self) }
    }

    func stopServicesForQuitting() {
        for service in servicesToStart.reversed() { service.stopForQuitting() }
    }

    /// The running services that stop when the app quits, as the user knows them.
    var activeBackgroundServiceNames: [String] {
        services.filter(\.isRunning).compactMap(\.nameInQuitAlert)
    }
}
