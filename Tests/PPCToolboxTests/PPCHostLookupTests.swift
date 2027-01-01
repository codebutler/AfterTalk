// PPCHostLookupTests.swift
// PPCToolboxTests

import AppleTalkCore
import Foundation
import TestSupport
import Testing
@testable import PPCToolbox

/// Looking for Macs with Program Linking behind a router (*Inside AppleTalk, 2nd Ed.*, Ch. 7 and 8).
@Suite("Program Linking hosts in zones")
struct PPCHostLookupTests {
    /// As long as a zone's name can be.
    private let longZone = String(repeating: "Z", count: 32)

    /// A network with the zones Engineering, this computer's own, and Accounting.
    private func client() -> AppleTalkClient {
        let io = ScriptedDatagramIO { sent in
            // The router (Ch. 7 p. 7-9) passes lookups on to the zone that they name.
            guard let parsed = NBPParser.parseSingleTupleRequest(sent.payload),
                  let (network, name) = ["Engineering": (UInt16(100), "Quadra"), "Accounting": (400, "Archive Mac"),
                                      longZone: (500, "Archive Mac")][parsed.tuple.zone],
                  ["=", name].contains(parsed.tuple.object) else { return [] }
            return [AppleTalkDatagram(
                sourceNet: 100, sourceNode: 1, sourceSocket: NBPConstants.nisSocket,
                destinationNet: parsed.tuple.network, destinationNode: parsed.tuple.node,
                destinationSocket: parsed.tuple.socket, protocolType: DDPConstants.protocolNBP,
                payload: NBPBuilder.lookupReplyPacket(id: parsed.id, tuples: [NBPTuple(
                    network: network, node: 9, socket: 200, object: name, type: PPCConstants.nbpType, zone: "*"
                )])
            )]
        }
        let router = AppleTalkRouterInfo(
            address: AppleTalkAddress(network: 100, node: 1, socket: 0),
            networkRange: AppleTalkNetworkRange(start: 100, end: 105), isExtended: true, defaultZone: "Engineering"
        )
        return AppleTalkClient(
            io: io, interface: "test", address: AppleTalkAddress(network: 100, node: 5, socket: 0x91),
            discovery: AppleTalkZoneDiscoveryResult(
                router: router, myZone: "Engineering", zones: ["Accounting", "Engineering"]
            )
        )
    }

    @Test("A Mac is found in the zone that is given, or in any without one", arguments: [
        ("Archive Mac", "Accounting", true), ("Archive Mac", "*", true), ("Archive Mac", "Engineering", false),
        ("Quadra", "Engineering", true), ("Quadra", "", true),
        // Not the zone that has the first 32 characters as its name.
        ("Archive Mac", String(repeating: "Z", count: 33), false),
    ])
    func findsHost(name: String, zone: String, isFound: Bool) async throws {
        let address = try await PPCClient.findHost(
            name, zone: zone, using: client(), timeout: isFound ? .seconds(20) : .milliseconds(300)
        )
        #expect(address?.network == (isFound ? (name == "Quadra" ? 100 : 400) : nil))
    }

    @Test("Hosts are listed with their zones")
    func listsHosts() async throws {
        let all = try await PPCClient.discoverHosts(using: client(), timeout: .milliseconds(500))
        #expect(all.map { "\($0.name)@\($0.zone)" } == ["Archive Mac@Accounting", "Quadra@Engineering"])
        let one = try await PPCClient.discoverHosts(zone: "Accounting", using: client(), timeout: .milliseconds(500))
        #expect(one.map(\.name) == ["Archive Mac"])
        // `talk_discover` passes an empty zone on, which means no zone in particular.
        let client = client()
        let blank = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
            io: client.io, localAddress: client.address, replySocket: client.socket, router: client.router,
            zones: client.discovery.zones, targetZone: " ", timeout: .milliseconds(500)
        )
        #expect(blank.count == 2)
    }

    @Test("A connection that has only one socket uses it for everything")
    func anotherSocket() {
        #expect(client().anotherSocket(0x9A) == 0x9A)
        let helper = AppleTalkClient(
            io: OneSocketIO(), interface: "test", address: AppleTalkAddress(network: 100, node: 5, socket: 0x91)
        )
        #expect(helper.anotherSocket(0x9A) == 0x91)
    }

    @Test("The names of all zones are needed only to find a name without a zone")
    func setup() {
        #expect(PPCClient.clientSetup(host: "Quadra", zone: "*").zones == .all)
        #expect(PPCClient.clientSetup(host: "Quadra", zone: "Accounting").zones == .own)
        #expect(PPCClient.clientSetup(host: "1.9.200", zone: "*").zones == .own)
    }
}

/// A connection with one socket, as through the macOS helper.
private struct OneSocketIO: AppleTalkDatagramIO {
    var isSingleSocketBound: Bool { true }
    func open(interface: String, promiscuous: Bool) async throws {}
    func close() async {}
    func setLocalAddress(network: UInt16, node: UInt8) async throws {}
    func sendDDP(destination: AppleTalkAddress, sourceSocket: UInt8, protocolType: UInt8, payload: Data) async throws {}
    func readDDP() async throws -> AppleTalkDatagram? { nil }
}
