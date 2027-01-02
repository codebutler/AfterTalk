// RemoteManagementServiceTests.swift
// AfterTalkGUITests

import Foundation
import Testing
import AfterTalkDaemon
import AppleTalkP2P
@testable import AfterTalkGUI

@Suite("Remote management settings and backup folders")
@MainActor
struct RemoteManagementServiceTests {
    private func makeConfigURL(_ config: DaemonConfig? = nil) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("daemon.json")
        if let config { try DaemonConfigStore.save(config, to: url) }
        return url
    }

    private func admin(_ name: String) -> AuthorizedAdminKey {
        AuthorizedAdminKey(
            peerID: "aft1\(name)", fingerprint: "0000-0000", label: name, role: .admin, addedAt: Date()
        )
    }

    @Test("Saving a switch keeps what another process changed in the meantime")
    func keepsOtherChanges() async throws {
        var config = DaemonConfig()
        config.remoteManagement.authorizedAdmins = [admin("alice"), admin("bob")]
        config.remoteManagement.lanFallback.certificatePath = "/etc/cert.pem"
        let url = try makeConfigURL(config)
        let service = RemoteManagementService(configURL: url)
        #expect(service.authorizedAdmins.count == 2)

        // `aft daemon keys revoke` runs while the settings window shows both keys.
        try await DaemonConfigStore.update(at: url) {
            $0.remoteManagement.authorizedAdmins.removeAll { $0.label == "alice" }
            $0.remoteManagement.allowedBrowseRoots = ["/srv"]
        }
        service.allowMCPTunneling = false
        service.persistConfig()
        await service.lastSave?.value

        let saved = try DaemonConfigStore.load(from: url).remoteManagement
        #expect(saved.authorizedAdmins.map(\.label) == ["bob"])
        #expect(saved.allowedBrowseRoots == ["/srv"])
        #expect(!saved.allowMCPTunneling)
        #expect(saved.lanFallback.certificatePath == "/etc/cert.pem")
        #expect(service.authorizedAdmins.map(\.label) == ["bob"])

        service.selectedAdminIndex = 0
        service.revokeSelectedAdmin()
        service.addAllowedBrowseRoot("/home")
        await service.lastSave?.value
        let after = try DaemonConfigStore.load(from: url).remoteManagement
        #expect(after.authorizedAdmins.isEmpty && after.allowedBrowseRoots == ["/srv", "/home"])
        #expect(service.selectedAdminIndex == -1 && service.errorMessage.isEmpty)
    }

    @Test("Saving one switch does not undo another that was changed on the admin page")
    func keepsOtherSwitches() async throws {
        var config = DaemonConfig()
        config.remoteManagement.enabled = true
        config.remoteManagement.authorizedAdmins = [admin("alice"), admin("bob")]
        let url = try makeConfigURL(config)
        let service = RemoteManagementService(configURL: url)
        service.selectedAdminIndex = 1

        // The admin page turns the service off while the settings window still shows it on.
        try await DaemonConfigStore.update(at: url) {
            $0.remoteManagement.enabled = false
            $0.remoteManagement.authorizedAdmins.removeAll { $0.label == "alice" }
        }
        service.allowMCPTunneling.toggle()
        service.persistConfig()
        await service.lastSave?.value

        let saved = try DaemonConfigStore.load(from: url).remoteManagement
        #expect(!saved.enabled && saved.allowMCPTunneling != config.remoteManagement.allowMCPTunneling)
        // The window follows: the switch, and the selected key in its new row.
        #expect(!service.isRunning)
        #expect(service.selectedAdminIndex == 0 && service.authorizedAdmins[0].label == "bob")
    }

    @Test("Editing an invite changes only that invite and never brings back a used one")
    func pendingInvite() async throws {
        let (_, pending, created) = try AdminPairingAuthority.generateInvite(
            daemonIdentity: NodeIdentity(), hostName: "Studio"
        )
        var config = DaemonConfig()
        config.remoteManagement.pendingInvites = [pending]
        let url = try makeConfigURL(config)
        let service = RemoteManagementService(configURL: url)
        service.generatedAdminKey = created.adminKey
        service.inviteLabel = " MacBook "
        service.inviteRoleIndex = 1
        service.updatePendingInvite()
        await service.lastSave?.value
        let invite = try #require(DaemonConfigStore.load(from: url).remoteManagement.pendingInvites.first)
        #expect(invite.label == "MacBook" && invite.role == .readOnly)

        try await DaemonConfigStore.update(at: url) { $0.remoteManagement.pendingInvites = [] }
        service.updatePendingInvite()
        await service.lastSave?.value
        #expect(try DaemonConfigStore.load(from: url).remoteManagement.pendingInvites.isEmpty)
    }

    @Test("A damaged daemon.json is reported and left alone")
    func damagedFile() async throws {
        let url = try makeConfigURL()
        try Data("{".utf8).write(to: url)
        let service = RemoteManagementService(configURL: url)
        service.persistConfig()
        await service.lastSave?.value
        #expect(!service.errorMessage.isEmpty)
        #expect(try Data(contentsOf: url) == Data("{".utf8))
    }

    @Test("Two targets for one server get different default folders")
    func backupFolders() {
        let first = BackupService.defaultDestination(name: "Quadra", jobID: UUID().uuidString)
        let second = BackupService.defaultDestination(name: "Quadra", jobID: UUID().uuidString)
        #expect(first != second)
        let base = BackupService.defaultBackupBaseDirectory().path
        for name in ["Quadra", "a/b", ".."] {
            let folder = URL(fileURLWithPath: BackupService.defaultDestination(name: name, jobID: "12345678-9"))
            #expect(folder.deletingLastPathComponent().standardizedFileURL.path == base)
            #expect(folder.lastPathComponent.hasSuffix("-12345678"))
        }
    }

    @Test("What another program changes shows up without a restart, and typed settings stay")
    func refreshes() async throws {
        var config = DaemonConfig()
        config.remoteManagement.authorizedAdmins = [admin("alice"), admin("bob")]
        let url = try makeConfigURL(config)
        let service = RemoteManagementService(configURL: url)
        service.selectedAdminIndex = 1
        service.lanPort = "9"
        let carol = admin("carol")
        try await DaemonConfigStore.update(at: url) {
            $0.remoteManagement.authorizedAdmins.insert(carol, at: 0)
        }
        await service.refresh()
        #expect(service.authorizedAdmins.map(\.label) == ["carol", "alice", "bob"])
        #expect(service.selectedAdminIndex == 2)
        #expect(service.lanPort == "9")
    }

    @Test("Text that is no port is not saved, and says so", arguments: ["70000", "abc", "0", ""])
    func invalidPort(text: String) async throws {
        var config = DaemonConfig()
        config.remoteManagement.lanFallback.enabled = true
        config.remoteManagement.lanFallback.port = 9000
        let url = try makeConfigURL(config)
        let service = RemoteManagementService(configURL: url)
        #expect(service.lanPortError == "")
        service.lanPort = "9001"
        service.persistConfig()
        service.lanPort = text
        service.allowMCPTunneling.toggle()
        service.persistConfig()
        await service.lastSave?.value
        let saved = try DaemonConfigStore.load(from: url).remoteManagement
        #expect(saved.lanFallback.port == 9001)
        #expect(saved.allowMCPTunneling == service.allowMCPTunneling)
        #expect(service.lanPort == text)
        #expect(service.lanPortError.contains("stays 9001"))
        service.lanPort = "9002"
        service.persistConfig()
        await service.lastSave?.value
        #expect(try DaemonConfigStore.load(from: url).remoteManagement.lanFallback.port == 9002)
        #expect(service.lanPortError == "")
    }

    @Test("A click on a backup target leaves the values of an open dialog alone")
    func selectDuringDialog() {
        let service = BackupService()
        service.openAddTargetModal(savedServers: [], defaultInterface: "")
        service.draftName = "Quadra"
        let id = service.draftJobID
        service.selectJob(at: 0)
        service.selectJob(at: -1)
        #expect(service.draftName == "Quadra" && service.draftJobID == id && service.showTargetModal)
    }

    @Test("A switch that is clicked while the file is read keeps its new position")
    func clickDuringRefresh() async throws {
        let url = try makeConfigURL()
        let service = RemoteManagementService(configURL: url)
        let wanted = !service.allowMCPTunneling
        let refresh = Task { await service.refresh() }
        await Task.yield()
        service.allowMCPTunneling = wanted
        service.persistConfig()
        await refresh.value
        #expect(service.allowMCPTunneling == wanted)
        await service.lastSave?.value
        #expect(service.allowMCPTunneling == wanted)
        #expect(try DaemonConfigStore.load(from: url).remoteManagement.allowMCPTunneling == wanted)
    }
}
