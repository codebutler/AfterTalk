// GUIActionsTests.swift
// AfterTalkGUITests

import AfterTalkMCP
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
        #expect(!app.showTimeActivity)
        #expect(throws: AfterTalkMCPError.self) { try run("open_window") }
        #expect(throws: AfterTalkMCPError.self) { try run("no_such_action") }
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

    @Test("Actions on a window that is not open are errors", arguments: [
        "navigate", "select", "set_view", "quick_look", "browser.refresh", "remote_screenshot", "remote_record_start",
    ])
    func missingWindow(action: String) {
        #expect(throws: AfterTalkMCPError.self) { try run(action) }
    }
}
