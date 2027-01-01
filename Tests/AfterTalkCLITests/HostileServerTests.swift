// HostileServerTests.swift
// AfterTalkCLITests
//
// `aft afp connect` against a server that answers with impossible numbers.

#if !os(WASI)

import AFPServer
import Foundation
import TestSupport
import Testing

/// A folder with files that claim to be as large as AFP 3 can say, in a folder that contains itself.
private actor HugeFilesVolume: AFPServerVolume {
    nonisolated let name = "Disk"
    nonisolated let volumeID: UInt16 = 1
    nonisolated let isReadOnly = true

    private func item(_ name: String, id: UInt32, isDirectory: Bool) -> ServerFileInfo {
        var info = ServerFileInfo()
        info.nodeID = id
        info.parentDirectoryID = 2
        info.isDirectory = isDirectory
        info.name = name
        if !isDirectory {
            info.dataForkLength = .max - 1
            info.resourceForkLength = .max - 1
        }
        return info
    }

    func getVolumeInfo() async -> VolumeInfo { VolumeInfo() }
    func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        [item("One", id: 20, isDirectory: false), item("Two", id: 21, isDirectory: false), item("Loop", id: 22, isDirectory: true)]
    }
    func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        switch path {
        case "": item(name, id: directoryID, isDirectory: true)
        case "Loop": item(path, id: 22, isDirectory: true)
        case "One": item(path, id: 20, isDirectory: false)
        default: throw AFPVolumeError.objectNotFound
        }
    }
    func createFile(directoryID: UInt32, name: String) async throws {}
    func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 { 0 }
    func delete(directoryID: UInt32, path: String) async throws {}
    func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {}
    func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        throw AFPVolumeError.accessDenied
    }
}

@Suite("aft: a server with impossible answers", .timeLimit(.minutes(3)))
struct HostileServerTests {
    @Test("Sizes near the largest number and a folder that contains itself do not end the program")
    func hugeSizes() async throws {
        let server = try await AFPServerCore(
            config: AFPServerConfig.build(
                serverName: "Huge", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, enableSLP: false, supportedVersions: ["AFP3.2", "AFP3.1", "AFPX03"], allowGuest: true
            ),
            volumes: [HugeFilesVolume()]
        )
        let task = Task<Void, Never> { _ = try? await server.start() }
        await server.waitUntilListening()
        let port = try #require(await server.boundTCPPort)
        let computer = try AftComputer("hostile")
        defer { computer.remove() }

        for (command, expected) in [
            ("stat One", "Size: \(Int64.max) bytes"), ("size One", "Total:"), ("size", "Files:         4"), ("size Loop", "Files:         2"),
        ] {
            let result = try await computer.aft([
                "afp", "connect", "--host", "127.0.0.1", "--port", "\(port)", "--guest", "--volume", "Disk", "--command", command,
            ])
            #expect(result.exitCode == 0, "\(result)")
            #expect(result.output.contains(expected), "\(result)")
        }
        // The file cannot be read, so this fails, but not with a crash (a signal's code is above 128).
        let get = try await computer.aft([
            "afp", "connect", "--host", "127.0.0.1", "--port", "\(port)", "--guest", "--volume", "Disk", "--command", "get One",
        ])
        #expect((1...127).contains(get.exitCode), "\(get)")
        await server.stop()
        task.cancel()
    }
}

#endif
