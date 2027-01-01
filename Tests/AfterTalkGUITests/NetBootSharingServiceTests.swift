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

    @Test("Apple II AFP credential validation blocks missing/default credentials when Allow Guest is off")
    func apple2AFPCredentialValidation() {
        let netBoot = NetBootSharingService(persistsSettings: false)
        netBoot.enablePowerPCNetBoot = false
        netBoot.enableApple2 = true
        netBoot.apple2BootDirectory = "/tmp"
        netBoot.apple2SocketText = "3"
        netBoot.apple2EnableAFP = true

        // 1. Guest enabled with blank credentials -> valid (strictly Guest)
        netBoot.apple2AFPAllowGuest = true
        netBoot.apple2AFPUsername = ""
        netBoot.apple2AFPPassword = ""
        #expect(netBoot.apple2AFPCredentialValidationMessage == nil)
        #expect(netBoot.canStart == true)

        // 2. Guest disabled with blank credentials -> invalid
        netBoot.apple2AFPAllowGuest = false
        #expect(netBoot.apple2AFPCredentialValidationMessage != nil)
        #expect(netBoot.canStart == false)

        // 3. Guest disabled with built-in default (including case-folded & 8-byte NUL variants) -> invalid
        netBoot.apple2AFPUsername = "netboot"
        netBoot.apple2AFPPassword = "netboot"
        #expect(netBoot.apple2AFPCredentialValidationMessage != nil)
        #expect(netBoot.canStart == false)

        netBoot.apple2AFPUsername = "NetBoot"
        netBoot.apple2AFPPassword = "netboot\0extra"
        #expect(netBoot.apple2AFPCredentialValidationMessage != nil)
        #expect(netBoot.canStart == false)

        // 4. Non-MacRoman username (Japanese / emoji) -> invalid; accented MacRoman ("René") -> valid
        netBoot.apple2AFPUsername = "ユーザー"
        netBoot.apple2AFPPassword = "secret12"
        #expect(netBoot.apple2AFPCredentialValidationMessage?.contains("MacRoman") == true)
        #expect(netBoot.canStart == false)

        netBoot.apple2AFPUsername = "gs🍎"
        #expect(netBoot.apple2AFPCredentialValidationMessage?.contains("MacRoman") == true)
        #expect(netBoot.canStart == false)

        netBoot.apple2AFPUsername = "René"
        #expect(netBoot.apple2AFPCredentialValidationMessage == nil)
        #expect(netBoot.canStart == true)

        // 5. Guest disabled with custom username but empty password -> invalid
        netBoot.apple2AFPUsername = "iigsuser"
        netBoot.apple2AFPPassword = ""
        #expect(netBoot.apple2AFPCredentialValidationMessage != nil)
        #expect(netBoot.canStart == false)

        // 6. Guest disabled with custom non-default credentials -> valid
        netBoot.apple2AFPUsername = "iigsuser"
        netBoot.apple2AFPPassword = "secret12"
        #expect(netBoot.apple2AFPCredentialValidationMessage == nil)
        #expect(netBoot.canStart == true)

        // 7. Guest enabled with partial credentials -> invalid
        netBoot.apple2AFPAllowGuest = true
        netBoot.apple2AFPPassword = ""
        #expect(netBoot.apple2AFPCredentialValidationMessage != nil)
        #expect(netBoot.canStart == false)

        // 8. Disabling paired AFP clears credential requirement
        netBoot.apple2EnableAFP = false
        #expect(netBoot.apple2AFPCredentialValidationMessage == nil)
        #expect(netBoot.canStart == true)
    }

    @Test("Quitting with a pending Apple II AFP password edit flushes the new password to Keychain")
    func flushPendingApple2AFPPasswordOnQuit() {
        var savedSecrets: [String] = []
        let service = NetBootSharingService(
            persistsSettings: true,
            loadApple2Secret: { "oldpass1" },
            saveApple2Secret: { secret in
                savedSecrets.append(secret)
                return true
            }
        )
        #expect(service.apple2AFPPassword == "oldpass1")

        // Unchanged flush does not write to Keychain
        service.flushPendingApple2AFPPasswordIfNeeded()
        #expect(savedSecrets.isEmpty)

        // Simulate typing into password field without blur/onDeactivatedAfterEdit, then quitting
        service.apple2AFPPassword = "newpass2"
        service.flushPendingApple2AFPPasswordIfNeeded()
        #expect(savedSecrets == ["newpass2"])

        // Subsequent flush without further edits is a no-op
        service.flushPendingApple2AFPPasswordIfNeeded()
        #expect(savedSecrets == ["newpass2"])

        // Non-persisting instances never write to Keychain on flush
        var demoSaves: [String] = []
        let nonPersisting = NetBootSharingService(
            persistsSettings: false,
            loadApple2Secret: { nil },
            saveApple2Secret: { demoSaves.append($0); return true }
        )
        nonPersisting.apple2AFPPassword = "demo1234"
        nonPersisting.flushPendingApple2AFPPasswordIfNeeded()
        #expect(demoSaves.isEmpty)
    }

    private func wait(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Nothing happened for 20 seconds")
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
