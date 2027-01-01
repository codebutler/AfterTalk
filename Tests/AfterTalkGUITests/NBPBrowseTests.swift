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

        let room = ChatServer(
            on: try .only(AppleTalkDatagramOpener.resolveTransport(interface: interface)),
            configuration: try ChatServerConfiguration(roomName: "Lounge")
        )
        try await room.start()
        while browser.chatRooms.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(browser.chatRooms.map(\.object) == ["Lounge"])
        browser.stop()
        await room.stop()
    }

    @Test("Only the interface that something else needs is not searched")
    func pause() async throws {
        let hub = try LoopbackUDPL2Hub()
        defer { hub.stop() }
        let used = "udp://127.0.0.1:\(hub.port)", other = "udp://127.0.0.1:\(hub.port)/"
        let browser = NBPBrowseService()
        browser.pause([used])
        browser.start(interfaces: [used, other], accessMode: .direct, helperWorking: false)
        #expect(!browser.isSearching(used))
        #expect(browser.isSearching(other))
        browser.pause([])
        #expect(browser.isSearching(used))
        browser.pause([used])
        #expect(!browser.isSearching(used))
        #expect(browser.isSearching(other))
        browser.stop()
        #expect(!browser.isSearching(other))
    }
}
