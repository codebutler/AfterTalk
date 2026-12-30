// TransferSafetyTests.swift
// AfterTalkGUITests

import Foundation
import Testing
import AFPProtocol
import AFPServer
import AfterTalkClient
import AfterTalkMCP
import AppleTalkP2P
import MCP
import RetroProxy
@testable import AfterTalkGUI

@Suite("Transfers, sharing start and map cache")
@MainActor
struct TransferSafetyTests {
    private func makeFolder(_ prefix: String = "aftertalk-tests-") throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @Test("A download never leaves its folder or reuses a taken name")
    func downloadNames() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func destination(_ name: String) throws -> URL {
            try BrowserSession.newDownloadURL(
                canonicalRootPath: folder.resolvingSymlinksInPath().path, parentURL: folder, remoteName: name
            )
        }
        for name in ["..", "../escape", "a/b", "/etc/passwd"] {
            let url = try destination(name)
            #expect(url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path)
            #expect(url.lastPathComponent != "..")
        }
        let first = try destination("Read Me.txt")
        try Data("mine".utf8).write(to: first)
        let second = try destination("Read Me.txt")
        #expect(second != first)
        #expect(second.pathExtension == "txt")
    }

    @Test("A finished download replaces a file, never a folder")
    func installDownload() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let temp = folder.appendingPathComponent("temp")
        let file = folder.appendingPathComponent("file")
        try Data("new".utf8).write(to: temp)
        try Data("old".utf8).write(to: file)
        try BrowserSession.installDownload(from: temp, to: file)
        #expect(try Data(contentsOf: file) == Data("new".utf8))
        #expect(!exists(temp))

        let existing = folder.appendingPathComponent("Folder")
        let inside = existing.appendingPathComponent("keep")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: inside)
        try Data("new".utf8).write(to: temp)
        #expect(throws: BrowserTransferError.self) {
            try BrowserSession.installDownload(from: temp, to: existing)
        }
        #expect(exists(inside))
    }

    @Test("Closing asks only while a window is transferring")
    func closeDuringTransfer() {
        func session() -> BrowserSession {
            BrowserSession(
                client: AFPClient(transport: DemoNoOpAFPTransport()), volumeID: 1,
                volumeName: "Macintosh HD", serverName: "Quadra", ownsVolume: false
            )
        }
        let idle = session(), busy = session()
        #expect(CloseDuringTransferPrompt(closing: [idle, busy]) == nil)
        busy.isTransferring = true
        busy.transferFileName = "System.img"
        let prompt = CloseDuringTransferPrompt(closing: [idle, busy])
        #expect(prompt?.sessions.count == 2)
        #expect(prompt?.detail == "System.img")
        #expect(idle.isOpen && busy.isOpen)
    }

    @Test("AppleShare and dial-in refuse to start with an account that has no password")
    func emptyPasswordStart() {
        let sharing = FileSharingService()
        sharing.volumes = [SharedVolumeConfig(name: "Files", path: NSTemporaryDirectory())]
        sharing.enableTCP = true
        sharing.tcpPort = "0"
        sharing.authUsername = "alice"
        sharing.authPassword = ""
        sharing.start(availableInterfaces: [], enableAppleTalk: false, allowEphemeralPort: true)
        #expect(!sharing.isStarting && !sharing.isRunning)
        #expect(sharing.errorMessage == SharingAccounts.missingPasswordMessage(
            account: "alice", service: "AppleShare"
        ))

        let dialIn = ARAPSharingService()
        dialIn.enableSerial = false
        dialIn.enableTCP = true
        dialIn.registeredUsername = "alice"
        dialIn.registeredPassword = ""
        dialIn.start(attachedRouter: nil)
        #expect(!dialIn.isStarting && !dialIn.isRunning)
        #expect(dialIn.errorMessage == dialIn.missingPasswordMessage)
        #expect(!dialIn.errorMessage.isEmpty)
    }

    @Test("Dial-in is local and closed to guests by default, and keeps older settings")
    func dialInDefaults() throws {
        let key = ARAPSharingService.defaultsKey
        let saved = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }

        UserDefaults.standard.removeObject(forKey: key)
        let fresh = ARAPSharingService()
        #expect(!fresh.allowGuest && !fresh.acceptsOtherComputers)
        #expect(fresh.tcpBindHost == "127.0.0.1")
        #expect(fresh.canStart)
        fresh.start(attachedRouter: nil)
        #expect(!fresh.isStarting && !fresh.isRunning)
        #expect(fresh.errorMessage == ARAPSharingService.noAccessMessage)

        // Settings from a version without the checkbox: guests on, listening on every interface.
        fresh.allowGuest = true
        fresh.persistConfig()
        let data = try #require(UserDefaults.standard.data(forKey: key))
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(old.removeValue(forKey: "tcpBindHost") as? String == "127.0.0.1")
        UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: old), forKey: key)
        let upgraded = ARAPSharingService()
        #expect(upgraded.allowGuest && upgraded.acceptsOtherComputers)
        #expect(upgraded.tcpBindHost == "0.0.0.0")

        upgraded.acceptsOtherComputers = false
        upgraded.persistConfig()
        #expect(!ARAPSharingService().acceptsOtherComputers)
    }

    @Test("Peer Sharing says why it has no identity instead of failing silently")
    func damagedPeerIdentity() {
        let key = "AfterTalkGUI.P2PPreferences.v1"
        let saved = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }

        let damaged = P2PIdentityError.unreadableIdentityFile("/x/p2p_identity.json")
        let service = P2PService(loadIdentity: { throw damaged })
        #expect(service.manager == nil)
        #expect(service.statusError == damaged.localizedDescription)
        #expect(service.statusError.contains("/x/p2p_identity.json"))
        service.start()
        #expect(!service.isStarting)
        #expect(service.statusError == damaged.localizedDescription)
    }

    @Test("MacIP and PPP callers get the ports the enabled services are set to")
    func ownServicePorts() {
        let proxy = RetroProxyService(), sharing = FileSharingService(), printing = PrintSharingService()
        proxy.enableHTTPProxy = true
        proxy.httpPort = "8080"
        proxy.enableTLSBridge = true
        proxy.tlsRules = [
            TLSBridgeForwardRule(name: "on", localPort: 7001, remoteHost: "a.example", remotePort: 993, enabled: true),
            TLSBridgeForwardRule(name: "off", localPort: 7002, remoteHost: "b.example", remotePort: 993, enabled: false),
        ]
        sharing.enableTCP = true
        sharing.tcpPort = "5480"
        printing.enableLPR = true
        printing.lprPort = "5150"
        #expect(AppState.serviceTCPPorts(proxy: proxy, sharing: sharing, printing: printing) == [8080, 7001, 5480, 5150])

        proxy.enableHTTPProxy = false
        proxy.enableTLSBridge = false
        sharing.enableTCP = false
        printing.enableLPR = false
        #expect(AppState.serviceTCPPorts(proxy: proxy, sharing: sharing, printing: printing).isEmpty)
    }

    @Test("Guests cannot write to a share started over MCP without guest_write")
    func mcpGuestAccess() throws {
        func access(_ volume: SharedVolumeConfig) -> AFPVolumeAccess {
            let sharing = FileSharingService()
            sharing.allowGuest = true
            sharing.readOnly = false
            return sharing.access(for: volume)
        }
        func spec(_ value: Value) throws -> SharedVolumeConfig {
            let parsed = try MCPServiceConfigParser.parseAFPServer(
                ["volumes": .array([value]), "allow_guest": .bool(true)],
                defaultInterface: nil, defaultEnableAppleTalk: false, defaultEnableTCP: true, requireVolumes: false
            )
            return try GUIMCPBackend.sharedVolume(from: try #require(parsed.volumes.first))
        }
        let path = Value.string(NSTemporaryDirectory())
        let closed = try spec(.object(["local_path": path, "name": .string("A")]))
        #expect(closed.guestReadOnly && !closed.isReadOnly)
        #expect(access(closed).guestReadOnly && access(closed).guestAllowed)
        let open = try spec(.object(["local_path": path, "name": .string("B"), "guest_write": .bool(true)]))
        #expect(!open.guestReadOnly && !access(open).guestReadOnly)
        let proxy = try spec(.object(["url": .string("afp://192.0.2.1/Files"), "kind": .string("remote_afp")]))
        #expect(proxy.isRemoteAFP && access(proxy).guestReadOnly)

        // The setting is saved, and a share saved without it keeps guest write access.
        let data = try JSONEncoder().encode(closed)
        #expect(try JSONDecoder().decode(SharedVolumeConfig.self, from: data).guestReadOnly)
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old["guestReadOnly"] = nil
        let restored = try JSONDecoder().decode(
            SharedVolumeConfig.self, from: JSONSerialization.data(withJSONObject: old)
        )
        #expect(!restored.guestReadOnly && !access(restored).guestReadOnly)
    }

    @Test("The temporary copy for Copy Items is removed once it is not needed")
    func stagedCopy() throws {
        func staged() throws -> URL {
            let url = try makeFolder(StagedItem.folderPrefix).appendingPathComponent("ResEdit")
            try Data("x".utf8).write(to: url)
            return url
        }
        let ana = ANAService()
        let first = try staged(), second = try staged()
        ana.setCopySource(first, isStaged: true)
        ana.setCopySource(second, isStaged: true)
        #expect(!exists(first.deletingLastPathComponent()))
        #expect(ana.copyItemsSourcePathDraft == second.path)

        // Copying takes the file over; cancelling removes it.
        #expect(ana.takeStagedCopyItem(at: second.path) == second)
        #expect(exists(second))
        ana.setCopySource(second, isStaged: true)
        ana.discardStagedCopyItem()
        #expect(!exists(second.deletingLastPathComponent()))
        #expect(ana.copyItemsSourcePathDraft.isEmpty)

        // A file the user chose is never removed.
        let own = try makeFolder().appendingPathComponent("own")
        try Data("x".utf8).write(to: own)
        ana.setCopySource(own)
        ana.discardStagedCopyItem()
        StagedItem.remove(at: own)
        #expect(exists(own))
        try FileManager.default.removeItem(at: own.deletingLastPathComponent())
    }

    @Test("The Network Map is built again only when its input changes")
    func mapCache() {
        var cache = NetworkMapBuildCache()
        var input = NetworkMapInput(hubName: "Desk")
        let first = cache.update(for: input), second = cache.update(for: input)
        #expect(first && !second)
        let snapshot = cache.snapshot
        let layout = cache.layout(.topDown)
        #expect(layout == NetworkMapLayoutEngine.layout(snapshot: snapshot, orientation: .topDown))

        input.tcpServers = [NetworkMapTCPServerInput(id: "quadra", name: "Quadra", host: "192.0.2.1", port: 548)]
        let third = cache.update(for: input)
        #expect(third)
        #expect(cache.snapshot == NetworkMapSnapshot.build(from: input))
        let newLayout = cache.layout(.topDown)
        #expect(newLayout != layout)
    }
}
