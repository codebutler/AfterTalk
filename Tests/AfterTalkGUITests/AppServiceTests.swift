// AppServiceTests.swift
// AfterTalkGUITests

import AfterTalkClient
import AfterTalkMCP
import MCP
import SwiftImGui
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

    @Test("Every page of Settings has its number, and a name of its own")
    func settingsPages() async throws {
        try await keepingSettings {
            let app = AppState(isInteractiveMockMode: true)
            let pages = app.settingsServices.map { ($0.settingsTitle, Int($0.settingsPane.rawValue)) }
            #expect(Dictionary(uniqueKeysWithValues: pages) == [
                "AppleShare": 2, "Printing": 3, "MacIP": 4, "Time": 5, "Proxy": 6, "NetBoot": 7, "Dial-In": 8, "MCP": 10,
                "Peers": 11, "Router": 12, "Backups": 13, "Remote": 14, "Chat": 15,
            ])
            for service in app.settingsServices {
                app.openSettingsWindow(service.settingsPane)
                #expect(app.showSettings && app.selectedSettingsPane == service.settingsPane)
            }
        }
    }

    @Test("The light of a page tells whether its service runs, starts or failed")
    func settingsStatus() async throws {
        try await keepingSettings {
            let app = AppState()
            let time = app.timeServerService
            #expect(time.settingsStatus == .inactive)
            time.errorMessage = "No port."
            #expect(time.settingsStatus == .error)
            time.isStarting = true
            #expect(time.settingsStatus == .caution)
            time.isRunning = true
            #expect(time.settingsStatus == .active)
            app.printSharingService.isAirPrintRunning = true
            #expect(app.printSharingService.settingsStatus == .active)
            let backups = app.backupService
            backups.isSchedulerRunning = true
            #expect(backups.settingsStatus == .active)
            backups.overdueCount = 2
            #expect(backups.settingsStatus == .error && backups.pendingCount == 2)
        }
    }

    @Test("The Network menu has the commands of all services")
    func networkMenu() async throws {
        try await keepingSettings {
            let app = AppState(isInteractiveMockMode: true)
            let items = app.networkMenuServices.flatMap { $0.networkMenuItems(in: app) }.compactMap { $0 as? MenuBarItem }
            #expect(items.map(\.title) == [
                "AppleShare Activity...", "Backups Settings...", "Backup Activity...", "Printing Activity...",
                "LaserWriter Utility...", "Printing Settings...", "MacIP Settings...", "Time Settings...", "Time Activity...",
                "Lobby", "Chat Room", "Chat Activity...", "Chat Settings...", "Retro Proxy Settings...", "Proxy Activity...",
                "NetBoot Settings...", "NetBoot Activity...", "Dial-In Settings...", "Dial-In Activity...",
                "Peers Settings...", "Peers Activity...", "Remote Management Settings...", "MCP Settings...", "MCP Activity...",
                "Router Settings...", "Router Activity...",
            ])
            #expect(Set(app.networkMenuServices.map(\.settingsPane)) == Set(app.settingsServices.map(\.settingsPane)))
            try #require(items.first { $0.title == "Retro Proxy Settings..." }).action()
            #expect(app.showSettings && app.selectedSettingsPane == .proxy)
        }
    }

    @Test("AI assistants find each service by its kind, and by other names of it")
    func assistants() async throws {
        try await keepingSettings {
            let app = AppState()
            let backend = GUIMCPBackend(appState: app, configuration: MCPConfiguration(allowedLocalRoots: []))
            func ids(_ kind: String?) async -> [String] {
                await backend.listServices(kind: kind).objectValue?["gui_services"]?.arrayValue?
                    .compactMap { $0.objectValue?["service_id"]?.stringValue } ?? []
            }
            #expect(Set(await ids(nil)) == [
                "gui:file_sharing", "gui:backup", "gui:print_sharing", "gui:airprint_bridge", "gui:router", "gui:macip",
                "gui:time_server", "gui:chat", "gui:netboot", "gui:retro_proxy", "gui:arap", "gui:packet_monitor",
            ])
            for (kind, id) in [
                ("afp_server", "gui:file_sharing"), ("File_Sharing", "gui:file_sharing"), ("lpr", "gui:print_sharing"),
                ("print", "gui:print_sharing"), ("airprint", "gui:airprint_bridge"), ("arap", "gui:arap"),
            ] {
                #expect(await ids(kind) == [id], "\(kind)")
            }
            #expect(await ids("p2p") == [])
            let state = try #require(GUIStateTree(app: app).value.objectValue?["services"]?.objectValue)
            #expect(Set(state.keys) == [
                "file_sharing", "backups", "print_sharing", "airprint_bridge", "router", "macip", "time_server", "chat",
                "netboot", "retro_proxy", "arap", "p2p",
            ])
            await backend.shutdown()
        }
    }
}
