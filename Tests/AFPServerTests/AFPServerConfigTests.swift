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

    @Test("AFPServerConfig.makeMutableCredentials enables supportsChangePassword for CLI/MCP --auth-user")
    func testMakeMutableCredentials() async throws {
        // Empty / nil username yields read-only guest-only config (no password change)
        let empty = AFPServerConfig.makeMutableCredentials(username: nil, password: "ignored")
        #expect(empty.users.isEmpty)
        #expect(empty.userStore == nil)
        let blank = AFPServerConfig.makeMutableCredentials(username: "   ", password: "ignored")
        #expect(blank.users.isEmpty)
        #expect(blank.userStore == nil)

        // Supplied --auth-user wires InMemoryAFPUserStore so FPGetSrvrInfo advertises supportsChangePassword
        let creds = AFPServerConfig.makeMutableCredentials(username: " testuser ", password: "aft12345")
        #expect(creds.users.count == 1)
        #expect(creds.users[0].username == "testuser")
        #expect(creds.users[0].password == "aft12345")
        let store = try #require(creds.userStore)

        let config = AFPServerConfig(
            serverName: "AfterTalk",
            enableAppleTalk: false,
            enableTCP: true,
            supportedUAMs: AFPServerUAM.allNames,
            allowGuest: true,
            users: creds.users,
            userStore: store
        )
        #expect(config.supportsPasswordChange == true)

        // Live password mutation persists in the backing InMemoryAFPUserStore
        try await store.updatePassword(username: "testuser", newPasswordBytes: Array("newpass1".utf8))
        let updated = try #require(await store.findUser(macRomanName: Array("TESTUSER".utf8)))
        #expect(updated.password == "newpass1")
    }
}
