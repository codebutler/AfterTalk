// UnfinishedWorkTests.swift
// AfterTalkGUITests

import AFPProtocol
import AFPServer
import AfterTalkClient
import AfterTalkDaemon
import AfterTalkMCP
import AppleTalkP2P
import ClassicMacArchives
import Foundation
import MCP
import Testing
import TestSupport
@testable import AfterTalkGUI

/// Uploads that are stopped, settings that must survive, and actions that must reach the row on screen.
@MainActor
@Suite("Stopped uploads, kept settings and selected rows", .serialized)
struct UnfinishedWorkTests {
    private func makeFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func wait(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<2000 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out")
    }

    // MARK: - Uploads

    @Test("A stopped upload leaves nothing on the server", arguments: [false, true])
    func stoppedUpload(closesWindow: Bool) async throws {
        let root = try makeFolder(), local = try makeFolder()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: local)
        }
        let source = local.appendingPathComponent("big.bin")
        #expect(FileManager.default.createFile(atPath: source.path, contents: nil))
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 400_000_000)
        try handle.close()

        let server = try await AFPServerCore(
            config: AFPServerConfig(
                serverName: "S", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                advertisedTCPAddresses: ["127.0.0.1"], enableBonjour: false, allowGuest: true,
                volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
            ),
            volumes: [LocalFilesystemVolume(name: "V", volumeID: 1, rootPath: root, readOnly: false)]
        )
        let running = Task { try await server.start() }
        _ = await server.waitUntilListening()
        let client = AFPClient(host: "127.0.0.1", port: try #require(await server.boundTCPPort))
        try await client.connect()
        try await client.loginGuest()
        let volumeID = try await client.openVolume(name: "V", password: nil)
        let session = BrowserSession(
            client: client, volumeID: volumeID, volumeName: "V", serverName: "S", ownsVolume: true
        )

        session.uploadURLs([source])
        let upload = try #require(session.transferTask)
        let target = root.appendingPathComponent("big.bin").path
        try await wait {
            let size = try? FileManager.default.attributesOfItem(atPath: target)[.size] as? Int
            return (size ?? 0) > 0
        }
        if closesWindow {
            await session.close(closeVolume: true)
        } else {
            session.cancelTransfer()
            await upload.value
        }
        #expect(!FileManager.default.fileExists(atPath: target))

        await client.disconnect()
        await server.stop()
        running.cancel()
    }

    // MARK: - Shares and peers

    private func trustStore(sharing name: String) -> TrustStore {
        let store = TrustStore(storageURL: nil)
        let peerID = String(repeating: "a", count: 64)
        _ = store.recordIncomingRequest(
            peerID: peerID, displayName: "Ann", zoneName: "", note: "", inviteToken: nil,
            privacyPolicy: .directoryAndCodes
        )
        _ = store.approveIncoming(peerID: peerID, shareOverrides: [name: .hidden])
        return store
    }

    /// A Mac opens a volume by its name, so it could never open the second of two equal ones.
    @Test("Folders of one name are shared under different names")
    func equalShareNames() {
        let sharing = FileSharingService(persistsSettings: false)
        sharing.volumes = []
        sharing.addVolume(url: URL(fileURLWithPath: "/tmp/a/Files"))
        sharing.addVolume(url: URL(fileURLWithPath: "/tmp/b/files"))
        sharing.addVolume(name: "Files", path: "/tmp/c")
        sharing.addVolume(name: "My Files", path: "/tmp/d")
        sharing.addVolume(name: "My\u{A0}Files", path: "/tmp/e") // The same name to a Mac.
        #expect(sharing.volumes.map(\.name) == ["Files", "files 2", "Files 3", "My Files", "My\u{A0}Files 2"])
    }

    @Test("A renamed share keeps the access set for single peers, and never takes a used name")
    func renamedShare() async throws {
        try await keepingSettings {
            let store = trustStore(sharing: "Tax")
            let manager = P2PManager(
                identity: try NodeIdentity(seed: Data(repeating: 7, count: 32)), trustStore: store
            )
            let sharing = FileSharingService()
            sharing.p2pManagerProvider = { manager }
            sharing.volumes = [
                SharedVolumeConfig(name: "Tax", path: "/tmp"), SharedVolumeConfig(name: "Public", path: "/tmp"),
            ]

            sharing.updateVolume(at: 0, name: "Papers")
            #expect(sharing.volumes[0].name == "Papers")
            #expect(store.trustedPeers.first?.shareOverrides == ["Papers": .hidden])

            // Two shares of one name would share one set of access levels.
            sharing.updateVolume(at: 0, name: "public")
            #expect(sharing.volumes[0].name == "public 2")
            #expect(store.trustedPeers.first?.shareOverrides == ["public 2": .hidden])

            // A name being typed is applied once, when the field is left.
            sharing.volumeNameDraft = (sharing.volumes[0].id, "Public")
            #expect(sharing.volumes[0].name == "public 2")
            sharing.volumeNameDraft = (sharing.volumes[0].id, "Taxes")
            sharing.commitVolumeNameDraft()
            #expect(sharing.volumes[0].name == "Taxes" && sharing.volumeNameDraft == nil)
            #expect(store.trustedPeers.first?.shareOverrides == ["Taxes": .hidden])
        }
    }

    // MARK: - Setup Assistant

    @Test("Opening the Setup Assistant again shows what is set up, not the recommendations")
    func assistantOpenedAgain() async throws {
        try await keepingSettings {
            let app = AppState()
            app.hasCompletedSetupWizard = true
            app.fileSharingService.allowGuest = false
            app.fileSharingService.readOnly = true
            app.fileSharingService.autoStart = false
            app.printSharingService.autoStart = true
            app.printSharingService.enableLPR = true
            app.printSharingService.lprPort = "5150"
            app.retroProxyService.httpPort = "9999"
            app.mcpService.readOnly = true

            let wizard = SetupWizardState()
            wizard.prepare(from: app)
            #expect(wizard.isRerun)
            #expect(!wizard.draft.enableFileSharing && !wizard.draft.fileSharingAllowGuest)
            #expect(wizard.draft.fileSharingReadOnly)
            #expect(wizard.draft.enablePrinting && wizard.draft.enableLPR && wizard.draft.lprPort == "5150")
            #expect(wizard.draft.proxyPort == "9999")
            #expect(wizard.draft.mcpReadOnly)
        }
    }

    @Test("The chat room is on from the start, under the Computer Name, until the user stops it")
    func chatRoomByDefault() async throws {
        try await keepingSettings {
            UserDefaults.standard.removeObject(forKey: "AfterTalkGUI.ChatRoomConfig.v1")
            let chat = ChatRoomService()
            chat.computerName = { "Studio" }
            #expect(chat.autoStart && chat.problem == nil && chat.defaultRoomName == "Studio")
            chat.stop()
            #expect(!ChatRoomService().autoStart)
        }
    }

    @Test("The Setup Assistant takes only a code that can belong to a friend")
    func friendCodes() async throws {
        try await keepingSettings {
            let app = AppState()
            let wizard = SetupWizardState()
            #expect(wizard.friendCodeProblem(appState: app) == nil)
            wizard.friendCode = "hello"
            #expect(wizard.friendCodeProblem(appState: app) != nil)
            wizard.friendCode = try #require(app.p2pService.identity?.peerCode)
            #expect(wizard.friendCodeProblem(appState: app)?.contains("your own") == true)
            wizard.friendCode = " \(try NodeIdentity().peerCode)\n"
            #expect(wizard.friendCodeProblem(appState: app) == nil)
        }
    }

    @Test("A folder chosen in the Setup Assistant takes the place of the shared one")
    func wizardReplacesFolder() async throws {
        let first = try makeFolder(), second = try makeFolder()
        defer { for folder in [first, second] { try? FileManager.default.removeItem(at: folder) } }
        try await keepingSettings {
            let app = AppState()
            app.hasCompletedSetupWizard = true
            app.fileSharingService.volumes = [
                SharedVolumeConfig(name: "Mine", path: first.path), SharedVolumeConfig(name: "Other", path: "/tmp"),
            ]
            let sharing = app.fileSharingService
            sharing.replaceVolume(sharing.volumes[0].id, withFolderAt: second.path, name: "Mine")
            #expect(sharing.volumes.map(\.path) == [second.path, "/tmp"])
            sharing.replaceVolume(sharing.volumes[0].id, withFolderAt: "/tmp", name: "Any")
            #expect(sharing.volumes.map(\.name) == ["Other"])
        }
    }

    @Test("A home folder written as ~ works for print jobs")
    func printFolderInHome() async throws {
        try await keepingSettings {
            let service = PrintSharingService()
            service.outputDirectory = " ~/Prints "
            #expect(service.outputDirectoryURL?.path == NSHomeDirectory() + "/Prints")
            service.outputDirectory = " "
            #expect(service.outputDirectoryURL == nil)
        }
    }

    // MARK: - Claude's tools

    @Test("A service that Claude starts with its own settings leaves the app's settings alone")
    func serviceWithOwnSettings() async throws {
        let shared = try makeFolder()
        defer { try? FileManager.default.removeItem(at: shared) }
        try await keepingSettings {
            let app = AppState()
            app.fileSharingService.volumes = [SharedVolumeConfig(name: "Mine", path: "/tmp")]
            app.fileSharingService.persistConfig()
            let saved = UserDefaults.standard.data(forKey: FileSharingService.settings.key)

            let backend = GUIMCPBackend(
                appState: app, configuration: MCPConfiguration(allowedLocalRoots: [shared.path])
            )
            _ = try await backend.startService(
                kind: "afp_server",
                config: [
                    "server_name": .string("Agent"), "enable_appletalk": .bool(false), "tcp_port": .int(0),
                    "tcp_host": .string("127.0.0.1"), "enable_bonjour": .bool(false),
                    "volumes": .array([.object(["name": .string("Theirs"), "local_path": .string(shared.path)])]),
                ],
                serviceID: "agent"
            )
            #expect(app.fileSharingService.volumes.map(\.name) == ["Mine"])
            #expect(!app.fileSharingService.isRunning && !app.fileSharingService.isStarting)
            #expect(UserDefaults.standard.data(forKey: FileSharingService.settings.key) == saved)
            // Without settings it would be the app's service, which must not take over the agent's ID.
            await #expect(throws: AfterTalkMCPError.self) {
                try await backend.startService(kind: "afp_server", config: nil, serviceID: "agent")
            }
            _ = try await backend.stopService(serviceID: "agent", graceSeconds: nil, message: nil)
            await #expect(throws: AfterTalkMCPError.self) {
                try await backend.startService(
                    kind: "afp_server", config: ["server_name": .string("Agent")], serviceID: "gui:file_sharing"
                )
            }
            #expect(!app.fileSharingService.isRunning && !app.fileSharingService.isStarting)

            // A session number that no session can have is an error, not a crash.
            await #expect(throws: AfterTalkMCPError.self) {
                try await backend.serviceAction(
                    serviceID: "gui:file_sharing", action: "disconnect_session",
                    params: ["session_id": .int(5_000_000_000)]
                )
            }
        }
    }

    // MARK: - Previews and sizes

    @Test("Text that is cut in the middle of a character still shows as UTF-8")
    func cutText() {
        let text = Data("naïve 日本 🙂".utf8)
        for length in 0...text.count {
            let shown = QuickLookController.decodeText(Data(text.prefix(length)), encoding: 0, isCut: length < text.count)
            #expect("naïve 日本 🙂".hasPrefix(shown), "cut after \(length) bytes")
        }
        // A whole MacRoman file may end in a byte that would start a UTF-8 character (0xC9 is "…").
        #expect(QuickLookController.decodeText(Data([0x41, 0xC9]), encoding: 0) == "A…")
        #expect(QuickLookController.decodeText(Data([0xC9, 0x41, 0xC9]), encoding: 0, isCut: true) == "…A…")
    }

    @Test("A file in a selected folder of a disk image is not copied a second time")
    func imageSelection() throws {
        var builder = HFSImageBuilder(volumeName: "Disk")
        let folder = builder.addFolder("Folder")
        builder.addFile("Inside", in: folder, type: "TEXT", creator: "ttxt")
        builder.addFile("Outside", type: "TEXT", creator: "ttxt")
        let session = DiskImageSession(
            volume: try HFSVolume.parse(builder.build()), sourceName: "Disk.img", sourceLocation: "", isFromServer: false
        )
        session.viewMode = .list
        let shownFolder = try #require(session.items.first { $0.name == "Folder" })
        session.toggleFolderExpanded(shownFolder)
        let all = session.listRows.map(\.item)
        #expect(all.map(\.name) == ["Folder", "Inside", "Outside"])
        #expect(session.topLevelItems(all).map(\.name) == ["Folder", "Outside"])
        #expect(session.topLevelItems(all.filter { $0.name == "Inside" }).map(\.name) == ["Inside"])
    }

    @Test("A disk image whose folder contains itself can't fill the disk")
    func imageFolderInsideItself() throws {
        var builder = HFSImageBuilder(volumeName: "Disk")
        // The first item gets ID 16 and the folder 17, so the folder lies in itself.
        builder.addFile("Data", in: 17, type: "TEXT", creator: "ttxt", dataFork: Data(count: 2_000))
        let folder = builder.addFolder("Loop", in: 17)
        #expect(folder == 17)
        let volume = try HFSVolume.parse(builder.build())
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("aft-loop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: target) }
        #expect(throws: ClassicMacArchiveError.self) {
            try DiskImageSession.extract(
                volume.contents(ofDirectoryID: folder), of: volume, into: target, isFromServer: false
            )
        }
    }

    @Test("The icons of a disk image are read one after another in the background")
    func imageIcons() async throws {
        var builder = HFSImageBuilder(volumeName: "Disk")
        builder.addFile("App", type: "APPL", creator: "TEST", resourceFork: Data(count: 300))
        let session = DiskImageSession(
            volume: try HFSVolume.parse(builder.build()), sourceName: "Disk.img", sourceLocation: "", isFromServer: false
        )
        let item = try #require(session.items.first)
        _ = session.resolvedIconTexture(for: item, size: 32, selected: false)
        await session.iconTask?.value
        #expect(session.iconTask == nil)
    }

    @Test("The largest size a server can send is shown")
    func hugeSizes() {
        #expect(Formatters.formatSizeDisk(.max).hasSuffix("GB on disk"))
        #expect(Formatters.formatSizeDisk(0) == "1 K on disk")
        #expect(Formatters.formatSizeDisk(1025) == "2 K on disk")
    }
}
