// PrinterServerSocketTests.swift
// PAPProtocolTests
//
// The address, names and sockets of the printer servers on a transport that the test controls.

import AppleTalkCore
import Foundation
import TestSupport
import Testing
@testable import PAPProtocol

/// Any of the three servers, made through its public initializer.
private enum PrinterServer: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case pap, grayShare, multi

    struct Running: Sendable {
        let start: @Sendable () async throws -> AppleTalkAddress
        let address: @Sendable () async -> AppleTalkAddress?
        let stop: @Sendable () async -> Void
    }

    var testDescription: String { rawValue }

    static let papSocket: UInt8 = 200
    static let grayShareSocket: UInt8 = 201

    var listeningSocket: UInt8 { self == .grayShare ? Self.grayShareSocket : Self.papSocket }

    /// The NBP types that a lookup for everything finds, with the socket of each.
    var advertised: Set<String> {
        let pap = ["LaserWriter@200"], grayShare = ["ColorStyleWriter2400@201", "StyleWriter1200@201", "ColorStyleWriterPro@201", "StyleWriterII@201"]
        return switch self {
        case .pap: Set(pap)
        case .grayShare: Set(grayShare)
        case .multi: Set(pap + grayShare)
        }
    }

    func make(on link: FakeLink, ownsIO: Bool = true) -> Running {
        let pap = PAPServerConfiguration(printerName: "Laser", slsSocket: Self.papSocket)
        let style = PAPServerConfiguration(printerName: "Style", printerType: .styleWriter, slsSocket: Self.grayShareSocket)
        switch self {
        case .pap:
            let server = PAPServer(io: link, interface: "fake", ownsIO: ownsIO, configuration: pap)
            return Running(
                start: { try await server.start() }, address: { await server.listeningAddress }, stop: { await server.stop() }
            )
        case .grayShare:
            let server = GrayShareServer(
                io: link, interface: "fake", ownsIO: ownsIO, configuration: GrayShareServerConfiguration(from: style)
            )
            return Running(
                start: { try await server.start() }, address: { await server.listeningAddress }, stop: { await server.stop() }
            )
        case .multi:
            let server = PAPMultiPrinterServer(io: link, interface: "fake", ownsIO: ownsIO, configurations: [pap, style])
            return Running(
                start: { try #require(await server.start().first).address },
                address: { await server.listeningPrinters.first?.address },
                stop: { await server.stop() }
            )
        }
    }

    /// A packet that the server answers from its listening socket: `SendStatus`, or an ADSP open request.
    func request() throws -> (type: UInt8, payload: Data) {
        guard self == .grayShare else { return (PAPConstants.ddpProtocolType, PAPWire.buildSendStatus(transactionID: 7)) }
        let open = ADSPPacket.open(
            code: .openRequest, sourceConnID: 42, firstByteSeq: 0, nextRecvSeq: 0, recvWindow: 4096,
            parameters: ADSPOpenParameters()
        )
        return (ADSPConstants.ddpType, try ADSPWire.encode(open))
    }
}

@Suite("Sockets of the printer servers", .timeLimit(.minutes(1)))
struct PrinterServerSocketTests {
    private static let mac = AppleTalkAddress(network: 42, node: 7, socket: 130)

    private func datagram(to destination: AppleTalkAddress, type: UInt8, _ payload: Data) -> AppleTalkDatagram {
        AppleTalkDatagram(
            sourceNet: Self.mac.network, sourceNode: Self.mac.node, sourceSocket: Self.mac.socket,
            destinationNet: destination.network, destinationNode: destination.node, destinationSocket: destination.socket,
            protocolType: type, payload: payload
        )
    }

    /// What a router sends to every node of `network` for a lookup in one of its zones (*Inside
    /// AppleTalk, 2nd Ed.*, Ch. 8 p. 8-20).
    private func forwardedLookup(to network: UInt16) throws -> AppleTalkDatagram {
        let lookup = NBPBuilder.lookupPacket(object: "=", type: "=", zone: "*", id: 9, address: Self.mac)
        return datagram(
            to: AppleTalkAddress(network: network, node: 0, socket: NBPConstants.nisSocket),
            type: DDPConstants.protocolNBP, try #require(NBPBuilder.rewriteFunction(lookup, to: NBPConstants.fwdReq))
        )
    }

    /// The tuples of the first name reply.
    private func names(on link: FakeLink) async -> [NBPTuple] {
        #expect(await eventually { await !link.sent(type: DDPConstants.protocolNBP).isEmpty })
        return await link.sent(type: DDPConstants.protocolNBP).flatMap { NBPParser.parseLookupReply($0.payload) }
    }

    @Test("A network number learned after the start is used for names, the address and requests", arguments: PrinterServer.allCases)
    fileprivate func lateNetworkNumber(kind: PrinterServer) async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 0, node: 9, socket: 0))
        let server = kind.make(on: link)
        #expect(try await server.start() == AppleTalkAddress(network: 0, node: 9, socket: kind.listeningSocket))

        await link.become(network: 42, node: 9)
        link.deliver(try forwardedLookup(to: 42))
        let found = await names(on: link)
        #expect(Set(found.map { "\($0.type)@\($0.socket)" }) == kind.advertised)
        #expect(found.allSatisfy { $0.network == 42 && $0.node == 9 })
        #expect(await server.address() == AppleTalkAddress(network: 42, node: 9, socket: kind.listeningSocket))

        // TashTalk can change its node number too.
        await link.become(network: 42, node: 10)
        let request = try kind.request()
        link.deliver(datagram(
            to: AppleTalkAddress(network: 42, node: 10, socket: kind.listeningSocket), type: request.type, request.payload
        ))
        #expect(await eventually { await !link.sent(type: request.type).isEmpty })
        #expect(await link.sent(type: request.type).first?.socket == kind.listeningSocket)
        #expect(await link.sent(type: request.type).first?.destination == Self.mac)
        #expect(await server.address()?.node == 10)
        await server.stop()
        #expect(await server.address() == nil)
    }

    @Test("A packet for the same node number on another network is not answered", arguments: PrinterServer.allCases)
    fileprivate func otherNetwork(kind: PrinterServer) async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let server = kind.make(on: link)
        let address = try await server.start()
        let request = try kind.request()
        link.deliver(datagram(
            to: AppleTalkAddress(network: 43, node: 9, socket: address.socket), type: request.type, request.payload
        ))
        // The names are answered after it, so an answer to it would have been sent by then or soon after.
        link.deliver(try forwardedLookup(to: 42))
        _ = await names(on: link)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await link.sent(type: request.type).isEmpty)
        link.deliver(datagram(to: address, type: request.type, request.payload))
        #expect(await eventually { await !link.sent(type: request.type).isEmpty })
        await server.stop()
    }

    @Test("Stopping during the start closes the transport, and the server can be started again", arguments: PrinterServer.allCases)
    fileprivate func stopDuringStart(kind: PrinterServer) async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        await link.holdOpen()
        let server = kind.make(on: link)
        let start = Task { try await server.start() }
        #expect(await eventually { await link.isOpening })
        let stop = Task { await server.stop() }
        try await Task.sleep(for: .milliseconds(20))
        await link.finishOpen()
        await stop.value
        await #expect(throws: CancellationError.self) { try await start.value }
        #expect(await link.closes == 1)

        _ = try await server.start()
        link.deliver(try forwardedLookup(to: 42))
        #expect(Set(await names(on: link).map { "\($0.type)@\($0.socket)" }) == kind.advertised)
        await server.stop()
        #expect(await link.opens == 2)
        #expect(await link.closes == 2)
    }

    @Test("A transport that the caller opened stays open", arguments: PrinterServer.allCases)
    fileprivate func borrowedTransport(kind: PrinterServer) async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 0))
        let server = kind.make(on: link, ownsIO: false)
        _ = try await server.start()
        await server.stop()
        #expect(await link.opens == 0)
        #expect(await link.closes == 0)
    }

    @Test("When one printer cannot start, none does and the transport is closed")
    func allOrNone() async throws {
        let link = FakeLink(address: AppleTalkAddress(network: 42, node: 9, socket: 200), singleSocket: true)
        let server = PAPMultiPrinterServer(io: link, interface: "fake", configurations: [
            PAPServerConfiguration(printerName: "One", slsSocket: 200),
            PAPServerConfiguration(printerName: "Two", slsSocket: 201),
        ])
        await #expect(throws: AppleTalkNodeError.noFreeSocket) { try await server.start() }
        #expect(await server.listeningPrinters.isEmpty)
        #expect(await link.closes == 1)
    }
}
