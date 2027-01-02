// BrowserOnServerTests.swift
// AfterTalkGUITests

import AFPProtocol
import AFPServer
import AppleTalkCore
import ClassicMacArchives
import Foundation
import SwiftImGui
import Testing
import TestSupport
import ClassicMacFormats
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
        func openWindow(over transport: (any AFPTransport)? = nil) async throws -> BrowserSession {
            let client = AFPClient(transport: transport ?? self.transport())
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

    @Test("A saved address that another server has now does not get the password")
    func savedServerReplaced() async throws {
        try await withServer { setup in
            let host = Host(setup)
            let login = LoginController()
            login.host = host
            let address = AppleTalkAddress(network: 1, node: 2, socket: 128)
            for (name, isSame) in [("Quadra", false), ("Test", true)] {
                login.begin(
                    for: ServerSelection(name: name, transport: .appleTalk(EtherTalkLink(interface: "eth0"), address)),
                    with: SavedLogin(isGuest: false, username: "alice", password: "pw")
                )
                try await waitUntil { !login.isConnecting }
                #expect(host.errors.isEmpty == isSame)
            }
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

    @Test("Cancel ends a copy within seconds when the server has stopped answering", arguments: [true, false])
    func cancelWhileServerHangs(isUpload: Bool) async throws {
        try await withServer { setup in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-tests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let big = (isUpload ? folder : setup.root).appendingPathComponent("Big")
            try Data(count: 60_000_000).write(to: big)

            let transport = StallingTransport(setup.transport())
            let window = try await setup.openWindow(over: transport)
            if isUpload { window.uploadURLs([big]) } else { window.downloadItems(window.items, to: folder) }
            try await waitUntil { window.transferBytesDone > 0 }
            await transport.stall()
            while await transport.waitingRequests == 0, window.isTransferring { try await Task.sleep(for: .milliseconds(5)) }
            #expect(window.isTransferring)

            let start = ContinuousClock.now
            window.cancelTransfer()
            while window.isTransferring { try await Task.sleep(for: .milliseconds(20)) }
            // At most 3 seconds each to close the file and to delete a part of it.
            #expect(ContinuousClock.now - start < .seconds(20))
            #expect(window.operationError == "")
            await window.client.disconnect()
        }
    }

    @Test("A cancelled upload leaves nothing behind when the server opens the file late", arguments: [false, true])
    func lateOpen(isReplaced: Bool) async throws {
        try await withServer { setup in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-tests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try Data("text".utf8).write(to: folder.appendingPathComponent("Notes"))

            let transport = StallingTransport(setup.transport())
            let window = try await setup.openWindow(over: transport)
            await transport.holdAnswers(to: 26) // FPOpenFork
            window.uploadURLs([folder.appendingPathComponent("Notes")])
            while await transport.waitingRequests == 0, window.isTransferring { try await Task.sleep(for: .milliseconds(5)) }
            window.cancelTransfer()
            try await waitUntil { !window.isTransferring }
            let remote = setup.root.appendingPathComponent("Notes").path
            #expect(FileManager.default.fileExists(atPath: remote), "The server does not delete an open file")
            if isReplaced { // By someone else: that file stays.
                let other = try await setup.openWindow()
                try await other.client.rename(volumeID: other.volumeID, directoryID: 2, oldPath: "Notes", newName: "Part")
                try await other.client.createFile(volumeID: other.volumeID, directoryID: 2, name: "Notes")
                await transport.release()
                try await Task.sleep(for: .seconds(3))
                #expect(FileManager.default.fileExists(atPath: remote))
                await other.client.disconnect()
            } else {
                await transport.release()
                try await waitUntil { !FileManager.default.fileExists(atPath: remote) }
            }
            await window.client.disconnect()
        }
    }

    @Test("Names with a slash keep it when they are copied")
    func slashInName() async throws {
        try await withServer { setup in
            var image = HFSImageBuilder(volumeName: "Disk")
            image.addFile("Read/Write", type: "TEXT", creator: "ttxt", dataFork: Data("disk".utf8))
            let disk = DiskImageSession(
                volume: try HFSVolume.parse(image.build()), sourceName: "Disk.img", sourceLocation: "", isFromServer: false
            )
            let window = try await setup.openWindow()
            disk.copyItems(disk.items, to: window)
            try await waitUntil { !window.isTransferring }
            try await window.loadDirectory()
            // The window also reads the folder itself after a copy, and the later reading counts.
            try await waitUntil { !window.isLoading }
            #expect(window.items.map(\.name) == ["Read/Write"])

            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-tests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            window.downloadItems(window.items, to: folder)
            try await waitUntil { !window.isTransferring }
            window.uploadURLs([folder.appendingPathComponent("Read:Write")])
            try await waitUntil { !window.isTransferring }
            try await window.loadDirectory()
            try await waitUntil { !window.isLoading }
            #expect(window.items.map(\.name).sorted() == ["Read/Write", "Read/Write 2"])
            #expect(window.operationError == "")
            await window.close(closeVolume: true)
        }
    }

    @Test("Opening a disk image while the window copies says why nothing opens")
    func diskImageDuringTransfer() async throws {
        try await withServer { setup in
            try Data(count: 1_000).write(to: setup.root.appendingPathComponent("Disk.img"))
            let window = try await setup.openWindow()
            var errors: [String] = []
            window.onError = { errors.append($0) }
            window.isTransferring = true
            window.openDiskImages(window.items, appState: AppState())
            #expect(errors.count == 1 && errors[0].contains("still copying"))
            window.isTransferring = false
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
            #expect(window.location(of: item) == "Test — Vol:Folder:", "Where in Get Info")
            #expect(window.location(of: try #require(window.items.first)) == "Test — Vol:")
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

    @Test("Unpacking a .zip leaves the archives inside it alone, and All Layers unpacks them too", arguments: [false, true])
    func unpackZip(allLayers: Bool) async throws {
        try await withServer { setup in
            let inner = MacBinary.encode(ClassicMacFile(
                filename: "Hello", dataFork: Data("hello".utf8), resourceFork: Data([1, 2])
            ))
            try MacZipArchive.encode([
                MacZipEntry(pathComponents: ["Games"], isDirectory: true),
                MacZipEntry(pathComponents: ["Games", "Hello.bin"], dataFork: inner),
            ]).write(to: setup.root.appendingPathComponent("Games.zip"))
            // Already there, so the new folder gets another name.
            try FileManager.default.createDirectory(
                at: setup.root.appendingPathComponent("Games"), withIntermediateDirectories: true
            )

            let window = try await setup.openWindow()
            window.unpackRemoteItem(try #require(window.items.first { $0.name == "Games.zip" }), allLayers: allLayers)
            try await waitUntil { !window.isTransferring }
            #expect(window.operationError == "")
            let unpacked = setup.root.appendingPathComponent("Games 2")
            if allLayers {
                try await waitUntil { window.unpackSummary != nil }
                #expect(try Data(contentsOf: unpacked.appendingPathComponent("Hello")) == Data("hello".utf8))
            } else {
                #expect(try Data(contentsOf: unpacked.appendingPathComponent("Hello.bin")) == inner)
                #expect(window.unpackSummary == nil)
            }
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

    @Test("Quit stops a running upload and removes the unfinished file")
    func quitDuringUpload() async throws {
        try await keepingSettings {
            try await withServer { setup in
                let source = FileManager.default.temporaryDirectory.appendingPathComponent("big \(UUID().uuidString.prefix(8))")
                try Data().write(to: source)
                defer { try? FileManager.default.removeItem(at: source) }
                let file = try FileHandle(forWritingTo: source)
                try file.truncate(atOffset: 1_000_000_000)
                try file.close()

                let window = try await setup.openWindow()
                let app = AppState()
                app.browserSessions = [window]
                app.managedClients[ObjectIdentifier(window.client)] = window.client
                let target = setup.root.appendingPathComponent(source.lastPathComponent).path
                window.uploadURLs([source])
                try await waitUntil { FileManager.default.fileExists(atPath: target) }
                app.disconnectServers()
                #expect(!FileManager.default.fileExists(atPath: target))
            }
        }
    }

    @Test("Cancel stops a running delete")
    func cancelledDelete() async throws {
        try await withServer { setup in
            for number in 0..<400 {
                try Data().write(to: setup.root.appendingPathComponent("File \(number)"))
            }
            let window = try await setup.openWindow()
            window.beginDialog()
            window.deleteItems(window.items)
            try await waitUntil {
                ((try? FileManager.default.contentsOfDirectory(atPath: setup.root.path))?.count ?? 0) < 400
            }
            window.cancelDelete()
            try await waitUntil { !window.isOperationRunning }
            // After Cancel the window waits 3 s at most for the new list. On a slow machine the list comes later.
            try await waitUntil { window.items.count < 400 }
            #expect(!window.items.isEmpty)
            #expect(window.operationError.isEmpty)
            await window.close(closeVolume: true)
        }
    }

    @Test("A change closes only the dialog that asked for it")
    func lateAnswer() async throws {
        try await withServer { setup in
            let window = try await setup.openWindow()
            window.beginDialog()
            window.createFolder(name: " Spaces ")
            window.beginDialog() // another dialog, opened meanwhile
            try await waitUntil { !window.isOperationRunning }
            #expect(!window.isDialogFinished.value)
            #expect(window.items.map(\.name) == [" Spaces "])

            window.createFolder(name: "Second")
            try await waitUntil { !window.isOperationRunning }
            #expect(window.isDialogFinished.value)
            await window.close(closeVolume: true)
        }
    }

    @Test("Sorting keeps the places that Clean Up gave the icons")
    func cleanUpThenSort() async throws {
        try await withServer { setup in
            for name in ["A", "B", "C"] { try Data().write(to: setup.root.appendingPathComponent(name)) }
            let window = try await setup.openWindow()
            window.cleanUpIcons()
            let places = window.items.map { $0.finderInfo?.location.h }
            window.resort()
            #expect(places == [16, 106, 196])
            #expect(window.items.map { $0.finderInfo?.location.h } == places)
            await window.close(closeVolume: true)
        }
    }

    @Test("Clean Up changes only the places, not a label that was set meanwhile")
    func cleanUpKeepsLabel() async throws {
        try await withServer { setup in
            try Data().write(to: setup.root.appendingPathComponent("A"))
            let window = try await setup.openWindow()
            let client = window.client, volume = window.volumeID
            func info() async throws -> FinderInfo? {
                try await client.getFileDirParams(volumeID: volume, directoryID: 2, path: "A").finderInfo
            }
            var labelled = try await info() ?? FinderInfo(isDirectory: false)
            labelled.finderFlags = FinderFlags(rawValue: 6 << 1)
            labelled.location = (v: 300, h: 300)
            try await client.setFileDirParams(volumeID: volume, directoryID: 2, path: "A", finderInfo: labelled)
            window.cleanUpIcons()
            for _ in 0..<1_000 where try await info()?.location.h != 16 { try await Task.sleep(for: .milliseconds(5)) }
            let after = try #require(try await info())
            #expect(after.location.h == 16)
            #expect(after.finderFlags.rawValue & 0xE == 6 << 1)
            await window.close(closeVolume: true)
        }
    }

    @Test("Moving a folder's window keeps a label set meanwhile")
    func moveAfterLabel() async throws {
        try await withServer { setup in
            try FileManager.default.createDirectory(
                at: setup.root.appendingPathComponent("Sub"), withIntermediateDirectories: false
            )
            let window = try await setup.openWindow()
            let client = window.client, volume = window.volumeID
            func sub() async throws -> AFPFileInfo {
                try await client.getFileDirParams(volumeID: volume, directoryID: 2, path: "Sub")
            }
            window.currentDirectoryID = try await sub().nodeID
            try await window.loadDirectory()
            var info = try await sub().finderInfo ?? FinderInfo(isDirectory: true)
            info.finderFlags = FinderFlags(rawValue: 6 << 1)
            try await client.setFileDirParams(volumeID: volume, directoryID: 2, path: "Sub", finderInfo: info)
            let before = try #require(try await sub().finderInfo)
            // Where the window opens is not saved: nobody has moved it.
            window.updateWindowRect(pos: .init(20, 30), size: .init(300, 200))
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await sub().finderInfo?.windowRect?.left != 20)
            window.updateWindowRect(pos: .init(50, 60), size: .init(300, 200))
            for _ in 0..<1_000 where try await sub().finderInfo?.windowRect?.left != 50 {
                try await Task.sleep(for: .milliseconds(5))
            }
            let after = try #require(try await sub().finderInfo)
            #expect(after.windowRect?.left == 50)
            #expect(after.finderFlags == before.finderFlags)
            await window.close(closeVolume: true)
        }
    }

    @Test("Get Info keeps a Creator with characters outside ASCII when only the Type changes")
    func typeAlone() async throws {
        try await withServer { setup in
            try Data().write(to: setup.root.appendingPathComponent("File"))
            let window = try await setup.openWindow()
            var saved: [AFPFileInfo] = []
            let first = try #require(window.items.first)
            window.setTypeCreator(first, type: "TEXT", creator: "AB™D") {
                if let item = $0 { saved.append(item) }
            }
            try await waitUntil { saved.count == 1 }
            let info = GetInfoEntry(item: saved[0], session: window)
            #expect(info.editType == "TEXT" && info.editCreator == "AB™D")
            window.setTypeCreator(saved[0], type: "PICT", creator: nil) { if let item = $0 { saved.append(item) } }
            try await waitUntil { saved.count == 2 }
            #expect(saved[1].finderInfo?.creator.bytes == [0x41, 0x42, 0xAA, 0x44])
            #expect(saved[1].finderInfo?.fileType.stringValue == "PICT")
            await window.close(closeVolume: true)
        }
    }
}
