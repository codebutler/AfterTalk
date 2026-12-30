// SavedServerStoreTests.swift
// AfterTalkClientTests
//
// Migration of saved passwords out of plaintext.
//
// Saved credentials used to sit in plaintext in servers.json, readable by any
// process running as the user. They now live in the Keychain, and an existing
// file has to be moved across on first load. The rule that matters: the file is
// only rewritten — which is what erases the plaintext — when every secret
// reached the Keychain. A partial failure must leave the file alone so the next
// launch can retry, because until the copy succeeds the plaintext is the only
// copy there is.
//
// These were previously untestable: the store lived in an executable target
// that no test target could import, and it talked to the real login keychain.

import Foundation
import Testing

@testable import AfterTalkClient

/// An in-memory stand-in for the Keychain, which can be told to fail.
private final class FakeCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    /// Server keys whose writes should fail.
    var failingKeys: Set<String> = []
    private(set) var writeCount = 0

    func set(_ password: String, serverKey: String, kind: CredentialKind) throws {
        try lock.withLock {
            if failingKeys.contains(serverKey) {
                throw NSError(
                    domain: "test", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "keychain refused"])
            }
            writeCount += 1
            if password.isEmpty {
                storage.removeValue(forKey: "\(serverKey)#\(kind.rawValue)")
            } else {
                storage["\(serverKey)#\(kind.rawValue)"] = password
            }
        }
    }

    func get(serverKey: String, kind: CredentialKind) -> String {
        lock.withLock { storage["\(serverKey)#\(kind.rawValue)"] ?? "" }
    }

    func removeAll(serverKey: String) throws {
        lock.withLock {
            for kind in CredentialKind.allCases {
                storage.removeValue(forKey: "\(serverKey)#\(kind.rawValue)")
            }
        }
    }
}

@MainActor
@Suite(.serialized) struct SavedServerStoreTests {

    private func makeFile(_ json: String) throws -> (url: URL, cleanup: () -> Void) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aftertalk-savedservers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("servers.json")
        try Data(json.utf8).write(to: url)
        return (url, { try? FileManager.default.removeItem(at: dir) })
    }

    /// A file in the old format, with the secrets inline.
    private func legacyJSON(count: Int = 1) -> String {
        let entries = (0..<count).map { index in
            """
            {"name":"Mac\(index)","transportType":"tcp","host":"10.0.0.\(index)","port":548,
             "isGuest":false,"username":"user\(index)","password":"secret\(index)",
             "lastVolume":"Vol","volumePassword":"volsecret\(index)",
             "lastConnected":"2026-01-01T00:00:00Z"}
            """
        }
        return "[\(entries.joined(separator: ","))]"
    }

    @Test("A plaintext password moves into the credential store")
    func migratesPlaintext() throws {
        let (url, cleanup) = try makeFile(legacyJSON())
        defer { cleanup() }

        let credentials = FakeCredentials()
        let store = SavedServerStore(fileURL: url, credentials: credentials)

        #expect(store.servers.count == 1)
        let key = store.servers[0].key
        #expect(credentials.get(serverKey: key, kind: .loginPassword) == "secret0")
        #expect(credentials.get(serverKey: key, kind: .volumePassword) == "volsecret0")
    }

    @Test("The file is rewritten without the plaintext once migration succeeds")
    func plaintextIsErased() throws {
        let (url, cleanup) = try makeFile(legacyJSON())
        defer { cleanup() }

        _ = SavedServerStore(fileURL: url, credentials: FakeCredentials())

        let rewritten = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        #expect(!rewritten.contains("secret0"))
        #expect(!rewritten.contains("volsecret0"))
        #expect(rewritten.contains("Mac0"), "the non-secret parts stay")
    }

    @Test("One unreadable server does not lose the others, and the original file is kept")
    func unreadableServer() throws {
        let (url, cleanup) = try makeFile("[{\"name\": 5}, " + legacyJSON().dropFirst())
        defer { cleanup() }

        let store = SavedServerStore(fileURL: url, credentials: FakeCredentials())
        #expect(store.servers.map(\.name) == ["Mac0"])
        let files = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(files.contains { $0.hasPrefix("servers.json.unreadable-") })
    }

    @Test("A failed migration leaves the plaintext alone rather than destroying it")
    func failureKeepsTheOnlyCopy() throws {
        let (url, cleanup) = try makeFile(legacyJSON())
        defer { cleanup() }

        let credentials = FakeCredentials()
        // Fail every write, as a locked or denied keychain would.
        credentials.failingKeys = ["*"]
        let before = try Data(contentsOf: url)

        // The key is derived from the record, so fail by key once it is known.
        let probe = SavedServerStore(fileURL: url, credentials: FakeCredentials())
        credentials.failingKeys = [probe.servers[0].key]
        try before.write(to: url)

        let store = SavedServerStore(fileURL: url, credentials: credentials)

        let after = try Data(contentsOf: url)
        #expect(after == before, "the file must not be rewritten when a secret did not move")
        #expect(String(decoding: after, as: UTF8.self).contains("secret0"))
        #expect(store.lastCredentialError != nil, "and the user has to be told")
    }

    @Test("A partial failure across several records still rewrites nothing")
    func partialFailureRewritesNothing() throws {
        let (url, cleanup) = try makeFile(legacyJSON(count: 3))
        defer { cleanup() }

        let probe = SavedServerStore(fileURL: url, credentials: FakeCredentials())
        let secondKey = probe.servers[1].key
        try Data(legacyJSON(count: 3).utf8).write(to: url)

        let credentials = FakeCredentials()
        credentials.failingKeys = [secondKey]
        _ = SavedServerStore(fileURL: url, credentials: credentials)

        let after = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        #expect(after.contains("secret0"), "one record failing keeps them all on disk")
        #expect(after.contains("secret2"))
    }

    @Test("A file already migrated is left as it is")
    func alreadyMigratedIsUntouched() throws {
        let json = """
            [{"name":"Mac0","transportType":"tcp","host":"10.0.0.1","port":548,
              "isGuest":false,"username":"user0","lastVolume":"Vol",
              "lastConnected":"2026-01-01T00:00:00Z"}]
            """
        let (url, cleanup) = try makeFile(json)
        defer { cleanup() }

        let credentials = FakeCredentials()
        let before = try Data(contentsOf: url)
        let store = SavedServerStore(fileURL: url, credentials: credentials)

        #expect(try Data(contentsOf: url) == before, "nothing to migrate, nothing to write")
        #expect(credentials.writeCount == 0)
        #expect(store.servers.count == 1)
    }

    @Test("Secrets are read back out of the credential store, not the file")
    func secretsComeFromTheStore() throws {
        let json = """
            [{"name":"Mac0","transportType":"tcp","host":"10.0.0.1","port":548,
              "isGuest":false,"username":"user0","lastVolume":"Vol",
              "lastConnected":"2026-01-01T00:00:00Z"}]
            """
        let (url, cleanup) = try makeFile(json)
        defer { cleanup() }

        let credentials = FakeCredentials()
        let probe = SavedServerStore(fileURL: url, credentials: credentials)
        try credentials.set("fromKeychain", serverKey: probe.servers[0].key, kind: .loginPassword)

        let reopened = SavedServerStore(fileURL: url, credentials: credentials)
        #expect(reopened.servers[0].password == "fromKeychain")
    }

    @Test("Saving reports a credential failure instead of pretending it worked")
    func saveReportsCredentialFailure() throws {
        let (url, cleanup) = try makeFile("[]")
        defer { cleanup() }

        let credentials = FakeCredentials()
        let store = SavedServerStore(fileURL: url, credentials: credentials)
        let server = SavedServer(
            name: "Mac9", transportType: "tcp", host: "10.0.0.9", port: 548, interface: nil,
            isGuest: false, username: "user", password: "pw", lastVolume: "Vol",
            volumePassword: "", lastConnected: Date())
        credentials.failingKeys = [server.key]

        store.save(server: server)

        #expect(store.lastCredentialError != nil)
        #expect(store.servers.count == 1, "the entry is still saved without its secret")
    }

    @Test("Removing a server clears its stored secrets")
    func removeClearsSecrets() throws {
        let (url, cleanup) = try makeFile(legacyJSON())
        defer { cleanup() }

        let credentials = FakeCredentials()
        let store = SavedServerStore(fileURL: url, credentials: credentials)
        let key = store.servers[0].key
        #expect(credentials.get(serverKey: key, kind: .loginPassword) == "secret0")

        store.remove(at: 0)
        #expect(credentials.get(serverKey: key, kind: .loginPassword) == "")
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
