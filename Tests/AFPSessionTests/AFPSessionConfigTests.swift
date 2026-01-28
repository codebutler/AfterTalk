// AFPSessionConfigTests.swift
// Tests for AFP session configuration types

import Testing
import Foundation
@testable import AFPSession
import Shared

@Suite("AFP Session Config Tests")
struct AFPSessionConfigTests {
    @Test("AFPSessionConfig TCP initialization")
    func testTCPConfig() {
        let config = AFPSessionConfig(
            transport: .tcp(host: "192.168.1.100", port: 548),
            username: "testuser",
            password: "testpass",
            initialVolume: "Documents"
        )

        if case .tcp(let host, let port) = config.transport {
            #expect(host == "192.168.1.100")
            #expect(port == 548)
        } else {
            Issue.record("Expected TCP transport")
        }

        #expect(config.username == "testuser")
        #expect(config.password == "testpass")
        #expect(config.initialVolume == "Documents")
        #expect(config.readOnly == false)
    }

    @Test("AFPSessionConfig EtherTalk initialization")
    func testEtherTalkConfig() {
        let config = AFPSessionConfig(
            transport: .etherTalk(interface: "en0"),
            username: nil,
            password: nil
        )

        if case .etherTalk(let interface) = config.transport {
            #expect(interface == "en0")
        } else {
            Issue.record("Expected EtherTalk transport")
        }

        #expect(config.username == nil)
        #expect(config.password == nil)
        #expect(config.initialVolume == nil)
    }

    @Test("AFPSessionConfig UDP initialization")
    func testUDPConfig() {
        let config = AFPSessionConfig(
            transport: .udp(bindAddress: "0.0.0.0", port: 1234),
            readOnly: true
        )

        if case .udp(let addr, let port) = config.transport {
            #expect(addr == "0.0.0.0")
            #expect(port == 1234)
        } else {
            Issue.record("Expected UDP transport")
        }

        #expect(config.readOnly == true)
    }
}

@Suite("Volume List Entry Tests")
struct VolumeListEntryTests {
    @Test("VolumeListEntry properties")
    func testProperties() {
        let entry = VolumeListEntry(name: "MyVolume", hasPassword: true)

        #expect(entry.name == "MyVolume")
        #expect(entry.hasPassword == true)
    }
}

@Suite("Downloaded File Tests")
struct DownloadedFileTests {
    @Test("DownloadedFile initialization")
    func testInitialization() {
        let dataFork = Data("Hello".utf8)
        let resourceFork = Data([0x00, 0x01, 0x02])

        let file = DownloadedFile(
            name: "test.txt",
            dataFork: dataFork,
            resourceFork: resourceFork,
            finderInfo: nil
        )

        #expect(file.name == "test.txt")
        #expect(file.dataFork == dataFork)
        #expect(file.resourceFork == resourceFork)
        #expect(file.finderInfo == nil)
    }
}

@Suite("AFP Session Error Tests")
struct AFPSessionErrorTests {
    @Test("Error descriptions")
    func testErrorDescriptions() {
        #expect(AFPSessionError.notConnected.errorDescription == "Not connected to server")
        #expect(AFPSessionError.notLoggedIn.errorDescription == "Not logged in")
        #expect(AFPSessionError.noVolumeOpen.errorDescription == "No volume is open")
        #expect(AFPSessionError.volumeNotOpen("Test").errorDescription == "Volume 'Test' is not open")
        #expect(AFPSessionError.notADirectory("foo").errorDescription == "Not a directory: foo")
        #expect(AFPSessionError.isADirectory("bar").errorDescription == "Is a directory: bar")
        #expect(AFPSessionError.fileNotFound("baz").errorDescription == "File not found: baz")
    }
}
