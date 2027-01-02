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
        browser.selectedZone = "Far Away" // Of a router on another interface.

        let room = ChatServer(
            on: try .only(AppleTalkDatagramOpener.resolveTransport(interface: interface)),
            configuration: try ChatServerConfiguration(roomName: "Lounge")
        )
        try await room.start()
        while browser.chatRooms.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(browser.chatRooms.map(\.object) == ["Lounge"])
        #expect(browser.chatRooms.map(\.zone) == ["*"], "No router, so the zone is not known")
        #expect(browser.people(in: browser.chatRooms[0]) == nil, "Nobody looks at the list")
        browser.countsRoomPeople = { true }
        while browser.people(in: browser.chatRooms[0]) != 0 { try await Task.sleep(for: .milliseconds(20)) }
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

    @Test("Made-up names fill neither the list nor the room of others")
    func limits() {
        let browser = NBPBrowseService()
        func add(_ name: Int, network: UInt16 = 1, node: UInt8 = 1, link: String = "eth0") -> Bool {
            browser.add(
                DiscoveredServer(
                    object: "\(name)", type: "AFPServer", zone: "*", network: network, node: node, socket: 128, interface: link
                ),
                heardOn: "eth0"
            )
        }
        #expect((0..<100).filter { add($0) }.count == NBPBrowseService.maxEntriesPerNode)
        // What is known is only heard again.
        #expect(!add(0))
        // One peer, with as many nodes as it likes.
        #expect((0..<1_000).filter { add($0, node: UInt8(2 + $0 % 200), link: "p2p:a") }.count
            == NBPBrowseService.maxEntriesPerPeer)
        #expect(add(0, node: 2, link: "p2p:b"))
        let others = (0..<3_000).filter { add($0, network: UInt16(2 + $0 / 200), node: UInt8(1 + $0 % 200)) }.count
        #expect(NBPBrowseService.maxEntriesPerNode + NBPBrowseService.maxEntriesPerPeer + 1 + others
            == NBPBrowseService.maxEntries)
    }

    @Test("Only a few servers are asked at the same time, and all of them in the end")
    func probes() async {
        let probes = ServerProbes()
        let (gate, open) = AsyncStream<Void>.makeStream()
        let tasks = (0..<30).map { number in
            Task {
                await probes.run { () -> Int? in
                    for await _ in gate { break }
                    return number
                }
            }
        }
        while probes.running < ServerProbes.maxRunning { await Task.yield() }
        for _ in 0..<100 { await Task.yield() }
        #expect(probes.running == ServerProbes.maxRunning)
        tasks[29].cancel()
        open.finish()
        var answers: [Int?] = []
        for task in tasks { answers.append(await task.value) }
        #expect(answers.dropLast().compactMap { $0 } == Array(0..<29) && answers[29] == nil)
        #expect(probes.running == 0)
    }

    @Test("A server is asked only if it is the computer that announced it")
    func announcedAddress() async {
        #expect(await SLPAFPBrowser.isAddress("10.0.0.7", of: "10.0.0.7"))
        #expect(await !SLPAFPBrowser.isAddress("10.0.0.7", of: "10.0.0.8"))
    }
}
