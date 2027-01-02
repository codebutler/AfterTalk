// SavedPasswordStoreTests.swift
// AfterTalkClientTests
//
// The list of saved servers and the passwords that belong to it.

import Foundation
import Testing

@testable import AfterTalkClient

@Suite struct SavedPasswordStoreTests {

    private func withFolder(_ body: (URL, SavedPasswordStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-saved-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = EncryptedFileCredentialStore(vaultURL: dir.appendingPathComponent("credentials.enc"))
        try body(dir, SavedPasswordStore(vault: vault))
    }

    private let listJSON = """
        [{"name": 5},
         {"name":"Mac7","transportType":"ethertalk","host":"65280.226.254","port":548,"interface":"en0",
          "isGuest":false,"username":"anna","lastVolume":"Vol","hasSavedPassword":true,
          "savedAccounts":["anna"],"preferredReadOnly":false,"preferredOpenInFinder":false,
          "lastConnected":"2026-01-01T00:00:00Z"}]
        """

    @Test("Service and account names are the ones the desktop app uses")
    func names() {
        #expect(SavedPasswordStore.Service.login.rawValue == "com.codebutler.aftertalk.gui.login")
        #expect(SavedPasswordStore.Service.volume.rawValue == "com.codebutler.aftertalk.gui.volume")
        #expect(SavedPasswordStore.Service.ownService.rawValue == "com.codebutler.aftertalk.gui.service")
        #expect(SavedPasswordStore.Service.proxyVolume.rawValue == "com.codebutler.aftertalk.gui.proxy-volume")
        #expect(SavedPasswordStore.account(serverKey: "tcp://h:548", username: "anna") == "tcp://h:548#user=anna")
        #expect(SavedPasswordStore.vaultKey(service: .login, account: "a") == "com.codebutler.aftertalk.gui.login#a")
    }

    @Test("A saved password reads back, and an empty one deletes the entry")
    func saveLoadDelete() throws {
        try withFolder { _, store in
            #expect(store.load(.login, account: "a") == nil)
            #expect(store.save("one", .login, account: "a"))
            #expect(store.save("two", .login, account: "a"))
            #expect(store.load(.login, account: "a") == "two")
            #expect(store.load(.volume, account: "a") == nil)
            #expect(store.save("", .login, account: "a"))
            #expect(store.load(.login, account: "a") == nil)
            #expect(store.delete(.login, account: "a"))
        }
    }

    @Test("A password that could not be written is not reported as saved")
    func failedSave() throws {
        try withFolder { dir, store in
            // The vault cannot be read, so it cannot be changed either.
            try Data("not a vault".utf8).write(to: dir.appendingPathComponent("credentials.enc"))
            #expect(!store.save("one", .login, account: "a"))
        }
    }

    @Test("Each server gets the password of its own user, and an unreadable record is skipped")
    func listPasswords() throws {
        try withFolder { dir, store in
            let url = dir.appendingPathComponent("servers.json")
            try Data(listJSON.utf8).write(to: url)
            let key = "ethertalk://en0:0/mac7"
            #expect(store.save("other", .login, account: SavedPasswordStore.account(serverKey: key, username: "ben")))
            #expect(SavedServer.loadList(from: url, passwords: store).map(\.password) == [""])

            #expect(store.save("hers", .login, account: SavedPasswordStore.account(serverKey: key, username: "anna")))
            #expect(store.save("vol", .volume, account: key))
            let servers = SavedServer.loadList(from: url, passwords: store)
            #expect(servers.map(\.key) == [key])
            #expect(servers.map(\.password) == ["hers"])
            #expect(servers.map(\.volumePassword) == ["vol"])
            #expect(SavedServer.loadList(from: url, passwords: nil).map(\.password) == [""])

            let written = String(decoding: try JSONEncoder().encode(servers), as: UTF8.self)
            #expect(!written.contains("hers") && !written.contains("\"vol\""), "passwords are never encoded")
        }
    }
}

@Suite struct SavedServerLabelTests {

    private func server(name: String, transport: String, host: String, port: UInt16 = 548,
                        volume: String = "") -> SavedServer {
        SavedServer(
            name: name, transportType: transport, host: host, port: port, interface: nil,
            isGuest: false, username: "u", password: "", lastVolume: volume,
            volumePassword: "", lastConnected: Date())
    }

    @Test("Another Mac at the saved AppleTalk address is refused before the login")
    func replacedServer() throws {
        let saved = server(name: "Mac7", transport: "ltoudp", host: "0.12.250")
        try saved.requireName("mac7")
        #expect(throws: SavedServerReplaced.self) { try saved.requireName("Quadra") }
        // A TCP address is the user's own, and its entry may be named after the address.
        try server(name: "10.0.0.5", transport: "tcp", host: "10.0.0.5").requireName("Quadra")
    }

    @Test("A named server shows its name and how to reach it")
    func namedServer() {
        let label = server(name: "Mac7", transport: "ethertalk", host: "65280.226.251").listLabel
        #expect(label == "Mac7  (AT 65280.226.251)")
    }

    @Test("A server whose name is its address is not spelled twice")
    func nameEqualToAddress() {
        // A TCP server saved before it announced a name has the host as its
        // name, which read as "192.168.180.103  (192.168.180.103)".
        let label = server(
            name: "192.168.180.103", transport: "tcp", host: "192.168.180.103").listLabel
        #expect(label == "192.168.180.103")
    }

    @Test("A non-default port is shown")
    func nonDefaultPort() {
        let label = server(name: "Mac9", transport: "tcp", host: "10.0.0.9", port: 5480).listLabel
        #expect(label == "Mac9  (10.0.0.9:5480)")
    }

    @Test("The last volume is appended when there is one")
    func lastVolume() {
        let label = server(
            name: "Mac7", transport: "ethertalk", host: "65280.226.251", volume: "Docs").listLabel
        #expect(label == "Mac7  (AT 65280.226.251)  [Docs]")
        #expect(server(name: "Mac7", transport: "ethertalk", host: "1.2.3").listLabel
            .hasSuffix("]") == false)
    }
}
