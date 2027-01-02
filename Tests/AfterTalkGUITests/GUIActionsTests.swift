// GUIActionsTests.swift
// AfterTalkGUITests

import AfterTalkClient
import AfterTalkMCP
import Foundation
import MCP
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("MCP window state and actions")
struct GUIActionsTests {
    private let app = AppState(isInteractiveMockMode: true)

    private func run(_ action: String, _ params: [String: Value] = [:]) throws -> [String: Value] {
        try #require(try GUIActions(app, action: action, params: params).run().objectValue)
    }

    @Test("Opening and closing a window shows in the state")
    func windows() throws {
        #expect(try run("open_window", ["window": "time_activity"])["ok"] == true)
        #expect(GUIStateTree(app: app).value.objectValue?["windows"]?.objectValue?["time_activity"] == true)
        _ = try run("window.close", ["name": "Time_Activity"])
        #expect(!app.timeServerService.activityWindow.isOpen)
        #expect(throws: AfterTalkMCPError.self) { try run("open_window") }
        #expect(throws: AfterTalkMCPError.self) { try run("no_such_action") }
    }

    @Test("Closing names a window as opening does, and an unknown name closes nothing")
    func closingByName() throws {
        for (name, isOpen) in [
            ("helper_monitor", \AppState.showHelperMonitor), ("ppc", \.showProgramLinking), ("router_settings", \.showSettings),
            ("backups_settings", \.showSettings), ("network_inspector", \.showAppleTalkTools),
            ("check_for_updates", \.showUpdateDialog), ("network_map", \.showMainWindow), ("p2p_settings", \.showSettings),
        ] as [(String, ReferenceWritableKeyPath<AppState, Bool>)] {
            app[keyPath: isOpen] = true
            app.timeServerService.activityWindow.isOpen = true
            app._focusedWindow = .activity(app.timeServerService.activityWindow)
            _ = try run("close_window", ["window": .string(name)])
            #expect(!app[keyPath: isOpen], "\(name)")
            #expect(app.timeServerService.activityWindow.isOpen, "\(name) closed the front window")
        }
        #expect(throws: AfterTalkMCPError.self) { try run("close_window", ["window": "no_such_window"]) }
        #expect(throws: AfterTalkMCPError.self) { try run("open_window", ["window": "no_such_window"]) }
        #expect(app.timeServerService.activityWindow.isOpen)
        _ = try run("close_window")
        #expect(!app.timeServerService.activityWindow.isOpen)
    }

    @Test("A chat window is closed by its ID, and an unknown ID closes nothing")
    func chatWindows() throws {
        let service = app.chatRoomService
        let rooms = [UInt8(5), 6].map { node in
            ChatWindow(
                title: "Lounge",
                place: .network(
                    .init(object: "Lounge", type: "", zone: "*", network: 100, node: node, socket: 128, interface: "eth0")
                )
            )
        }
        service.windows = rooms
        app.showSettings = true
        #expect(throws: AfterTalkMCPError.self) { try run("close_window", ["window": "chat_room:none"]) }
        _ = try run("close_window", ["window": .string("chat_room:\(rooms[1].id.uuidString)")])
        #expect(rooms.map(\.isOpen) == [true, false])
        #expect(app.showSettings)
        #expect(throws: AfterTalkMCPError.self) {
            try run("open_window", ["window": .string("chat_room:\(rooms[1].id.uuidString)")])
        }
    }

    @Test("A second room with the same name gets a window of its own, a room that opened again does not")
    func roomsWithOneName() {
        let service = app.chatRoomService
        defer { service.leaveAllRooms() }
        func open(node: UInt8, interface: String) {
            service.open(
                .init(object: "Lounge", type: "", zone: "*", network: 100, node: node, socket: 128, interface: interface),
                defaultInterface: "none0", useXPC: { _ in false }
            )
        }
        open(node: 5, interface: "none0")
        open(node: 5, interface: "none0")
        #expect(service.windows.count == 1)
        open(node: 6, interface: "none1")
        #expect(service.windows.map(\.interface) == ["none0", "none1"])
        service.windows[0].end("The room is closed.")
        open(node: 7, interface: "none0")
        #expect(service.windows.map(\.room?.node) == [7, 6])
    }

    @Test("A Network Map node is found by its title, and an unknown one is an error")
    func mapNodes() throws {
        app.discovery.nbp.afpServers = [
            .init(object: "Quadra", type: "AFPServer", zone: "*", network: 100, node: 42, socket: 128, interface: "eth0"),
        ]
        let reply = try run("network_map.select_node", ["title": "quadra"])
        #expect(reply["node_id"]?.stringValue == app.networkMapState.selectedNodeID)
        #expect(app.networkMapState.selectedNodeID != nil)
        #expect(throws: AfterTalkMCPError.self) { try run("network_map.select_node", ["title": "Nobody"]) }
        #expect(try run("network_map.select_node")["node_id"] == .null)
        #expect(app.networkMapState.selectedNodeID == nil)
        #expect(throws: AfterTalkMCPError.self) { try run("network_map.open_inspector") }
        #expect(throws: AfterTalkMCPError.self) {
            try run("network_map.set_host_icon", ["title": "Quadra", "icon": "toaster"])
        }
    }

    @Test("An AI assistant can open the tunnels' item, and selecting a Mac inside opens what hides it")
    func mapNodeOpens() throws {
        app.seedNetworkMapRouters()
        let map = app.networkMapState
        defer { app.routerService.clearDemo() }
        #expect(try run("network_map.set_open", ["title": "aurp tunnels"])["open"] == .bool(true))
        #expect(app.buildNetworkMapSnapshot().node(withID: NetworkMapSnapshot.tunnelGroupNodeID)?.isOpen == true)
        #expect(throws: AfterTalkMCPError.self) { try run("network_map.set_open", ["title": "Cafe Server"]) }

        _ = try run("network_map.select_node", ["title": "Cafe Server"])
        let selected = try #require(map.selectedNodeID)
        #expect(!app.buildNetworkMapSnapshot().isHidden(selected))

        // Closing it again moves the selection out of it.
        _ = try run("network_map.set_open", ["title": "AURP Tunnels", "open": false])
        #expect(map.selectedNodeID == NetworkMapSnapshot.tunnelGroupNodeID)
    }

    @Test("The tunnels' item takes the user's name, and an empty one brings the first back")
    func tunnelGroupName() {
        app.seedNetworkMapRouters()
        defer { app.routerService.clearDemo() }
        func title() -> String? { app.buildNetworkMapSnapshot().node(withID: NetworkMapSnapshot.tunnelGroupNodeID)?.title }
        app.renameNetworkMapTunnelGroup(" GlobalTalk ")
        #expect(title() == "GlobalTalk")
        app.renameNetworkMapTunnelGroup("  ")
        #expect(title() == NetworkMapSnapshot.defaultTunnelGroupName)
    }

    @Test("Actions on a window that is not open are errors", arguments: [
        "navigate", "select", "set_view", "quick_look", "browser.refresh", "remote_screenshot", "remote_record_start",
    ])
    func missingWindow(action: String) {
        #expect(throws: AfterTalkMCPError.self) { try run(action) }
    }
}
