// FileSharingServiceTests.swift
// AfterTalkGUITests

import AFPServer
import AFPSession
import AppleTalkCore
import AppleTalkP2P
import Foundation
import Shared
import Testing
import TestSupport
@testable import AfterTalkGUI

@MainActor
@Suite("Sharing folders from the app", .serialized)
struct FileSharingServiceTests {
    @Test("A TCP port that is not valid is refused, unless TCP is off", arguments: ["", "abc", "0", "70000", "-1"])
    func invalidPort(port: String) async throws {
        try await sharing { sharing, networks in
            sharing.tcpPort = port
            sharing.start(on: networks)
            #expect(sharing.errorMessage == "Enter a valid TCP port (1–65535).")
            #expect(!sharing.isStarting && !sharing.isRunning)

            sharing.enableTCP = false
            sharing.start(on: networks)
            #expect(sharing.errorMessage == "" && sharing.isStarting)
        }
    }

    @Test("What is changed while AppleShare starts reaches the server")
    func changesWhileStarting() async throws {
        try await sharing { sharing, networks in
            sharing.start(on: networks)
            #expect(sharing.isStarting)
            sharing.addVolume(name: "New", path: sharing.volumes[0].path + "/New")
            #expect(sharing.errorMessage == "")
            sharing.addVolume(name: "Brief", path: sharing.volumes[0].path + "/Brief")
            sharing.updateVolume(at: 1, name: "Renamed", isReadOnly: true)
            sharing.updateVolume(at: 2, isReadOnly: true)
            sharing.selectedVolumeIndex = 3
            sharing.removeSelectedVolume()
            sharing.selectedVolumeIndex = 0
            sharing.removeSelectedVolume()
            try await wait { sharing.isRunning }
            let shared = await sharing.activeVolumeSnapshots()
            #expect(shared.map(\.name) == ["Renamed", "New"] && shared.allSatisfy(\.isReadOnly))
            #expect(Set(sharing.liveVolumeIDs.values) == Set(shared.map(\.volumeID)))
        }
    }

    @Test("Quick changes end as they look in the app")
    func quickChanges() async throws {
        try await sharing { sharing, networks in
            sharing.start(on: networks)
            try await wait { sharing.isRunning }
            let path = sharing.volumes[0].path + "/New"
            for _ in 0..<5 {
                sharing.addVolume(name: "New", path: path)
                sharing.updateVolume(at: 2, isReadOnly: true)
                sharing.removeSelectedVolume()
            }
            sharing.addVolume(name: "Last", path: path)
            sharing.updateVolume(at: 2, isReadOnly: true)
            // This one returns when the changes before it are made.
            #expect(await sharing.updateVolumeLive(name: "Last", guestReadOnly: true))
            let shared = await sharing.activeVolumeSnapshots()
            #expect(shared.map(\.name) == ["First", "Second", "Last"] && shared.last?.isReadOnly == true)
        }
    }

    @Test("A cancelled shutdown leaves AppleShare on, also for the next start of the app")
    func cancelledShutdown() async throws {
        try await sharing { sharing, networks in
            sharing.start(on: networks)
            try await wait { sharing.isRunning }
            let status = sharing.statusMessage
            var wasStopped: Bool?
            let stopping = Task { wasStopped = await sharing.stopAndWait(graceSeconds: 180) }
            // A cancel before the countdown has begun does nothing.
            try await wait {
                _ = await sharing.cancelShutdown()
                return wasStopped != nil
            }
            await stopping.value
            #expect(wasStopped == false)
            #expect(sharing.isRunning && sharing.autoStart && sharing.statusMessage == status)
            try await Task.sleep(for: .milliseconds(100))
            #expect(sharing.isRunning)

            #expect(await sharing.stopAndWait())
            #expect(!sharing.isRunning && !sharing.autoStart)
        }
    }

    @Test("What a peer may do with a share ends with the share, also when another one gets its name")
    func overridesOfRemovedShare() async throws {
        try await sharing { sharing, _ in
            let store = TrustStore(storageURL: nil)
            let peer = String(repeating: "a", count: 64)
            _ = store.recordIncomingRequest(
                peerID: peer, displayName: "Ann", zoneName: "", note: "", inviteToken: nil, privacyPolicy: .directoryAndCodes
            )
            _ = store.approveIncoming(peerID: peer, shareOverrides: [:])
            let manager = P2PManager(identity: try NodeIdentity(), trustStore: store)
            sharing.p2pManagerProvider = { manager }
            func allow(_ name: String) { store.setShareOverride(peerID: peer, shareName: name, level: .readWrite) }
            var allowed: [String] { store.trustedPeers[0].shareOverrides.keys.sorted() }

            allow("First")
            allow("Second")
            sharing.selectedVolumeIndex = 0
            sharing.removeSelectedVolume()
            #expect(allowed == ["Second"])

            // The same name for another folder.
            let second = sharing.volumes[0]
            sharing.replaceVolume(second.id, withFolderAt: second.path + "/New", name: "Second")
            #expect(sharing.volumes.map(\.name) == ["Second"] && sharing.volumes[0].path.hasSuffix("/Second/New"))
            #expect(allowed.isEmpty)

            // A bridged volume keeps them while it is the same volume.
            var config = RemoteAFPProxyConfig(host: "127.0.0.1", remoteVolume: "Attic", displayName: "Old Mac", isGuest: true)
            let bridged = sharing.addProxyVolume(config: config)
            @MainActor func update() {
                sharing.updateProxyVolume(
                    id: bridged.id, config: config, password: nil, keepExistingPassword: false,
                    p2pAudience: .localLANOnly, guestReadOnly: true
                )
            }
            allow("Old Mac")
            config.host = "LOCALHOST"
            update()
            #expect(allowed.isEmpty)
            allow("Old Mac")
            config.host = "localhost"
            update()
            #expect(allowed == ["Old Mac"])
            config.remoteVolume = "Cellar"
            update()
            #expect(allowed.isEmpty)
        }
    }

    @Test("A volume of another server opens read-only when its box is checked")
    func readOnlyBridge() async throws {
        try await sharing { sharing, _ in
            let config = RemoteAFPProxyConfig(host: "127.0.0.1", remoteVolume: "Attic", isGuest: true)
            _ = sharing.addProxyVolume(config: config)
            let index = sharing.volumes.count - 1
            for isReadOnly in [true, false] {
                sharing.updateVolume(at: index, isReadOnly: isReadOnly)
                #expect(sharing.volumes[index].isReadOnly == isReadOnly)
                #expect(sharing.volumes[index].remoteAFPConfig?.isReadOnly == isReadOnly)
            }
        }
    }

    @Test("A shared folder that is missing does not keep the others from being shared")
    func missingFolder() async throws {
        try await sharing { sharing, networks in
            sharing.volumes.append(SharedVolumeConfig(name: "Gone", path: sharing.volumes[0].path + "/Gone"))
            sharing.start(on: networks)
            try await wait { sharing.isRunning || !sharing.errorMessage.isEmpty }
            #expect(sharing.isRunning && sharing.errorMessage == "")
            #expect(sharing.warning.hasPrefix("Not found: Gone."))
        }
    }

    private func sharing(
        _ body: (FileSharingService, AppleTalkNetworks) async throws -> Void
    ) async throws {
        let folder = try makeTempDir("sharing")
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["Second", "New", "Brief"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try await keepingSettings {
            let sharing = FileSharingService()
            sharing.volumes = [
                SharedVolumeConfig(name: "First", path: folder.path),
                SharedVolumeConfig(name: "Second", path: folder.appendingPathComponent("Second").path),
            ]
            sharing.enableTCP = true
            sharing.tcpHost = "127.0.0.1"
            sharing.tcpPort = "\(try FreePort.tcp())"
            sharing.enableBonjour = false
            sharing.enableSLP = false
            sharing.allowGuest = true
            let networks = try AppleTalkNetworks.only(.appleTalk(LToUDPLink(port: try FreePort.udp())))
            let result: Result<Void, any Error>
            do { result = .success(try await body(sharing, networks)) } catch { result = .failure(error) }
            _ = await sharing.stopAndWait()
            try result.get()
        }
    }

    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<2_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The wait ran out of time")
        throw CancellationError()
    }
}
