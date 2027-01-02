// TransferSafetyTests.swift
// AfterTalkGUITests

import Foundation
import Testing
import AFPProtocol
import AFPServer
import AFPSession
import AfterTalkClient
import AfterTalkDaemon
import AfterTalkMCP
import AppleNetworkAssistant
import AppleTalkCore
import AppleTalkP2P
import ClassicMacArchives
import MCP
import PPCToolbox
import RetroProxy
import Shared
import TimbuktuProtocol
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

    @Test("A drop goes to the window under the pointer, never to one behind it")
    func dropTarget() {
        func session(readOnly: Bool = false) -> BrowserSession {
            BrowserSession(
                client: AFPClient(transport: DemoNoOpAFPTransport()), volumeID: 1,
                volumeName: "Macintosh HD", serverName: "Quadra", ownsVolume: false, isReadOnly: readOnly
            )
        }
        let source = session(), other = session(), locked = session(readOnly: true)
        let sessions = [other, source, locked]
        let payload = ActiveDragPayload(sourceSession: source, items: [])
        func target(under window: BrowserSession?) -> BrowserSession? {
            AppState.crossWindowDropTarget(for: payload, among: sessions) { $0 === window }
        }
        #expect(target(under: source) == nil, "tidying icons inside one window moves nothing elsewhere")
        #expect(target(under: other) === other)
        #expect(target(under: locked) == nil)
        #expect(target(under: nil) == nil, "another kind of window, or the desktop")
    }

    @Test("Files dropped from the desktop go to the window under the pointer, not to Settings behind it")
    func dropOnSettingsOrBrowser() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = AppState()
        app.fileSharingService.volumes = []
        app.showSettings = true
        app.selectedSettingsTab = SettingsPane.appleShare.rawValue
        let browser = BrowserSession(
            client: AFPClient(transport: DemoNoOpAFPTransport()), volumeID: 1,
            volumeName: "Macintosh HD", serverName: "Quadra", ownsVolume: false, isReadOnly: true
        )
        app.browserSessions = [browser]
        app.handleDroppedFiles([folder], onWindow: "###browser_\(browser.id)", at: nil)
        #expect(app.fileSharingService.volumes.isEmpty)
        app.handleDroppedFiles([folder], onWindow: AfterTalkWindowID.settings, at: nil)
        #expect(app.fileSharingService.volumes.map(\.name) == [folder.lastPathComponent])
    }

    @Test("Unpacking a Mac .zip to a local folder keeps the files that are there")
    func unpackZipKeepsFiles() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func unpack(_ entries: [MacZipEntry]) throws {
            let archive = try ClassicMacUnpacker.unpack(
                dataFork: MacZipArchive.encode(entries), filename: "Archive.zip", options: .outerArchiveOnly
            )
            _ = try BrowserSession.writeUnpackedResultLocally(archive, to: folder, onStatus: { _, _, _ in })
        }
        func contents(_ path: String) throws -> String {
            String(decoding: try Data(contentsOf: folder.appendingPathComponent(path)), as: UTF8.self)
        }
        let readMe = MacZipEntry(pathComponents: ["ReadMe"], dataFork: Data("new".utf8))
        let nested = [
            MacZipEntry(pathComponents: ["App"], isDirectory: true),
            MacZipEntry(pathComponents: ["App", "One"], dataFork: Data("1".utf8)),
            MacZipEntry(pathComponents: ["App", "Two"], dataFork: Data("2".utf8)),
        ]
        try Data("mine".utf8).write(to: folder.appendingPathComponent("ReadMe"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("App"), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: folder.appendingPathComponent("App/One"))

        try unpack([readMe])
        #expect(try contents("ReadMe") == "mine")
        #expect(try contents("ReadMe 2") == "new")

        try unpack(nested)
        #expect(try contents("App/One") == "mine")
        #expect(try contents("App 2/One") == "1")
        #expect(try contents("App 2/Two") == "2")

        // Several top-level items go into a folder of their own, a new one each time.
        try unpack([readMe] + nested)
        try Data("edited".utf8).write(to: folder.appendingPathComponent("Archive Folder/ReadMe"))
        try unpack([readMe] + nested)
        #expect(try contents("Archive Folder/ReadMe") == "edited")
        #expect(try contents("Archive Folder 2/App/Two") == "2")

        // The AppleDouble companion of another file, which has no main file here.
        try Data("mine".utf8).write(to: folder.appendingPathComponent("._Notes"))
        try unpack([MacZipEntry(pathComponents: ["Notes"], dataFork: Data("new".utf8), resourceFork: Data([1, 2]))])
        #expect(try contents("._Notes") == "mine")
        #if !os(macOS)
        #expect(try contents("Notes 2") == "new")
        #endif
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
        #expect(prompt?.isQuitting == false)
        #expect(idle.isOpen && busy.isOpen)
        let quit = CloseDuringTransferPrompt(quittingWith: [idle, busy], services: ["AppleShare"])
        #expect(quit?.message.contains("quit AfterTalk") == true)
        #expect(quit?.message.contains("services are running") == true)
        #expect(quit?.detail == "System.img, AppleShare")
        #expect(CloseDuringTransferPrompt(quittingWith: [busy], services: [])?.detail == "System.img")
        #expect(CloseDuringTransferPrompt(quittingWith: [], services: []) == nil)
    }

    @Test("Quitting asks while a service is running")
    func quitWithServices() {
        let quit = CloseDuringTransferPrompt(quittingWith: [], services: ["AppleShare", "Retro Proxy"])
        #expect(quit?.detail == "AppleShare, Retro Proxy")
        #expect(quit?.isQuitting == true)
    }

    @Test("A password is sent unencrypted only after the server requires it and the user agrees")
    func cleartextLogin() async throws {
        struct Refused: Error {}
        var logins: [Bool] = [], questions = 0
        func attempt(first: (any Error)?, answer: Bool) async throws {
            logins = []
            questions = 0
            try await CleartextLogin.run(
                login: { allowed in
                    logins.append(allowed)
                    if !allowed, let first { throw first }
                },
                confirm: {
                    questions += 1
                    return answer
                }
            )
        }
        try await attempt(first: nil, answer: true)
        #expect(logins == [false] && questions == 0)

        try await attempt(first: AFPError.cleartextPasswordRequired, answer: true)
        #expect(logins == [false, true] && questions == 1)

        await #expect(throws: CancellationError.self) {
            try await attempt(first: AFPError.cleartextPasswordRequired, answer: false)
        }
        #expect(logins == [false] && questions == 1)

        await #expect(throws: Refused.self) { try await attempt(first: Refused(), answer: true) }
        #expect(logins == [false] && questions == 0)
    }

    @Test("Guests get write access to a share only while its setting is on")
    func shareEditorGuestAccess() {
        let sharing = FileSharingService()
        sharing.allowGuest = true
        sharing.readOnly = false
        sharing.volumes = [SharedVolumeConfig(name: "Files", path: "/tmp")]
        #expect(sharing.access(for: sharing.volumes[0]).guestReadOnly)
        sharing.volumes[0].guestReadOnly = false
        #expect(!sharing.access(for: sharing.volumes[0]).guestReadOnly)
        sharing.volumes[0].isReadOnly = true
        #expect(sharing.access(for: sharing.volumes[0]).guestReadOnly)
    }

    @Test("AppleShare is off as soon as it is stopped, and can start again at once", .timeLimit(.minutes(1)))
    func restartFileSharing() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let sharing = FileSharingService(persistsSettings: false)
        let networks = try AppleTalkNetworks.only(.appleTalk(LToUDPLink(port: try FreePort.udp())))
        sharing.volumes = [SharedVolumeConfig(name: "Files", path: folder.path)]
        sharing.enableTCP = true
        sharing.tcpHost = "127.0.0.1"
        sharing.tcpPort = "0"
        sharing.enableBonjour = false
        sharing.enableSLP = false
        sharing.allowGuest = true
        var servers = 0
        sharing.onServerStateChanged = { if $0 != nil { servers += 1 } }
        for round in 1...2 {
            sharing.start(on: networks, allowEphemeralPort: true)
            while sharing.isStarting { try? await Task.sleep(for: .milliseconds(5)) }
            #expect(sharing.isRunning && sharing.boundTCPPort != 0)
            #expect(sharing.networks.count == 1 && sharing.networkWarning.isEmpty)
            if round == 1 {
                #expect(servers == 1)
                // Keeps the options, without which port 0 would be refused.
                sharing.restart(on: networks)
                #expect(sharing.errorMessage.isEmpty)
                while sharing.isStarting { try? await Task.sleep(for: .milliseconds(5)) }
                #expect(sharing.isRunning && servers == 2)
                // Stop and immediately rebind this same port with Ethernet available.
                sharing.tcpPort = String(sharing.boundTCPPort)
            } else {
                #expect(servers == 3)
                #expect(String(sharing.boundTCPPort) == sharing.tcpPort)
            }
            sharing.stop(persistStop: false)
            #expect(!sharing.isRunning && sharing.serverCore == nil && sharing.statusMessage == "AppleShare is off.")
        }
        await sharing.runner.waitUntilStopped()
    }

    @Test("A password changed from a Mac is the one that the next start uses")
    @MainActor func changedSharingPassword() throws {
        let sharing = FileSharingService(persistsSettings: false)
        sharing.authUsername = " pat "
        sharing.authPassword = "old"
        // "é" in Mac Roman.
        try sharing.saveChangedPassword([0x8E, 0x31], of: "pat")
        #expect(sharing.authPassword == "\u{E9}1")
        #expect(throws: AFPVolumeError.self) { try sharing.saveChangedPassword([0x31], of: "kim") }
        #expect(sharing.authPassword == "\u{E9}1")
    }

    @Test("AppleShare and dial-in refuse to start with an account that has no password")
    func emptyPasswordStart() {
        let sharing = FileSharingService()
        sharing.volumes = [SharedVolumeConfig(name: "Files", path: NSTemporaryDirectory())]
        sharing.enableTCP = true
        sharing.tcpPort = "0"
        sharing.authUsername = "alice"
        sharing.authPassword = ""
        sharing.start(on: .all(), allowEphemeralPort: true)
        #expect(!sharing.isStarting && !sharing.isRunning)
        #expect(sharing.errorMessage == SharingAccounts.missingPasswordMessage(
            account: "alice", service: "AppleShare"
        ))

        let dialIn = ARAPSharingService()
        dialIn.enableSerial = false
        dialIn.enableTCP = true
        dialIn.registeredUsername = "alice"
        dialIn.registeredPassword = ""
        dialIn.start()
        #expect(!dialIn.isStarting && !dialIn.isRunning)
        #expect(dialIn.errorMessage == dialIn.missingPasswordMessage)
        #expect(!dialIn.errorMessage.isEmpty)
    }

    @Test("Dial-in is local and closed to guests by default")
    func dialInDefaults() {
        let key = ARAPSharingService.settings.key
        let saved = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }

        UserDefaults.standard.removeObject(forKey: key)
        let fresh = ARAPSharingService()
        #expect(!fresh.allowGuest && !fresh.acceptsOtherComputers)
        #expect(fresh.tcpBindHost == "127.0.0.1")
        #expect(fresh.canStart)
        fresh.start()
        #expect(!fresh.isStarting && !fresh.isRunning)
        #expect(fresh.errorMessage == ARAPSharingService.noAccessMessage)

        fresh.allowGuest = true
        fresh.acceptsOtherComputers = true
        fresh.persistConfig()
        let restored = ARAPSharingService()
        #expect(restored.allowGuest && restored.acceptsOtherComputers)
        #expect(restored.tcpBindHost == "0.0.0.0")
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

    @Test("The Directory shows whether a connection is under way, up, or absent")
    func directoryStatus() {
        func status(_ state: PeerConnectionState?, connecting: Bool = false, version: Int = P2PProtocol.version) -> String {
            var states: [String: PeerConnectionState] = [:]
            states["aa"] = state
            return P2PService.directoryStatus(
                for: DirectoryPeerCard(
                    peerID: "aa", displayName: "A", zoneName: "Z", protocolVersion: version
                ),
                snapshot: P2PSnapshot(connectionStates: states),
                connecting: connecting ? ["aa"] : []
            )
        }
        #expect(status(nil) == "Online")
        #expect(status(nil, connecting: true) == "Connecting...")
        // Sending the hello is not a connection; only a link that is up is.
        #expect(status(.connecting, connecting: true) == "Connecting...")
        #expect(status(.connectedDirect(latencyMs: nil), connecting: true) == "Connected")
        #expect(status(.connectedRelayed(latencyMs: 40)) == "Connected")
        #expect(status(.offline) == "Online")
        // Either the listing or the peer's reply shows that it is on another version.
        #expect(status(nil, version: P2PProtocol.version - 1) == "Incompatible")
        #expect(status(nil, version: P2PProtocol.version + 1) == "Incompatible")
        #expect(status(.incompatible(.peerIsOutdated), connecting: true) == "Incompatible")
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

    @Test("Guests cannot write to a share unless it says so")
    func guestAccess() throws {
        let sharing = FileSharingService()
        sharing.allowGuest = true
        sharing.readOnly = false
        let closed = SharedVolumeConfig(name: "A", path: "/tmp")
        #expect(closed.guestReadOnly && !closed.isReadOnly)
        #expect(sharing.access(for: closed).guestReadOnly && sharing.access(for: closed).guestAllowed)
        let open = SharedVolumeConfig(name: "B", path: "/tmp", guestReadOnly: false)
        #expect(!sharing.access(for: open).guestReadOnly)

        // The setting is saved.
        let data = try JSONEncoder().encode(open)
        #expect(try !JSONDecoder().decode(SharedVolumeConfig.self, from: data).guestReadOnly)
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

    @Test("A scan in the background never moves the selection to another Mac")
    func chooserScanKeepsSelection() {
        func entry(_ name: String, node: UInt8) -> PPCHostEntry {
            PPCHostEntry(host: PPCHost(name: name, address: AppleTalkAddress(network: 1, node: node, socket: 3)), interface: "en0")
        }
        let quadra = entry("Quadra", node: 5), classic = entry("Classic", node: 6)
        let service = PPCService()
        service.applyChooserScan([classic, quadra])
        #expect(service.selectedHost == classic)
        service.selectedHostIndex = 1
        // The scan finds the Macs in another order, then misses the selected one.
        service.applyChooserScan([quadra, classic])
        #expect(service.selectedHost == quadra)
        service.applyChooserScan([classic])
        #expect(service.selectedHost == quadra)
        #expect(service.hosts.contains(classic))
    }

    @Test("A status update does not change what is typed in the backup dialog")
    func backupDraftIsKept() {
        func status(_ name: String) -> AFPBackupJobStatus {
            AFPBackupJobStatus(
                job: AFPBackupJobConfig(
                    id: name, name: name, transport: AFPBackupTransportConfig(host: "192.0.2.1"), destinationPath: "/tmp/\(name)"
                ),
                health: .neverBackedUp, isRunning: false, lastSnapshot: nil, lastSuccessfulAt: nil, nextScheduledAt: nil,
                overdueBySeconds: nil, overdueWarning: nil, lastError: nil, snapshotCount: 0, activeProgress: nil
            )
        }
        let snapshot = AFPBackupManagerSnapshot(
            isSchedulerRunning: false, jobs: [status("First"), status("Second")], overdueCount: 0, runningCount: 0
        )
        let service = BackupService()
        service.showTargetModal = true
        service.draftJobID = "New"
        service.draftName = "Typed by hand"
        service.applyManagerSnapshot(snapshot)
        #expect(service.draftJobID == "New")
        #expect(service.draftName == "Typed by hand")
        service.showTargetModal = false
        service.applyManagerSnapshot(snapshot)
        #expect(service.draftJobID == "First")
    }

    @Test("The backup dialog refuses a port or a number of snapshots that is not valid", arguments: [
        ("99999", ""), ("abc", ""), ("", "0"), ("", "many"),
    ])
    func backupDialogChecks(port: String, keep: String) {
        let service = BackupService()
        service.showTargetModal = true
        service.draftName = "Backup"
        service.draftHost = "192.0.2.1"
        service.draftDestinationPath = "/tmp/backup"
        service.draftPort = port
        service.draftKeepCount = keep
        #expect(!service.saveTargetModal())
        #expect(!service.targetModalError.isEmpty)
    }

    @Test("Quitting while only a backup runs asks first")
    func quittingDuringBackup() throws {
        #expect(CloseDuringTransferPrompt(quittingWith: [], services: []) == nil)
        let prompt = try #require(CloseDuringTransferPrompt(quittingWith: [], services: [], backups: ["Quadra"]))
        #expect(prompt.message.contains("A backup is running"))
        #expect(prompt.detail.contains("Quadra"))
        #expect(prompt.isQuitting)
    }

    @Test("A backup of a saved AppleTalk server uses its network, name and zone")
    func backupOfSavedTunnel() throws {
        let saved = SavedServer(
            name: "Quadra", transportType: "aurp", host: "5.10.250", port: 3870, interface: "192.0.2.1",
            aurpLocalPort: 4387, isGuest: true, username: "", lastVolume: "Disk")
        var job = AFPBackupJobConfig(
            name: "Q", transport: AFPBackupTransportConfig(
                transportType: "aurp", host: "5.10.250", port: 3870, savedServerKey: saved.key),
            destinationPath: "/tmp")
        let linked = try BackupService.linked(job, to: [saved])
        #expect(linked.transport.interface == "aurp://192.0.2.1:3870?localPort=4387")
        #expect(linked.transport.serverName == "Quadra")
        // A target that now names a machine of its own doesn't get the saved login.
        job.transport.transportType = "tcp"
        #expect(throws: AFPBackupError.self) { try BackupService.linked(job, to: [saved]) }
    }

    @Test("A server that moved is only followed when there is one with its name in its zone")
    func movedServer() {
        func find(_ found: [(Int, String?)]) -> UInt8? {
            SavedServer.currentAddress(
                savedAs: "5.10.250", zone: "Lab",
                among: found.map { (AppleTalkAddress(network: 5, node: UInt8($0.0), socket: 250), $0.1) })?.node
        }
        #expect(find([]) == nil)
        #expect(find([(11, "Lab")]) == 11)
        #expect(find([(11, "Attic")]) == nil)
        #expect(find([(11, "Lab"), (12, "Lab")]) == nil)
        #expect(find([(11, "Lab"), (10, "Lab")]) == 10)
    }

    @Test("The backup dialog accepts a saved server without a port", arguments: ["ethertalk", "tashtalk"])
    func backupOfSavedServer(transport: String) {
        let service = BackupService()
        service.showTargetModal = true
        service.applySavedServerToTargetModal(SavedServer(
            name: "Quadra", transportType: transport, host: "1.2.128", port: 0, interface: "eth0",
            isGuest: true, username: "", lastVolume: "Data"
        ))
        // The next check refuses the dialog, so that no target is saved on this computer.
        service.draftKeepCount = "0"
        #expect(!service.saveTargetModal())
        #expect(service.targetModalError.contains("snapshots"))
    }

    @Test("A Timbuktu host stays listed while its window is open, also when a scan misses it")
    func openTimbuktuHostIsKept() {
        let service = TimbuktuService()
        let open = TimbuktuHostEntry(endpoint: TimbuktuEndpoint(name: "Open", address: .appleTalk(
            AppleTalkAddress(network: 1, node: 2, socket: 3)
        )))
        let gone = TimbuktuHostEntry(endpoint: TimbuktuEndpoint(name: "Gone", address: .appleTalk(
            AppleTalkAddress(network: 1, node: 4, socket: 3)
        )))
        service.hosts = [open, gone]
        service.remoteWindows = [TimbuktuRemoteScreenWindow(entry: open, controlMode: false)]
        service.mergeDiscoveredAppleTalk([])
        #expect(service.hosts.map(\.endpoint.name) == ["Open"])
        service.promptFlashNote(to: open)
        service.hosts = []
        #expect(service.flashNoteHost === open)
    }

    @Test("A Timbuktu host that a scan missed during the login is listed again with its window")
    func loggedInTimbuktuHostIsListed() {
        let service = TimbuktuService()
        let host = service.addManualIPHost(host: "127.0.0.1", port: 9)
        service.promptAndOpenRemoteScreen(for: host, controlMode: false)
        service.hosts = []
        service.submitAuthModal()
        #expect(service.remoteWindows.map(\.hostID) == [host.id])
        #expect(service.hosts.first === host)
        service.stopAll()
    }

    @Test("An upload keeps the creation date, except where it is only the date of the local copy")
    func uploadedCreationDate() {
        let early = Date(timeIntervalSince1970: 1_000), late = Date(timeIntervalSince1970: 2_000)
        #expect(BrowserSession.localCreationDate(early, modified: late) == early)
        #expect(BrowserSession.localCreationDate(nil, modified: late) == late)
        #if canImport(Darwin)
        #expect(BrowserSession.localCreationDate(late, modified: early) == late)
        #else
        #expect(BrowserSession.localCreationDate(late, modified: early) == early)
        #endif
    }

    @Test("A Network Assistant dialog keeps its computer when the selection changes or a scan misses it")
    func assistantDialogKeepsItsComputer() {
        let service = ANAService()
        let first = ANALabMachine(endpoint: ANAClientEndpoint(name: "First", host: "192.0.2.1"))
        let second = ANALabMachine(endpoint: ANAClientEndpoint(name: "Second", host: "192.0.2.2"))
        service.machines = [first, second]
        service.selectedMachineID = first.id
        service.confirm(.power(.restart), for: first)
        service.selectedMachineID = second.id
        service.machines = [second]
        #expect(service.dialogMachine === first)
    }

    @Test("A folder that is chosen after the backup dialog has closed changes nothing")
    func lateBackupFolder() {
        let service = BackupService()
        let folder = URL(fileURLWithPath: "/tmp/Chosen")
        service.showTargetModal = true
        service.draftJobID = "A"
        service.draftDestinationPath = "/tmp/A"
        service.applyChosenDestination(folder, forDraft: "B")
        #expect(service.draftDestinationPath == "/tmp/A")
        service.showTargetModal = false
        service.applyChosenDestination(folder, forDraft: "A")
        #expect(service.draftDestinationPath == "/tmp/A")
        service.showTargetModal = true
        service.applyChosenDestination(folder, forDraft: "A")
        #expect(service.draftDestinationPath == "/tmp/Chosen")
    }
}
