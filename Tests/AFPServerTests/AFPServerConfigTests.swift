// AFPServerConfigTests.swift
// Tests for AFP server configuration types

import Testing
@testable import AFPServer

@Suite("AFP Server Config Tests")
struct AFPServerConfigTests {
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
        #expect(config.supportedVersions == ["AFPVersion 2.1", "AFPVersion 2.0"])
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
}
