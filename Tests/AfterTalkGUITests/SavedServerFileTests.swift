// SavedServerFileTests.swift
// AfterTalkGUITests

import AfterTalkClient
import Foundation
import Testing
@testable import AfterTalkGUI
import AppleTalkCore

@Suite("Saved server file")
struct SavedServerFileTests {
    private func server(_ index: Int) -> AfterTalkGUI.SavedServer {
        AfterTalkGUI.SavedServer(
            name: "Server \(index)", transportType: "tcp", host: "host\(index)", port: 548,
            interface: nil, isGuest: true, username: "", lastVolume: "",
            hasSavedPassword: false, lastConnected: Date(timeIntervalSince1970: Double(index))
        )
    }

    @Test("One unreadable entry does not lose the others")
    func lossyDecode() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let good = try encoder.encode(server(1))
        let json = Data("[{\"name\":7},".utf8) + good + Data("]".utf8)
        let decoded = SavedServerFile.decode(json)
        #expect(decoded.servers.map(\.host) == ["host1"])
        #expect(!decoded.isComplete)
        #expect(!SavedServerFile.decode(Data("not json".utf8)).isComplete)
        #expect(SavedServerFile.decode(Data("[]".utf8)).isComplete)
    }

    @Test("The least recently used servers are dropped, never the current one")
    func eviction() {
        let servers = (0..<22).map(server)
        let evicted = SavedServerFile.keysToEvict(from: servers, keeping: servers[0].key)
        #expect(evicted == [servers[1].key, servers[2].key])
        #expect(SavedServerFile.keysToEvict(from: Array(servers.prefix(20)), keeping: servers[0].key).isEmpty)
    }

    // How the app named servers before each kind of network had its own description.
    @Test("A saved server reads the same in menus, lists and settings", arguments: [
        ("tcp", "mac.example", nil, "Quadra — mac.example", "mac.example"),
        ("ltoudp", "1.2.250", "ltoudp://239.192.76.84:1954", "Quadra — LToUDP 1.2.250", "LToUDP 1.2.250"),
        ("aurp", "1.2.250", "aurp://router.example:387", "Quadra — AURP (router.example)", "AURP 1.2.250 via router.example"),
        ("tashtalk", "1.2.250", "tashtalk:///dev/ttyUSB0", "Quadra — TashTalk 1.2.250", "TashTalk 1.2.250"),
        ("ethertalk", "1.2.250", "p2p:B0B", "Quadra — AppleTalk (Peers)", "AppleTalk 1.2.250, Peer Sharing"),
        ("ethertalk", "1.2.250", "udp://127.0.0.1:1", "Quadra — AppleTalk (UDP Ethernet)", "AppleTalk 1.2.250 on udp://127.0.0.1:1"),
        ("ethertalk", "1.2.250", nil, "Quadra — AppleTalk 1.2.250", "AppleTalk 1.2.250"),
    ] as [(String, String, String?, String, String)])
    @MainActor
    func labels(transport: String, host: String, interface: String?, short: String, long: String) {
        let saved = AfterTalkGUI.SavedServer(
            name: "Quadra", transportType: transport, host: host, port: transport == "tcp" ? 548 : 0,
            interface: interface, isGuest: true, username: "", lastVolume: ""
        )
        #expect(PlatinumForm.formatSavedServer(saved) == short)
        #expect(saved.connectionDescription == long)
    }

    @Test("The commands and AI assistants find the password that the app saved", arguments: [
        ("tcp", nil), ("ethertalk", "en0"), ("ethertalk", "p2p:B0B"), ("aurp", "aurp://Router.example:387?localPort=4387"),
    ] as [(String, String?)])
    func sameKey(transport: String, interface: String?) throws {
        let saved = AfterTalkGUI.SavedServer(
            name: "Quadra", transportType: transport, host: "1.2.250", port: 548, interface: interface, zone: "Office",
            isGuest: true, username: "", lastVolume: ""
        )
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let shared = try decoder.decode(AfterTalkClient.SavedServer.self, from: encoder.encode(saved))
        #expect(shared.key == saved.key)
    }

    @Test("Servers saved by earlier versions are read, and can't lead to another network", arguments: [
        ("ltoudp", "239.192.76.84", "ltoudp://239.192.76.84:1954"), ("aurp", "router.example", "aurp://router.example:387"),
        ("tashtalk", "/dev/ttyUSB0", "tashtalk:///dev/ttyUSB0"), ("ltoudp", "", nil), ("aurp", "", nil),
        ("ethertalk", "ltoudp://239.192.76.84:1954", nil), ("carrier pigeon", "en0", nil),
    ] as [(String, String, String?)])
    func olderEntries(transport: String, interface: String, network: String?) {
        let saved = AfterTalkGUI.SavedServer(
            name: "Quadra", transportType: transport, host: "1.2.250", port: 1954, interface: interface,
            isGuest: true, username: "", lastVolume: ""
        )
        #expect(saved.link?.interface == network)
        #expect(!saved.isOn("en0"))
    }
}
