// AFPServerConfigTests.swift
// Tests for AFP server configuration types

import Testing
@testable import AFPServer

@Suite("AFP Server Config Tests")
struct AFPServerConfigTests {
    @Test("AFPServerConfig defaults localNode to 0 for collision-free routed address acquisition")
    func testDefaultLocalNodeAutoAcquires() {
        let config = AFPServerConfig(serverName: "AutoNodeServer")
        #expect(config.localNode == 0)
        #expect(config.network == 0xFF00)
    }

    @Test("AFPServerConfig initialization with defaults")
    func testConfigDefaults() {
        let config = AFPServerConfig(
            serverName: "TestServer",
            interface: "en0",
            localNode: 1
        )

        #expect(config.serverName == "TestServer")
        #expect(config.interface == "en0")
        #expect(config.localNode == 1)
        #expect(config.network == 0xFF00)
        #expect(config.machineType == "AfterTalk")
        #expect(config.supportedVersions == ["AFPVersion 2.1", "AFPVersion 2.0", "AFPVersion 1.1"])
        #expect(config.supportedUAMs == ["No User Authent"])
        #expect(config.serverFlags == 0x0009)
        #expect(config.allowGuest == true)
    }

    @Test("AFPServerConfig initialization with custom values")
    func testConfigCustomValues() {
        let config = AFPServerConfig(
            serverName: "CustomServer",
            interface: "eth0",
            localNode: 42,
            network: 0x1234,
            machineType: "CustomMac",
            supportedVersions: ["AFP2.3"],
            supportedUAMs: ["Cleartxt Passwrd"],
            serverFlags: 0x0003,
            allowGuest: false
        )

        #expect(config.serverName == "CustomServer")
        #expect(config.interface == "eth0")
        #expect(config.localNode == 42)
        #expect(config.network == 0x1234)
        #expect(config.machineType == "CustomMac")
        #expect(config.supportedVersions == ["AFP2.3"])
        #expect(config.supportedUAMs == ["Cleartxt Passwrd"])
        #expect(config.serverFlags == 0x0003)
        #expect(config.allowGuest == false)
    }

    @Test("AFPServerUser equality")
    func testUserEquality() {
        let user1 = AFPServerUser(username: "alice", password: "pass1")
        let user2 = AFPServerUser(username: "alice", password: "pass1")
        let user3 = AFPServerUser(username: "bob", password: "pass1")

        #expect(user1 == user2)
        #expect(user1 != user3)
    }

    @Test("AFPServerUser hash")
    func testUserHash() {
        let user1 = AFPServerUser(username: "alice", password: "pass1")
        let user2 = AFPServerUser(username: "alice", password: "pass1")

        var set = Set<AFPServerUser>()
        set.insert(user1)
        set.insert(user2)

        #expect(set.count == 1)
    }

    @Test("A new password is saved first, and can't be changed where it can't be saved")
    func savedPasswords() async throws {
        actor Saved {
            var passwords: [String] = []
            var fails = false
            func add(_ password: [UInt8]) throws {
                if fails { throw CancellationError() }
                passwords.append(String(decoding: password, as: UTF8.self))
            }
            func fail() { fails = true }
        }
        let users = AFPServerConfig.makeUsers(username: " testuser ", password: "aft12345")
        #expect(!AFPServerConfig.build(users: users).supportsPasswordChange)
        let fixed = AFPServerConfig.makeUsers(username: "testuser", password: "aft12345", canChangePassword: false)
        #expect(!AFPServerConfig.build(users: fixed, savePassword: { _, _ in }).supportsPasswordChange)

        let saved = Saved()
        let config = AFPServerConfig.build(users: users, savePassword: { _, password in try await saved.add(password) })
        #expect(config.supportsPasswordChange)
        let store = try #require(config.userStore)
        func current() async -> String? {
            let user = await store.findUser(macRomanName: Array("TESTUSER".utf8))
            return user?.password
        }

        try await store.updatePassword(username: "testuser", newPasswordBytes: Array("new\0\0\0\0\0".utf8))
        #expect(await saved.passwords == ["new"])
        #expect(await current()?.hasPrefix("new") == true)
        await #expect(throws: AFPVolumeError.self) {
            try await store.updatePassword(username: "testuser", newPasswordBytes: [UInt8](repeating: 0, count: 8))
        }
        // Two at once: the one saved last is the one that counts.
        async let first: Void = store.updatePassword(username: "testuser", newPasswordBytes: Array("one".utf8))
        async let second: Void = store.updatePassword(username: "testuser", newPasswordBytes: Array("two".utf8))
        _ = try await (first, second)
        let last = try #require(await saved.passwords.last)
        #expect(await current() == last)

        await saved.fail()
        await #expect(throws: CancellationError.self) {
            try await store.updatePassword(username: "testuser", newPasswordBytes: Array("other".utf8))
        }
        #expect(await current() == last)
    }
}
