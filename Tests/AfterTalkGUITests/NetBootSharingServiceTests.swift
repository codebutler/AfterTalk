// NetBootSharingServiceTests.swift
// AfterTalkGUITests

import AFPSession
import AppleTalkCore
import Foundation
import Testing
@testable import AfterTalkGUI

@MainActor
@Suite("NetBoot sharing")
struct NetBootSharingServiceTests {
    @Test("Starting shows the bound ports, stopping forgets them")
    func startAndStop() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("netboot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // Starting saves the settings.
        let key = NetBootSharingService.settings.key
        let savedSettings = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(savedSettings, forKey: key) }

        let netBoot = NetBootSharingService()
        netBoot.imagesDirectory = folder.path
        netBoot.serverIPText = "127.0.0.1"
        netBoot.bindHost = "127.0.0.1"
        netBoot.tftpPortText = "0"
        netBoot.bsdpPortText = "0"
        netBoot.startAFPServer = false
        netBoot.enableNetBoot1 = false
        netBoot.enableApple2 = false

        for _ in 0..<2 {
            netBoot.start(on: .all(), allowEphemeralPort: true)
            #expect(netBoot.isStarting)
            try await wait { netBoot.isRunning && netBoot.boundTFTPPort != nil }
            #expect(netBoot.boundBSDPPort ?? 0 > 0)
            #expect(netBoot.activeCoordinator != nil)

            netBoot.stop(persistStop: false)
            #expect(!netBoot.isRunning)
            #expect(netBoot.boundTFTPPort == nil && netBoot.boundBSDPPort == nil)
            #expect(netBoot.activeCoordinator == nil)
        }
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Nothing happened for 20 seconds")
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
