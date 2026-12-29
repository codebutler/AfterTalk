// BackupMCPTests.swift
// AfterTalkMCPTests
//
// End-to-end MCP server tests for scheduled incremental AFP backups
// via the unified `service_*` surface (`kind: "backup"`).

#if !os(WASI)
import Foundation
import Testing
import MCP
import AFPProtocol
import AFPServer
import AfterTalkClient
@testable import AfterTalkMCP

@Suite("MCP Scheduled AFP Backup Tests", .serialized)
struct BackupMCPTests {

    @Test("MCP service_start(kind: backup), add_job, run_now (loopback AFP), dry_run, list_snapshots, and stop", .timeLimit(.minutes(1)))
    func mcpBackupServiceLifecycleAndLoopbackRun() async throws {
        let fm = FileManager.default
        let sourceDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aftertalk-mcp-bk-src-\(UUID().uuidString)", isDirectory: true)
        let destDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("aftertalk-mcp-bk-dst-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: sourceDir)
            try? fm.removeItem(at: destDir)
        }

        try Data("Vintage Mac document".utf8).write(to: sourceDir.appendingPathComponent("Memo.txt"))

        let volume = LocalFilesystemVolume(name: "Classic HD", volumeID: 1, rootPath: sourceDir, readOnly: false)
        let afpServer = try await AFPServerCore(
            config: AFPServerConfig(
                serverName: "MCP Test Mac",
                enableAppleTalk: false,
                enableTCP: true,
                tcpHost: "127.0.0.1",
                tcpPort: 0,
                advertisedTCPAddresses: ["127.0.0.1"],
                enableBonjour: false,
                supportedVersions: ["AFP2.2", "AFPVersion 2.1"],
                supportedUAMs: ["No User Authent"],
                allowGuest: true
            ),
            volumes: [volume]
        )
        let serverTask = Task<Void, Never> { _ = try? await afpServer.start() }
        await afpServer.waitUntilListening()
        defer {
            Task {
                await afpServer.stop()
                serverTask.cancel()
            }
        }
        let boundPort = await afpServer.boundTCPPort
        let port = try #require(boundPort)

        let backend = StandaloneMCPBackend()
        let started = try await backend.startService(
            kind: "backup",
            config: ["start_scheduler": .bool(false)],
            serviceID: "bk_test"
        )
        #expect(started.objectValue?["kind"]?.stringValue == "backup")

        // Add backup job via service_action
        let added = try await backend.serviceAction(
            serviceID: "bk_test",
            action: "add_job",
            params: [
                "job_id": .string("mac_classic"),
                "name": .string("Classic Mac"),
                "host": .string("127.0.0.1"),
                "port": .int(Int(port)),
                "transport": .string("tcp"),
                "volume": .string("Classic HD"),
                "destination": .string(destDir.path),
                "schedule": .string("daily"),
                "guest": .bool(true),
            ]
        )
        #expect(added.objectValue?["ok"]?.boolValue == true)

        // Dry run first -> no snapshots persisted
        let dryResult = try await backend.serviceAction(
            serviceID: "bk_test",
            action: "run_now",
            params: ["job_id": .string("mac_classic"), "dry_run": .bool(true)]
        )
        #expect(dryResult.objectValue?["snapshot"]?.objectValue?["status"]?.stringValue == "dryRun")
        #expect(dryResult.objectValue?["snapshot"]?.objectValue?["filesCopied"]?.intValue == 1)

        // Full backup run
        let run1 = try await backend.serviceAction(
            serviceID: "bk_test",
            action: "run_now",
            params: ["job_id": .string("mac_classic")]
        )
        #expect(run1.objectValue?["ok"]?.boolValue == true)
        #expect(run1.objectValue?["snapshot"]?.objectValue?["filesCopied"]?.intValue == 1)

        // Incremental run -> 0 copied, 1 skipped
        let run2 = try await backend.serviceAction(
            serviceID: "bk_test",
            action: "run_now",
            params: ["job_id": .string("mac_classic")]
        )
        #expect(run2.objectValue?["snapshot"]?.objectValue?["filesCopied"]?.intValue == 0)
        #expect(run2.objectValue?["snapshot"]?.objectValue?["filesSkipped"]?.intValue == 1)

        // List snapshots via service_action and stateless destination lookup
        let snaps = try await backend.serviceAction(
            serviceID: "bk_test",
            action: "list_snapshots",
            params: ["job_id": .string("mac_classic")]
        )
        #expect(snaps.objectValue?["count"]?.intValue == 2)

        let statelessSnaps = try await backend.serviceAction(
            serviceID: "backup",
            action: "list_snapshots",
            params: ["destination": .string(destDir.path)]
        )
        #expect(statelessSnaps.objectValue?["count"]?.intValue == 2)

        let stopped = try await backend.stopService(serviceID: "bk_test", graceSeconds: nil, message: nil)
        #expect(stopped.objectValue?["stopped"]?.boolValue == true)
    }
}
#endif
