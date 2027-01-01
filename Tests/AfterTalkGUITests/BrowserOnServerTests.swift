// BrowserOnServerTests.swift
// AfterTalkGUITests

import AFPProtocol
import AFPServer
import ClassicMacArchives
import Foundation
import Testing
@testable import AfterTalkGUI

/// The app's login and file windows against AfterTalk's own file server, over TCP on this computer.
@MainActor
@Suite("Windows on a real file server")
struct BrowserOnServerTests {
    private struct Setup {
        let root: URL
        let port: UInt16

        func transport() -> any AFPTransport { DSITransport(host: "127.0.0.1", port: port) }

        /// A window on the shared folder.
        @MainActor
        func openWindow() async throws -> BrowserSession {
            let client = AFPClient(transport: transport())
            try await client.connect()
            try await client.login(username: "alice", password: "pw")
            let volume = try await client.openVolume(name: "Vol")
            let window = BrowserSession(
                client: client, volumeID: volume, volumeName: "Vol", serverName: "Test", ownsVolume: true
            )
            window.viewMode = .list
            try await window.loadDirectory()
            return window
        }
    }

    private func withServer(_ body: (Setup) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await AFPServerCore(
            config: AFPServerConfig(
                serverName: "Test", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                advertisedTCPAddresses: ["127.0.0.1"], enableBonjour: false, enableSLP: false,
                supportedUAMs: ["DHCAST128"], allowGuest: false,
                userStore: InMemoryAFPUserStore(users: [
                    AFPServerUser(username: "alice", password: "pw"),
                    AFPServerUser(username: "expired", password: "oldpwd", passwordExpired: true),
                ])
            ),
            volumes: [LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: root)]
        )
        let running = Task { try? await server.start() }
        await server.waitUntilListening()
        do {
            try await body(Setup(root: root, port: #require(await server.boundTCPPort)))
        } catch {
            await server.stop()
            running.cancel()
            throw error
        }
        await server.stop()
        running.cancel()
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<2_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out")
    }

    @MainActor
    private final class Host: LoginHost {
        let setup: Setup
        var errors: [String] = []
        init(_ setup: Setup) { self.setup = setup }
        func makeAFPTransport(for selection: ServerSelection) -> any AFPTransport { setup.transport() }
        func savedLogin(for selection: ServerSelection) -> SavedLogin? { nil }
        func loginWillBegin(for selection: ServerSelection) {}
        func loginDidCancel() {}
        func loginDidSucceed(_ login: AuthenticatedLogin) async throws { await login.client.disconnect() }
        func showError(title: String, message: String) { errors.append(message) }
        func clearErrorAlert() { errors = [] }
    }

    @Test("A saved login whose password has expired opens Change Password")
    func savedLoginWithExpiredPassword() async throws {
        try await withServer { setup in
            let host = Host(setup)
            let login = LoginController()
            login.host = host
            let selection = ServerSelection(name: "Test", transport: .tcp(host: "127.0.0.1", port: setup.port))
            login.begin(for: selection, with: SavedLogin(isGuest: false, username: "expired", password: "oldpwd"))
            try await waitUntil { login.changePassword.isOpen || !login.isConnecting }
            #expect(host.errors == [])
            #expect(login.changePassword.isOpen)
            #expect(login.server?.name == "Test", "The window is drawn only for a chosen server")

            login.changePassword.oldPassword = "oldpwd"
            login.changePassword.newPassword = "newpwd1"
            login.changePassword.verifyPassword = "newpwd1"
            login.submitChangePassword()
            try await waitUntil { !login.changePassword.isWorking }
            #expect(!login.changePassword.isOpen && login.changePassword.errorMessage.isEmpty)
            login.cancel()
        }
    }

    @Test("Downloads and uploads keep the dates and Finder info of files and folders")
    func copiesKeepMetadata() async throws {
        try await withServer { setup in
            let files = FileManager.default
            let old = Date(timeIntervalSince1970: 700_000_000)
            let source = setup.root.appendingPathComponent("Source")
            try files.createDirectory(at: source, withIntermediateDirectories: true)
            try Data("text".utf8).write(to: source.appendingPathComponent("Notes"))
            for url in [source.appendingPathComponent("Notes"), source] {
                try files.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
            let local = setup.root.deletingLastPathComponent()
                .appendingPathComponent("aftertalk-tests-\(UUID().uuidString)")
            try files.createDirectory(at: local, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: local) }
            func date(_ url: URL) throws -> Date? {
                try files.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
            }

            let window = try await setup.openWindow()
            window.downloadItems(window.items, to: local)
            try await waitUntil { !window.isTransferring }
            #expect(window.operationError == "")
            let copy = local.appendingPathComponent("Source")
            #expect(try date(copy) == old)
            #expect(try date(copy.appendingPathComponent("Notes")) == old)

            let renamed = local.appendingPathComponent("Back")
            try files.moveItem(at: copy, to: renamed)
            window.uploadURLs([renamed])
            try await waitUntil { !window.isTransferring }
            #expect(window.operationError == "")
            let uploaded = setup.root.appendingPathComponent("Back")
            #expect(try date(uploaded) == old)
            #expect(try date(uploaded.appendingPathComponent("Notes")) == old)
            await window.close(closeVolume: true)
        }
    }

    @Test("An archive in an expanded folder is unpacked beside itself, and the path names that folder")
    func expandedFolder() async throws {
        try await withServer { setup in
            let folder = setup.root.appendingPathComponent("Folder")
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent("Inner"), withIntermediateDirectories: true
            )
            let archive = MacBinary.encode(ClassicMacFile(
                filename: "Hello", dataFork: Data("hello".utf8), resourceFork: Data()
            ))
            try archive.write(to: folder.appendingPathComponent("Hello.bin"))

            let window = try await setup.openWindow()
            window.toggleFolderExpanded(try #require(window.items.first))
            try await waitUntil { window.listRows.count == 3 }
            let item = try #require(window.listRows.first { $0.item.name == "Hello.bin" }?.item)
            window.decodeArchiveItem(item)
            try await waitUntil { !window.isTransferring }
            #expect(window.operationError == "")
            #expect(try Data(contentsOf: folder.appendingPathComponent("Hello")) == Data("hello".utf8))
            #expect(!FileManager.default.fileExists(atPath: setup.root.appendingPathComponent("Hello").path))

            let inner = try #require(window.listRows.first { $0.item.name == "Inner" }?.item)
            let before = window.pathComponents
            window.navigateInto(inner)
            #expect(window.pathComponents == before + ["Folder", "Inner"])
            await window.close(closeVolume: true)
        }
    }

    @Test("A rename during another change says so and keeps the item's name")
    func renameWhileBusy() async throws {
        try await withServer { setup in
            try Data().write(to: setup.root.appendingPathComponent("Notes"))
            let window = try await setup.openWindow()
            var messages: [String] = []
            var results: [Bool] = []
            window.onError = { messages.append($0) }
            window.createFolder(name: "New")
            window.renameItem(try #require(window.items.first), to: "Letters") { results.append($0) }
            #expect(results == [false] && messages.count == 1)
            try await waitUntil { !window.isOperationRunning }
            window.renameItem(try #require(window.items.first { $0.name == "Notes" }), to: "Letters") { results.append($0) }
            try await waitUntil { results.count == 2 }
            #expect(results == [false, true])
            #expect(messages.count == 1, "\(messages)")
            await window.close(closeVolume: true)
        }
    }

    @Test("When a delete fails, the window no longer lists what is already gone")
    func failedDelete() async throws {
        try await withServer { setup in
            try Data().write(to: setup.root.appendingPathComponent("A"))
            try Data().write(to: setup.root.appendingPathComponent("B"))
            let window = try await setup.openWindow()
            try FileManager.default.removeItem(at: setup.root.appendingPathComponent("B"))
            window.deleteItems(window.items.sorted { $0.name < $1.name })
            try await waitUntil { !window.isOperationRunning }
            #expect(!window.operationError.isEmpty)
            #expect(window.items.isEmpty)
            await window.close(closeVolume: true)
        }
    }
}
