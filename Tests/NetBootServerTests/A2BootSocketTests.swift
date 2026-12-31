// A2BootSocketTests.swift
// NetBootServerTests
//
// The address, names and socket of the Apple II boot server on a transport that the test controls.

import AppleTalkCore
import Foundation
import NetBootServer
import TestSupport
import Testing

@Suite("Socket of the Apple II boot server", .timeLimit(.minutes(1)))
struct A2BootSocketTests {
    private static let mac = AppleTalkAddress(network: 42, node: 7, socket: 130)

    private func datagram(to destination: AppleTalkAddress, type: UInt8, _ payload: Data) -> AppleTalkDatagram {
        AppleTalkDatagram(
            sourceNet: Self.mac.network, sourceNode: Self.mac.node, sourceSocket: Self.mac.socket,
            destinationNet: destination.network, destinationNode: destination.node, destinationSocket: destination.socket,
            protocolType: type, payload: payload
        )
    }

    /// What a router sends to every node of network 42 for a lookup in one of its zones (*Inside
    /// AppleTalk, 2nd Ed.*, Ch. 8 p. 8-20).
    private func forwardedLookup() throws -> AppleTalkDatagram {
        let lookup = NBPBuilder.lookupPacket(object: "=", type: "=", zone: "*", id: 9, address: Self.mac)
        return datagram(
            to: AppleTalkAddress(network: 42, node: 0, socket: NBPConstants.nisSocket),
            type: DDPConstants.protocolNBP, try #require(NBPBuilder.rewriteFunction(lookup, to: NBPConstants.fwdReq))
        )
    }

    /// The names in the first reply after the `count` replies that are there already.
    private func names(on link: FakeLink, after count: Int = 0) async -> [NBPTuple] {
        #expect(await eventually { await link.sent(type: DDPConstants.protocolNBP).count > count })
        return await link.sent(type: DDPConstants.protocolNBP).dropFirst(count).flatMap { NBPParser.parseLookupReply($0.payload) }
    }

    @Test("A network number learned after the start is used for names, the address and reads")
    func lateNetworkNumber() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 0, node: 9, socket: 0))
        let kind = A2BootFileKind.proDOS16BootBlocks
        let block = Data(repeating: 0x5A, count: A2BootConstants.blockSize)
        let server = A2BootServer(
            io: link, interface: "fake", configuration: A2BootConfiguration(isEnabled: true),
            preloadedStore: A2BootBlockStore(files: [kind: block])
        )
        let socket = A2BootConstants.defaultSocket
        #expect(try await server.start() == AppleTalkAddress(network: 0, node: 9, socket: socket))

        await link.become(network: 42, node: 9)
        link.deliver(try forwardedLookup())
        let found = await names(on: link)
        #expect(!found.isEmpty)
        #expect(found.allSatisfy { $0.network == 42 && $0.node == 9 && $0.socket == socket })
        let address = AppleTalkAddress(network: 42, node: 9, socket: socket)
        #expect(await server.listeningAddress == address)

        link.deliver(datagram(to: address, type: DDPConstants.protocolATP, ATPPacketBuilder.requestPacket(
            transactionID: 5, userBytes: ATPHeader.userBytes(kind.rawValue, 0, 0, 0), payload: Data(),
            exactlyOnce: false, bitmap: ATPPacketBuilder.bitmapSingle
        )))
        #expect(await eventually { await !link.sent(type: DDPConstants.protocolATP).isEmpty })
        let reply = try #require(await link.sent(type: DDPConstants.protocolATP).first)
        #expect(reply.socket == socket)
        #expect(reply.destination == Self.mac)
        #expect(reply.payload.suffix(block.count) == block)

        await server.stop()
        #expect(await server.listeningAddress == nil)
        #expect(await link.closes == 1)
    }

    @Test("Loading the boot files again replaces the names")
    func reload() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let blocks = Data(count: A2BootConstants.blockSize)
        let server = A2BootServer(
            io: link, interface: "fake",
            configuration: A2BootConfiguration(isEnabled: true, bootDirectory: URL(fileURLWithPath: "/nonexistent")),
            preloadedStore: A2BootBlockStore(files: [.proDOS16BootBlocks: blocks, .appleIIeBootBlocks: blocks])
        )
        _ = try await server.start()
        link.deliver(try forwardedLookup())
        #expect(await names(on: link).count == 2)

        // The folder is gone, so no file is left to offer.
        await server.reloadBootFiles()
        link.deliver(try forwardedLookup())
        link.deliver(datagram(
            to: AppleTalkAddress(network: 42, node: 9, socket: 4), type: DDPConstants.protocolAEP, Data([1, 0xAB])
        ))
        // The ping comes after the lookup, so a name reply would be there by now.
        #expect(await eventually { await !link.sent(type: DDPConstants.protocolAEP).isEmpty })
        #expect(await link.sent(type: DDPConstants.protocolNBP).count == 1)
        await server.stop()
    }

    @Test("Stopping during the start closes the transport, and the server can be started again")
    func stopDuringStart() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        await link.holdOpen()
        let server = A2BootServer(
            io: link, interface: "fake", configuration: A2BootConfiguration(isEnabled: true),
            preloadedStore: A2BootBlockStore(files: [.proDOS16BootBlocks: Data(count: A2BootConstants.blockSize)])
        )
        let start = Task { try await server.start() }
        #expect(await eventually { await link.isOpening })
        let stop = Task { await server.stop() }
        try await Task.sleep(for: .milliseconds(20))
        await link.finishOpen()
        await stop.value
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(await link.closes == 1)

        _ = try await server.start()
        link.deliver(try forwardedLookup())
        #expect(await !names(on: link).isEmpty)
        await server.stop()
        #expect(await link.closes == 2)
    }
}
