// ASPServerSocketTests.swift
// AFPServerTests
//
// The address, names and socket of the AppleTalk file server on a transport that the test controls.

import AppleTalkCore
import Foundation
import TestSupport
import Testing
@testable import AFPServer

@Suite("Socket of the AppleTalk file server", .timeLimit(.minutes(1)))
struct ASPServerSocketTests {
    private static let mac = AppleTalkAddress(network: 42, node: 7, socket: 130)
    private static let status = Data("status".utf8)

    private func datagram(to destination: AppleTalkAddress, type: UInt8, _ payload: Data) -> AppleTalkDatagram {
        AppleTalkDatagram(
            sourceNet: Self.mac.network, sourceNode: Self.mac.node, sourceSocket: Self.mac.socket,
            destinationNet: destination.network, destinationNode: destination.node, destinationSocket: destination.socket,
            protocolType: type, payload: payload
        )
    }

    private func getStatus(from address: AppleTalkAddress, transactionID: UInt16) -> AppleTalkDatagram {
        datagram(to: address, type: DDPConstants.protocolATP, ATPPacketBuilder.requestPacket(
            transactionID: transactionID, userBytes: UInt32(ASPConstants.functionGetStatus) << 24, payload: Data(),
            exactlyOnce: false, bitmap: 1
        ))
    }

    private func makeServer(on link: FakeLink) async throws -> ASPServer {
        // The daemon passes a node number for transports that need one. This one has its own.
        let server = try await ASPServer(name: "Files", interface: "fake", localNode: 1, ioFactory: { link })
        await server.setServerInfo(Self.status)
        await server.registerNBP(object: "Files")
        try await server.startListening()
        return server
    }

    @Test("A network number learned after the start is used for names and requests")
    func lateNetworkNumber() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 0, node: 9, socket: 0))
        let server = try await makeServer(on: link)

        await link.become(network: 42, node: 9)
        // What a router sends to every node of the network for a lookup in one of its zones
        // (Inside AppleTalk, 2nd Ed., Ch. 8 p. 8-20).
        let lookup = NBPBuilder.lookupPacket(object: "=", type: "AFPServer", zone: "*", id: 9, address: Self.mac)
        link.deliver(datagram(
            to: AppleTalkAddress(network: 42, node: 0, socket: NBPConstants.nisSocket),
            type: DDPConstants.protocolNBP, try #require(NBPBuilder.rewriteFunction(lookup, to: NBPConstants.fwdReq))
        ))
        #expect(await eventually { await !link.sent(type: DDPConstants.protocolNBP).isEmpty })
        let found = await link.sent(type: DDPConstants.protocolNBP).flatMap { NBPParser.parseLookupReply($0.payload) }
        #expect(found.map(\.object) == ["Files"])
        #expect(found.allSatisfy { $0.network == 42 && $0.node == 9 && $0.socket == 250 })

        link.deliver(getStatus(from: AppleTalkAddress(network: 42, node: 9, socket: 250), transactionID: 3))
        #expect(await eventually { await !link.sent(type: DDPConstants.protocolATP).isEmpty })
        let reply = try #require(await link.sent(type: DDPConstants.protocolATP).first)
        #expect(reply.socket == 250)
        #expect(reply.destination == Self.mac)
        #expect(reply.payload.suffix(Self.status.count) == Self.status)

        await server.stopListening()
        #expect(await link.closes == 1)
    }

    @Test("A packet for the same node number on another network is not answered")
    func otherNetwork() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let server = try await makeServer(on: link)
        link.deliver(getStatus(from: AppleTalkAddress(network: 43, node: 9, socket: 250), transactionID: 1))
        link.deliver(getStatus(from: AppleTalkAddress(network: 42, node: 9, socket: 250), transactionID: 2))
        #expect(await eventually { await !link.sent(type: DDPConstants.protocolATP).isEmpty })
        // Only the second request is answered.
        #expect(await link.sent(type: DDPConstants.protocolATP).map { $0.payload[$0.payload.startIndex + 3] } == [2])
        await server.stopListening()
    }
}
