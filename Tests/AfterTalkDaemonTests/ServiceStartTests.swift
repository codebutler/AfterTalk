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
        let standaloneFactory = try AFPServerService.makeIOFactory(for: etherTalkConfig, useXPC: false)
        let standaloneIsNil = (standaloneFactory == nil)
        #expect(standaloneIsNil)

        #if os(macOS)
        guard let xpcFactory = try AFPServerService.makeIOFactory(for: etherTalkConfig, useXPC: true) else {
            Issue.record("Expected XPC ioFactory for macOS EtherTalk")
            return
        }
        let xpcIO = try xpcFactory()
        let xpcIsHelperIO = (xpcIO is XPCDDPDatagramIO)
        let xpcIsSingleSocket = xpcIO.isSingleSocketBound
        #expect(xpcIsHelperIO)
        #expect(xpcIsSingleSocket)
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try AFPServerService.makeIOFactory(for: etherTalkConfig, useXPC: true)
        }
        #endif

        // Explicit fixed EtherTalk node or network overrides are rejected upfront in XPC mode
        // (AfterTalkHelper acquires its address dynamically via AARP).
        let fixedNodeConfig = AFPServerConfig.build(
            serverName: "Fixed Node",
            interface: "en0",
            localNode: 42,
            enableAppleTalk: true,
            enableTCP: false
        )
        let fixedNodeStandaloneIsNil = (try AFPServerService.makeIOFactory(for: fixedNodeConfig, useXPC: false) == nil)
        #expect(fixedNodeStandaloneIsNil)
        #expect(throws: ServiceFactoryError.self) {
            _ = try AFPServerService.makeIOFactory(for: fixedNodeConfig, useXPC: true)
        }

        let fixedNetworkConfig = AFPServerConfig.build(
            serverName: "Fixed Network",
            interface: "en0",
            network: 100,
            enableAppleTalk: true,
            enableTCP: false
        )
        let fixedNetStandaloneIsNil = (try AFPServerService.makeIOFactory(for: fixedNetworkConfig, useXPC: false) == nil)
        #expect(fixedNetStandaloneIsNil)
        #expect(throws: ServiceFactoryError.self) {
            _ = try AFPServerService.makeIOFactory(for: fixedNetworkConfig, useXPC: true)
        }
        #expect(throws: ServiceFactoryError.self) {
            _ = try AFPServerService.makeIOFactory(
                for: etherTalkConfig,
                useXPC: true,
                explicitFixedNetwork: AFPServerConfig.Defaults.network
            )
        }

        // TCP-only skips AppleTalk ioFactory in both modes.
        let tcpOnlyConfig = AFPServerConfig.build(
            serverName: "TCP Only",
            interface: "en0",
            enableAppleTalk: false,
            enableTCP: true
        )
        let tcpOnlyXPCIsNil = (try AFPServerService.makeIOFactory(for: tcpOnlyConfig, useXPC: true) == nil)
        let tcpOnlyStandaloneIsNil = (try AFPServerService.makeIOFactory(for: tcpOnlyConfig, useXPC: false) == nil)
        #expect(tcpOnlyXPCIsNil)
        #expect(tcpOnlyStandaloneIsNil)

        // LToUDP & TashTalk resolve their dedicated datagram services even in XPC mode (and allow preferred localNode).
        let ltoudpConfig = AFPServerConfig.build(
            serverName: "LToUDP AFP",
            interface: LToUDPConstants.interfaceString(),
            localNode: 130,
            enableAppleTalk: true,
            enableTCP: false
        )
        guard let ltoudpFactory = try AFPServerService.makeIOFactory(for: ltoudpConfig, useXPC: true) else {
            Issue.record("Expected LToUDP ioFactory")
            return
        }
        let isLToUDP = (try ltoudpFactory() is LToUDPService)
        #expect(isLToUDP)

        let tashConfig = AFPServerConfig.build(
            serverName: "TashTalk AFP",
            interface: TashTalkConstants.interfaceString(device: "/dev/cu.usbserial-test"),
            localNode: 131,
            enableAppleTalk: true,
            enableTCP: false
        )
        guard let tashFactory = try AFPServerService.makeIOFactory(for: tashConfig, useXPC: false) else {
            Issue.record("Expected TashTalk ioFactory")
            return
        }
        let isTashTalk = (try tashFactory() is TashTalkService)
        #expect(isTashTalk)
    }

    @Test("NetBootService wires per-socket AppleTalk IO factory according to daemon useXPC setting")
    func netBootServiceXPCIOFactory() throws {
        let standaloneFactory = NetBootService.makeAppleTalkSocketIOFactory(
            useXPC: false,
            receiveInterface: "pktap"
        )
        let standalone = try standaloneFactory("en0", A2BootConstants.defaultSocket)
        let standaloneIsLocal = (standalone.io is LocalAppleTalkService)
        #expect(standaloneIsLocal)
        #expect(standalone.interfaceSpec == "en0,pktap")

        let xpcFactory = NetBootService.makeAppleTalkSocketIOFactory(
            useXPC: true,
            receiveInterface: "pktap"
        )
        #if os(macOS)
        let xpcA2 = try xpcFactory("en0", A2BootConstants.defaultSocket)
        let xpcAFP = try xpcFactory("en0", 250)
        let a2IsXPC = (xpcA2.io is XPCDDPDatagramIO)
        let afpIsXPC = (xpcAFP.io is XPCDDPDatagramIO)
        let distinctHandles = ((xpcA2.io as AnyObject) !== (xpcAFP.io as AnyObject))
        #expect(a2IsXPC)
        #expect(afpIsXPC)
        #expect(distinctHandles)
        #expect(xpcA2.interfaceSpec == "en0")
        #expect(xpcAFP.interfaceSpec == "en0")
        #else
        #expect(throws: ServiceFactoryError.self) {
            _ = try xpcFactory("en0", A2BootConstants.defaultSocket)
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
