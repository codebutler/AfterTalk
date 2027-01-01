// FileSharingServiceTests.swift
// AfterTalkGUITests

import AFPServer
import AFPSession
import AppleTalkCore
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
            let networks = try AppleTalkNetworks.only(.ltoUDP(port: try FreePort.udp()))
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
