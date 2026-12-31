// ServiceStartTests.swift
// AfterTalkDaemonTests
//
// Files and settings a service refuses to start with.

import AFPProtocol
import AFPServer
import AFPSession
import AppleTalkCore
import Foundation
import NetBootServer
import Shared
import Testing
@testable import AfterTalkDaemon

@Suite("Starting services")
struct ServiceStartTests {
    @Test("A TLS certificate that can't be used is reported, not replaced")
    func damagedCertificate() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tls-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let cert = folder.appendingPathComponent("cert.pem"), key = folder.appendingPathComponent("key.pem")
        func load() throws -> String {
            try SelfSignedTLSIdentity.loadOrCreate(certPath: cert, keyPath: key, commonName: "Test").sha256Fingerprint
        }

        let fingerprint = try load()
        #expect(try load() == fingerprint)
        let mode = try FileManager.default.attributesOfItem(atPath: key.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        let saved = try Data(contentsOf: key)
        try FileManager.default.removeItem(at: key)
        #expect(throws: DaemonError.self) { try load() }
        try saved.write(to: key)
        try Data("damaged".utf8).write(to: cert)
        #expect(throws: DaemonError.self) { try load() }
        // A key alone is left when making the pair was interrupted.
        try FileManager.default.removeItem(at: cert)
        let renewed = try load()
        #expect(renewed != fingerprint)
    }

    @Test("Print settings that name no known output are refused", arguments: [
        ["output_mode": "pfd"], ["output_mode": "cups"], ["output_mode": "cups", "cups_printer": ""],
    ])
    func unknownPrintOutput(settings: [String: String]) {
        #expect(throws: DaemonError.self) {
            try DaemonServiceConfigParser.parsePrintServer(settings.mapValues { .string($0) }, kind: "print_server")
        }
    }

    @Test("AFPServerService routes EtherTalk through XPC helper when useXPC is enabled")
    func afpServerServiceXPCIOFactory() throws {
        let etherTalkConfig = AFPServerConfig.build(
            serverName: "AfterTalk XPC Test",
            interface: "en0",
            enableAppleTalk: true,
            enableTCP: false
        )
        // Standalone preserves nil so ASPServer uses its default NIO AppleTalkIOAdapter.
        #expect(try AFPServerService.makeIOFactory(for: etherTalkConfig, useXPC: false) == nil)

        #if os(macOS)
        let xpcFactory = try #require(try AFPServerService.makeIOFactory(for: etherTalkConfig, useXPC: true))
        let xpcIO = try xpcFactory()
        #expect(xpcIO is XPCDDPDatagramIO)
        #expect(xpcIO.isSingleSocketBound)
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try AFPServerService.makeIOFactory(for: etherTalkConfig, useXPC: true)
        }
        #endif

        // TCP-only skips AppleTalk ioFactory in both modes.
        let tcpOnlyConfig = AFPServerConfig.build(
            serverName: "TCP Only",
            interface: "en0",
            enableAppleTalk: false,
            enableTCP: true
        )
        #expect(try AFPServerService.makeIOFactory(for: tcpOnlyConfig, useXPC: true) == nil)
        #expect(try AFPServerService.makeIOFactory(for: tcpOnlyConfig, useXPC: false) == nil)

        // LToUDP & TashTalk resolve their dedicated datagram services even in XPC mode.
        let ltoudpConfig = AFPServerConfig.build(
            serverName: "LToUDP AFP",
            interface: LToUDPConstants.interfaceString(),
            enableAppleTalk: true,
            enableTCP: false
        )
        let ltoudpFactory = try #require(try AFPServerService.makeIOFactory(for: ltoudpConfig, useXPC: true))
        #expect(try ltoudpFactory() is LToUDPService)

        let tashConfig = AFPServerConfig.build(
            serverName: "TashTalk AFP",
            interface: TashTalkConstants.interfaceString(device: "/dev/cu.usbserial-test"),
            enableAppleTalk: true,
            enableTCP: false
        )
        let tashFactory = try #require(try AFPServerService.makeIOFactory(for: tashConfig, useXPC: false))
        #expect(try tashFactory() is TashTalkService)
    }

    @Test("NetBootService wires AppleTalk IO factory according to daemon useXPC setting")
    func netBootServiceXPCIOFactory() throws {
        let dir = FileManager.default.temporaryDirectory
        let config = try NetBootServerConfiguration.build(
            enablePowerPCNetBoot: false,
            imagesDirectoryPath: dir.path,
            enableApple2: true,
            apple2BootDirectoryPath: dir.path,
            apple2Interface: "en0"
        )

        let standaloneFactory = NetBootService.makeAppleTalkIOFactory(
            for: config,
            useXPC: false,
            receiveInterface: "pktap"
        )
        let standalone = try standaloneFactory("en0")
        #expect(standalone.io is LocalAppleTalkService)
        #expect(standalone.interfaceSpec == "en0,pktap")

        let xpcFactory = NetBootService.makeAppleTalkIOFactory(
            for: config,
            useXPC: true,
            receiveInterface: "pktap"
        )
        #if os(macOS)
        let xpc = try xpcFactory("en0")
        #expect(xpc.io is XPCDDPDatagramIO)
        #expect(xpc.interfaceSpec == "en0")
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try xpcFactory("en0")
        }
        #endif
    }

    @Test("BackupService honors daemon useXPC setting when constructing its session opener")
    func backupServiceXPCSessionOpener() throws {
        _ = try BackupService.makeSessionOpener(useXPC: false, receiveInterface: nil)
        #if os(macOS)
        _ = try BackupService.makeSessionOpener(useXPC: true, receiveInterface: "pktap")
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try BackupService.makeSessionOpener(useXPC: true, receiveInterface: nil)
        }
        #endif
    }
}
