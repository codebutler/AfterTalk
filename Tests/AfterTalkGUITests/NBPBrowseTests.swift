// NBPBrowseTests.swift
// AfterTalkGUITests

import AfterTalkChat
import AFPSession
import AppleTalkCore
import Foundation
import TestSupport
import Testing
@testable import AfterTalkGUI

/// What the Chooser finds on a network interface.
@MainActor
@Suite("Looking for services on AppleTalk", .timeLimit(.minutes(1)))
struct NBPBrowseTests {
    @Test("A room that opens later is found, although nothing else is sent on the network")
    func findsLater() async throws {
        let hub = try LoopbackUDPL2Hub()
        defer { hub.stop() }
        let interface = "udp://127.0.0.1:\(hub.port)"
        let browser = NBPBrowseService()
        browser.start(interfaces: [interface], accessMode: .direct, helperWorking: false)
        while browser.interfaceStatuses.first?.state != .browsing { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(1500))

        let io = try PlatformBridge.makeAppleTalkIO(
            interface: interface, useXPC: false, replySocket: 205, isServerNode: true
        ).io
        let room = ChatServer(io: io, interface: interface, configuration: try ChatServerConfiguration(roomName: "Lounge"))
        try await room.start()
        while browser.chatRooms.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(browser.chatRooms.map(\.object) == ["Lounge"])
        browser.stop()
        await room.stop()
        await io.close()
    }
}
