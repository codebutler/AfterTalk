// SavedServerFileTests.swift
// AfterTalkGUITests

import Foundation
import Testing
@testable import AfterTalkGUI

@Suite("Saved server file")
struct SavedServerFileTests {
    private func server(_ index: Int) -> SavedServer {
        SavedServer(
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
}
