// AppleTalkServerLinkTests.swift
// AppleTalkCoreTests
//
// How a server gets its listening socket from a transport, a shared node or a socket it was handed.

import Foundation
import Testing
@testable import AppleTalkCore

@Suite("Where a server gets its socket", .timeLimit(.minutes(1)))
struct AppleTalkServerLinkTests {
    private func transport(probes: Int = 1, interval: Duration = .milliseconds(5)) -> LToUDPService {
        LToUDPService(
            isServerNode: true, preferredNode: 200, probeCount: probes, probeInterval: interval, bus: LToUDPPacketBus()
        )
    }

    @Test("A transport of its own is opened, closed and opened again")
    func ownTransport() async throws {
        let io = transport()
        let link = AppleTalkServerLink(io: io, interface: "ltoudp://link-test")
        for _ in 0..<2 {
            let socket = try await link.open(socket: 204)
            #expect(socket.boundAddress.node == 200)
            #expect(socket.boundAddress.socket == 204)
            await link.close(socket)
            await #expect(throws: AppleTalkIOError.deviceClosed) { try await socket.readDDP() }
        }
        // A socket number that can't be bound leaves nothing open.
        await #expect(throws: AppleTalkNodeError.invalidSocket(2)) { try await link.open(socket: 2) }
        await #expect(throws: AppleTalkIOError.self) {
            try await io.sendDDP(destination: .init(network: 0, node: 9, socket: 9), sourceSocket: 9, protocolType: 3, payload: Data())
        }
    }

    @Test("Closing ends an open that is still going on, and it can be opened again")
    func closeWhileOpening() async throws {
        let link = AppleTalkServerLink(io: transport(probes: 20, interval: .milliseconds(50)), interface: "ltoudp://link-test")
        let opening = Task { try await link.open(socket: 204) }
        try await Task.sleep(for: .milliseconds(100))
        await link.close(nil)
        await #expect(throws: (any Error).self) { try await opening.value }
        let socket = try await link.open(socket: 204)
        #expect(socket.boundAddress.socket == 204)
        await link.close(socket)
    }

    @Test("A shared node and a bound socket stay in use by others")
    func sharedAndBound() async throws {
        let host = AppleTalkSocketHost(io: transport(), interface: "ltoudp://link-test")
        try await host.start()
        let shared = AppleTalkServerLink.shared(host)
        let one = try await shared.open(socket: 204)
        let handed = AppleTalkServerLink(io: try host.openSocket(205), interface: "ignored")
        let two = try await handed.open(socket: 72)
        #expect(two.boundAddress.socket == 205)
        await shared.close(one)
        #expect(host.boundSockets == [205])
        await handed.close(two)
        #expect(host.boundSockets.isEmpty)
        #expect(host.address != nil)
        await host.stop()
    }
}
