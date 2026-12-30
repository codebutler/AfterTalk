// PasswordSlotsTests.swift
// AfterTalkGUITests

import Foundation
import Synchronization
import Testing
import struct AfterTalkClient.AFPBackupJobConfig
import struct AfterTalkClient.AFPBackupTransportConfig
@testable import AfterTalkGUI

/// In-memory stand-in for the Keychain or vault. `isLocked` makes every save fail.
private final class MemoryVault: Sendable {
    private let state = Mutex<(entries: [String: String], isLocked: Bool)>(([:], false))

    var entries: [String: String] {
        get { state.withLock { $0.entries } }
        set { state.withLock { $0.entries = newValue } }
    }
    func lock(_ locked: Bool) { state.withLock { $0.isLocked = locked } }

    var slots: PasswordSlots {
        PasswordSlots(
            load: { account in self.state.withLock { $0.entries[account] } },
            save: { password, account in
                self.state.withLock {
                    guard !$0.isLocked else { return false }
                    $0.entries[account] = password
                    return true
                }
            },
            delete: { account in self.state.withLock { $0.entries[account] = nil } }
        )
    }
}

@Suite("Passwords of saved servers")
@MainActor
struct PasswordSlotsTests {
    private let vault = MemoryVault()

    private func server(
        _ username: String, transport: String = "tcp", interface: String? = nil,
        saved: Bool = true, accounts: [String]? = nil
    ) -> SavedServer {
        SavedServer(
            name: "Quadra", transportType: transport, host: "quadra", port: 548, interface: interface,
            isGuest: username.isEmpty, username: username, lastVolume: "",
            hasSavedPassword: saved, savedAccounts: accounts
        )
    }

    /// A store in a new folder, holding `servers` as an older version would have left them.
    private func makeStore(_ servers: [SavedServer] = []) throws -> SavedServerStore {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = SavedServerStore(
            fileURL: folder.appendingPathComponent("servers.json"), passwords: vault.slots
        )
        store.seedDemo(servers)
        return store
    }

    private func job(_ username: String, key: String) -> AFPBackupJobConfig {
        AFPBackupJobConfig(
            id: "job", name: "Quadra",
            transport: AFPBackupTransportConfig(host: "quadra", savedServerKey: key),
            isGuest: false, username: username, destinationPath: "/tmp/unused"
        )
    }

    @Test("Two accounts on one server keep their own passwords")
    func twoAccounts() throws {
        let store = try makeStore()
        store.save(server: server("alice"), password: "one", volumePassword: nil)
        store.save(server: server("bob"), password: "two", volumePassword: nil)

        #expect(vault.slots.password(for: server("alice")) == "one")
        #expect(vault.slots.password(for: server("bob")) == "two")
        #expect(store.servers.count == 1)
        #expect(store.servers[0].savedAccounts == ["alice", "bob"])

        store.save(server: server("bob", saved: false), password: nil, volumePassword: nil)
        #expect(vault.slots.password(for: server("alice")) == "one")
        #expect(store.servers[0].savedAccounts == ["alice"])

        store.remove(at: 0)
        #expect(vault.entries.isEmpty)
    }

    @Test("An old password moves to its account and the old entry is deleted")
    func migration() {
        let alice = server("alice")
        vault.entries = [alice.key: "old"]
        #expect(vault.slots.password(for: alice) == "old")
        #expect(vault.entries == [alice.passwordAccount: "old"])
        #expect(vault.slots.password(for: alice) == "old")
    }

    @Test("An old password that could not be moved is kept and still used")
    func failedMigration() throws {
        let alice = server("alice")
        vault.entries = [alice.key: "old"]
        vault.lock(true)
        #expect(vault.slots.password(for: alice) == "old")

        let store = try makeStore([alice])
        store.save(server: alice, password: "old", volumePassword: nil)
        #expect(vault.entries == [alice.key: "old"])
        #expect(vault.slots.password(for: store.servers[0]) == "old")

        // Another account must not be given the password that stayed behind.
        store.save(server: server("bob"), password: "two", volumePassword: nil)
        #expect(vault.entries == [alice.key: "old"])
        #expect(vault.slots.password(for: store.servers[0]) == nil)
    }

    @Test("Signing in as somebody else first moves the old password")
    func migrationOnAccountChange() throws {
        let alice = server("alice")
        vault.entries = [alice.key: "old"]
        let store = try makeStore([alice])
        store.save(server: server("bob"), password: "two", volumePassword: nil)
        #expect(vault.entries == [
            alice.passwordAccount: "old", server("bob").passwordAccount: "two"
        ])
    }

    @Test("An old name without an interface is read but not deleted")
    func sharedLegacyKey() {
        let onEn0 = server("alice", transport: "ethertalk", interface: "en0")
        let onEn1 = server("alice", transport: "ethertalk", interface: "en1")
        vault.entries = [onEn0.legacyKey: "old"]
        #expect(vault.slots.password(for: onEn0) == "old")
        #expect(vault.slots.password(for: onEn1) == "old")
    }

    @Test("servers.json from an older version loads without recorded accounts")
    func decodesOldFile() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let old = try encoder.encode([server("alice")])
        #expect(String(data: old, encoding: .utf8)?.contains("savedAccounts") == false)
        #expect(SavedServerFile.decode(old).servers.first?.savedAccounts == nil)
        let new = try encoder.encode([server("alice", accounts: ["alice"])])
        #expect(SavedServerFile.decode(new).servers.first?.savedAccounts == ["alice"])
    }

    @Test("A backup target uses the password of its own account")
    func backupTargets() {
        let alice = server("alice")
        let key = alice.key
        vault.entries = [alice.passwordAccount: "one", key: "old"]
        #expect(vault.slots.password(forLinked: job("alice", key: key)) == "one")

        // A target for another account keeps what it used before the old entry goes away.
        vault.slots.keepOldPassword(forLinked: job("bob", key: key))
        vault.slots.delete(key)
        #expect(vault.slots.password(forLinked: job("bob", key: key)) == "old")

        #expect(vault.slots.store("two", forLinked: job("bob", key: key)))
        #expect(vault.slots.password(forLinked: job("bob", key: key)) == "two")
        #expect(vault.slots.password(for: alice) == "one")

        vault.slots.forgetOwnPassword(of: job("bob", key: key))
        #expect(vault.entries == [alice.passwordAccount: "one"])
    }
}
