// ServiceStartTests.swift
// AfterTalkDaemonTests
//
// Files and settings a service refuses to start with.

import Foundation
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
