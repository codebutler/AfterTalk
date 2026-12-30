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
        saved: Bool = true, accounts: [String] = []
    ) -> SavedServer {
        SavedServer(
            name: "Quadra", transportType: transport, host: "quadra", port: 548, interface: interface,
            isGuest: username.isEmpty, username: username, lastVolume: "",
            hasSavedPassword: saved, savedAccounts: accounts
        )
    }

    /// An empty store in a new folder.
    private func makeStore() throws -> SavedServerStore {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return SavedServerStore(
            fileURL: folder.appendingPathComponent("servers.json"), passwords: vault.slots
        )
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

    @Test("A password that could not be saved is not recorded")
    func lockedStore() throws {
        let store = try makeStore()
        vault.lock(true)
        store.save(server: server("alice"), password: "one", volumePassword: nil)
        #expect(store.servers[0].savedAccounts.isEmpty)
        #expect(vault.slots.password(for: store.servers[0]) == nil)
    }

    @Test("A backup target uses the password of its own account")
    func backupTargets() {
        let alice = server("alice")
        let key = alice.key
        vault.entries = [alice.passwordAccount: "one"]
        #expect(vault.slots.password(forLinked: job("alice", key: key)) == "one")

        #expect(vault.slots.password(forLinked: job("bob", key: key)) == nil)
        #expect(vault.slots.store("two", forLinked: job("bob", key: key)))
        #expect(vault.slots.password(forLinked: job("bob", key: key)) == "two")
        #expect(vault.slots.password(for: alice) == "one")

        vault.slots.forgetOwnPassword(of: job("bob", key: key))
        #expect(vault.entries == [alice.passwordAccount: "one"])
    }
}
