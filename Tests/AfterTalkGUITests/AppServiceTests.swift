// AppServiceTests.swift
// AfterTalkGUITests

import AfterTalkClient
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("The list of the app's services")
struct AppServiceTests {
    @Test("The toolbar has all services in this order, and three are pinned at first")
    func toolbar() async throws {
        try await keepingSettings {
            let app = AppState()
            #expect(app.toolbarServices.map(\.button.id) == [
                "appleShare", "printing", "peers", "proxy", "router", "macIP", "time", "chat", "netBoot", "dialIn", "mcp",
            ])
            #expect(app.defaultPinnedToolbarServices == [.appleShare, .printing, .peers])
        }
    }

    @Test("The toolbar shows pinned services, and others while they are on or need attention")
    func visibleServices() async throws {
        try await keepingSettings {
            let app = AppState()
            app.pinnedToolbarServices = [.printing]
            @MainActor func shown() -> [String] { app.visibleToolbarServices.map(\.service.button.id) }
            #expect(shown() == ["printing"])
            app.timeServerService.isRunning = true
            app.netBootService.isStarting = true
            app.arapService.errorMessage = "No modem."
            #expect(shown() == ["printing", "time", "netBoot", "dialIn"])
        }
    }

    @Test("The alert on quitting names the running services")
    func quitAlert() async throws {
        try await keepingSettings {
            let app = AppState()
            #expect(app.activeBackgroundServiceNames == [])
            app.fileSharingService.isRunning = true
            app.printSharingService.isAirPrintRunning = true
            app.retroProxyService.isTLSRunning = true
            app.timeServerService.isStarting = true
            // Peer Sharing and MCP need no permission to stop.
            app.mcpService.isListening = true
            #expect(app.activeBackgroundServiceNames == ["AppleShare", "AirPrint Bridge", "Retro Proxy"])
            #expect(app.p2pService.nameInQuitAlert == nil)
        }
    }

    @Test("The Setup Assistant pins the services that it turned on")
    func setupAssistant() async throws {
        try await keepingSettings {
            let app = AppState()
            @MainActor func pinned(_ draft: SetupWizardDraft) -> [String] {
                app.toolbarServices.filter { $0.isOn(in: draft) }.map(\.button.id)
            }
            var draft = SetupWizardDefaults.makeRecommendedDraft(hostName: "Quadra 800")
            #expect(pinned(draft) == ["appleShare", "printing", "peers", "proxy", "chat", "mcp"])
            draft.enableHTTPProxy = false
            #expect(!pinned(draft).contains("proxy"))
            draft.enableTLSBridge = true
            draft.enableRouter = true
            draft.enableMacIPGateway = true
            draft.enableTimeServer = true
            draft.enableNetBootServer = true
            draft.enableARAPServer = true
            #expect(pinned(draft) == app.toolbarServices.map(\.button.id))
        }
    }

    @Test("Quitting stops every service, and they are on again the next time")
    func quitting() async throws {
        try await keepingSettings {
            let app = AppState()
            app.timeServerService.autoStart = true
            app.timeServerService.isRunning = true
            app.netBootService.autoStart = true
            app.netBootService.isStarting = true
            app.stopServicesForQuitting()
            #expect(app.services.allSatisfy { !$0.isRunning && !$0.isStarting })
            #expect(app.timeServerService.autoStart && app.netBootService.autoStart)
        }
    }

    @Test("Every activity window opens, closes and has its own name")
    func activityWindows() async throws {
        try await keepingSettings {
            let app = AppState(isInteractiveMockMode: true)
            let windows = app.activityServices.map(\.activityWindow)
            #expect(windows.map(\.name) == [
                "appleshare_activity", "backup_activity", "printers", "p2p_activity", "retro_proxy_log", "router_activity",
                "time_activity", "chat_activity", "netboot_activity", "arap_activity", "mcp_activity",
            ])
            let names = windows.flatMap { [$0.name] + $0.otherNames }
            #expect(Set(names).count == names.count)
            for service in app.activityServices {
                let window = service.activityWindow
                app.openActivityWindow(of: service)
                app._focusedWindow = .activity(window)
                #expect(app.openWindows.contains { $0.title == window.title && $0.id == app.focusedWindowID })
                #expect(app.hasAnyUtilityWindowOpen)
                app.closeCurrentWindow()
                #expect(!window.isOpen && app._focusedWindow == nil)
            }
        }
    }
}
