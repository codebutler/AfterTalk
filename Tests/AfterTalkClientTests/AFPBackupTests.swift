// AFPBackupTests.swift
// AfterTalkClientTests
//
// Comprehensive unit and loopback AFP server integration tests for
// incremental AFP pull-backups, dual-fork + FinderInfo + timestamp preservation,
// hard-linked snapshot deduplication, dry-run mode, retention pruning,
// manifest integrity, overdue health evaluation, and async scheduler lifecycle.

import Foundation
import Testing
import TestSupport
import AFPProtocol
import AFPServer
import AFPSession
import AppleTalkCore
import Shared
import ClassicMacFormats
import Utilities
@testable import AfterTalkClient

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("AFP Scheduled Incremental Backups", .serialized)
struct AFPBackupTests {

    // MARK: - Helpers

    private func makeFinderInfo(type: String, creator: String, flags: UInt16 = 0) -> Data {
        var data = Data(type.utf8.prefix(4))
        while data.count < 4 { data.append(0x20) }
        data.append(contentsOf: creator.utf8.prefix(4))
        while data.count < 8 { data.append(0x20) }
        data.append(UInt8((flags >> 8) & 0xFF))
        data.append(UInt8(flags & 0xFF))
        data.append(Data(repeating: 0, count: 32 - data.count))
        return data
    }

    private func inodeNumber(at url: URL) -> UInt64? {
        #if canImport(Darwin) || canImport(Glibc)
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return UInt64(st.st_ino)
        #else
        return nil
        #endif
    }

    private func startLoopbackAFPServer(volumeRoot: URL, volumeName: String = "Macintosh HD") async throws -> (server: AFPServerCore, task: Task<Void, Never>, port: UInt16) {
        let volume = LocalFilesystemVolume(
            name: volumeName,
            volumeID: 1,
            rootPath: volumeRoot,
            readOnly: false
        )
        let config = AFPServerConfig(
            serverName: "Quadra 800 Test",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            supportedVersions: ["AFP2.2", "AFPVersion 2.1"],
            supportedUAMs: ["No User Authent"],
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let server = try await AFPServerCore(config: config, volumes: [volume])
        let task = Task<Void, Never> { _ = try? await server.start() }
        await server.waitUntilListening()
        let boundPort = await server.boundTCPPort
        let port = try #require(boundPort)
        return (server, task, port)
    }

    private func openGuestSession(port: UInt16, readOnly: Bool = true) async throws -> AFPSession {
        let transport = DSITransport(host: "127.0.0.1", port: port)
        let session = AFPSession(
            config: AFPSessionConfig(transport: .tcp(host: "127.0.0.1", port: port), readOnly: readOnly),
            transport: transport
        )
        try await session.connect()
        try await session.loginGuest()
        return session
    }

    private func writeResourceForkOverAFP(
        port: UInt16,
        volumeName: String = "Macintosh HD",
        fileName: String,
        resourceFork: Data
    ) async throws {
        let session = try await openGuestSession(port: port, readOnly: false)
        defer { Task { await session.disconnect() } }
        try await session.openVolume(volumeName)
        let ref = try await session.openFork(fileName, resourceFork: true, accessMode: .readWrite)
        for offset in stride(from: 0, to: resourceFork.count, by: 32_768) {
            _ = try await session.writeFork(
                ref, offset: Int32(offset), data: resourceFork.dropFirst(offset).prefix(32_768))
        }
        try await session.closeFork(ref)
    }

    private func setFinderInfoOverAFP(
        port: UInt16,
        volumeName: String = "Macintosh HD",
        directoryPath: String = "/",
        fileName: String,
        finderInfo: Data
    ) async throws {
        let session = try await openGuestSession(port: port, readOnly: false)
        defer { Task { await session.disconnect() } }
        try await session.openVolume(volumeName)
        if directoryPath != "/" {
            try await session.changeDirectory(directoryPath)
        }
        guard let volumeID = await session.activeVolumeID else { return }
        let info = try await session.getFileInfo(fileName)
        try await session.afpClient.setFileDirParams(
            volumeID: volumeID,
            directoryID: info.parentDirectoryID,
            path: fileName,
            finderInfo: FinderInfo(data: finderInfo)
        )
    }

    // MARK: - Loopback End-to-End Incremental Backup Tests

    @Test("Full backup, incremental skip (hard-link), modified fork re-copy, dual-fork + FinderInfo + date preservation", .timeLimit(.minutes(1)))
    func fullIncrementalModifiedAndMetadataPreservation() async throws {
        let sourceRoot = try makeTempDir("afp-src")
        let destRoot = try makeTempDir("afp-dst")
        defer {
            try? FileManager.default.removeItem(at: sourceRoot)
            try? FileManager.default.removeItem(at: destRoot)
        }

        // Seed vintage Mac source tree with nested folder, dual-fork app, and text document.
        let docsDir = sourceRoot.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

        let readmeURL = docsDir.appendingPathComponent("ReadMe.txt")
        let readmeData = Data("Welcome to Macintosh!\r".utf8)
        let readmeFinder = makeFinderInfo(type: "TEXT", creator: "ttxt")
        let readmeModDate = Date(timeIntervalSince1970: 1_700_000_000)
        try readmeData.write(to: readmeURL)
        try FileManager.default.setAttributes([.modificationDate: readmeModDate], ofItemAtPath: readmeURL.path)

        let appURL = sourceRoot.appendingPathComponent("TeachText")
        let appData = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        let appRsrc = Data(repeating: 0x5A, count: 384)
        let appFinder = makeFinderInfo(type: "APPL", creator: "ttxt", flags: 0x2000)
        let appModDate = Date(timeIntervalSince1970: 1_650_000_000)
        try appData.write(to: appURL)
        try FileManager.default.setAttributes([.modificationDate: appModDate], ofItemAtPath: appURL.path)

        let (server, serverTask, port) = try await startLoopbackAFPServer(volumeRoot: sourceRoot)
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        // Seed Classic Mac FinderInfo & TeachText's resource fork via AFP so LocalFilesystemVolume
        // serves them identically on both macOS and Linux (without creating ._ AppleDouble files
        // inside LocalFilesystemVolume's raw-sidecar directory).
        try await setFinderInfoOverAFP(port: port, directoryPath: "/Documents", fileName: "ReadMe.txt", finderInfo: readmeFinder)
        try await writeResourceForkOverAFP(port: port, fileName: "TeachText", resourceFork: appRsrc)
        try await setFinderInfoOverAFP(port: port, directoryPath: "/", fileName: "TeachText", finderInfo: appFinder)
        try FileManager.default.setAttributes([.modificationDate: readmeModDate], ofItemAtPath: readmeURL.path)
        try FileManager.default.setAttributes([.modificationDate: appModDate], ofItemAtPath: appURL.path)

        let job = AFPBackupJobConfig(
            id: "test-quadra",
            name: "Quadra 800 — Macintosh HD",
            transport: AFPBackupTransportConfig(transportType: "tcp", host: "127.0.0.1", port: port),
            isGuest: true,
            volumeName: "Macintosh HD",
            remoteSubpath: "/",
            destinationPath: destRoot.path,
            interval: .daily,
            maxSnapshotsToKeep: 2
        )

        // 1. Initial full backup
        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        let session1 = try await openGuestSession(port: port)
        let snap1 = try await AFPBackupEngine.runBackup(session: session1, config: job, now: t1)
        await session1.disconnect()

        #expect(snap1.status == .completed)
        #expect(snap1.filesCopied == 2)
        #expect(snap1.filesSkipped == 0)
        #expect(snap1.previousSnapshotID == nil)
        #expect(snap1.errors.isEmpty)
        #expect(snap1.bytesTransferred == Int64(readmeData.count + appData.count + appRsrc.count))

        // Verify lossless metadata & dual-fork preservation on snapshot 1
        let snap1Vol = URL(fileURLWithPath: snap1.snapshotPath, isDirectory: true)
            .appendingPathComponent("Macintosh HD", isDirectory: true)
        let snap1Readme = snap1Vol.appendingPathComponent("Documents/ReadMe.txt")
        let snap1App = snap1Vol.appendingPathComponent("TeachText")

        #expect(try Data(contentsOf: snap1Readme) == readmeData)
        #expect(MetadataWriter.readFinderInfo(at: snap1Readme)?.prefix(8) == Data("TEXTttxt".utf8))
        let snap1ReadmeMod = (try FileManager.default.attributesOfItem(atPath: snap1Readme.path)[.modificationDate] as? Date)
        #expect(Int64((snap1ReadmeMod?.timeIntervalSince1970 ?? 0).rounded()) == Int64(readmeModDate.timeIntervalSince1970))

        #expect(try Data(contentsOf: snap1App) == appData)
        #expect(MetadataWriter.readResourceFork(at: snap1App) == appRsrc)
        #expect(MetadataWriter.readFinderInfo(at: snap1App)?.prefix(10) == appFinder.prefix(10))

        // Verify manifest.json persisted and decodes cleanly
        let listedAfter1 = await AFPBackupEngine.listSnapshots(in: destRoot.path)
        #expect(listedAfter1.count == 1)
        #expect(listedAfter1[0].id == snap1.id)
        // The list leaves out the file records, which the next run reads from the snapshot itself.
        #expect(listedAfter1[0].entries.isEmpty && listedAfter1[0].filesCopied == 2)
        #expect(try manifestOnDisk(snap1).count == 2)

        // 2. Dry-run when nothing changed -> 0 copied, 2 skipped, no new snapshot created
        let tDry = t1.addingTimeInterval(30)
        let sessionDry = try await openGuestSession(port: port)
        let drySnap = try await AFPBackupEngine.runBackup(session: sessionDry, config: job, dryRun: true, now: tDry)
        await sessionDry.disconnect()

        #expect(drySnap.status == .dryRun)
        #expect(drySnap.filesCopied == 0)
        #expect(drySnap.filesSkipped == 2)
        #expect(drySnap.bytesTransferred == 0)
        #expect((await AFPBackupEngine.listSnapshots(in: destRoot.path)).count == 1)

        // 3. Second incremental backup with zero changes -> both files hard-linked & skipped
        let t2 = t1.addingTimeInterval(60)
        let session2 = try await openGuestSession(port: port)
        let snap2 = try await AFPBackupEngine.runBackup(session: session2, config: job, now: t2)
        await session2.disconnect()

        #expect(snap2.status == .completed)
        #expect(snap2.previousSnapshotID == snap1.id)
        #expect(snap2.filesCopied == 0)
        #expect(snap2.filesSkipped == 2)
        #expect(snap2.bytesTransferred == 0)

        let snap2App = URL(fileURLWithPath: snap2.snapshotPath, isDirectory: true)
            .appendingPathComponent("Macintosh HD/TeachText")
        #expect(MetadataWriter.readResourceFork(at: snap2App) == appRsrc)
        if let ino1 = inodeNumber(at: snap1App), let ino2 = inodeNumber(at: snap2App) {
            #expect(ino1 == ino2)
        }

        // 4. Modify ReadMe.txt data fork + modification date; leave TeachText untouched.
        let updatedReadmeData = Data("Welcome to Macintosh — Revised Edition!\r".utf8)
        let updatedModDate = Date(timeIntervalSince1970: 1_710_000_000)
        try updatedReadmeData.write(to: readmeURL)
        try FileManager.default.setAttributes([.modificationDate: updatedModDate], ofItemAtPath: readmeURL.path)

        let t3 = t1.addingTimeInterval(120)
        let session3 = try await openGuestSession(port: port)
        let snap3 = try await AFPBackupEngine.runBackup(session: session3, config: job, now: t3)
        await session3.disconnect()

        #expect(snap3.status == .completed)
        #expect(snap3.previousSnapshotID == snap2.id)
        #expect(snap3.filesCopied == 1)
        #expect(snap3.filesSkipped == 1)
        #expect(snap3.bytesTransferred == Int64(updatedReadmeData.count))

        let snap3Vol = URL(fileURLWithPath: snap3.snapshotPath, isDirectory: true)
            .appendingPathComponent("Macintosh HD", isDirectory: true)
        #expect(try Data(contentsOf: snap3Vol.appendingPathComponent("Documents/ReadMe.txt")) == updatedReadmeData)
        #expect(MetadataWriter.readResourceFork(at: snap3Vol.appendingPathComponent("TeachText")) == appRsrc)

        // Retention pruning (maxSnapshotsToKeep: 2) should have removed snap1 and kept snap3 + snap2.
        let remaining = await AFPBackupEngine.listSnapshots(in: destRoot.path)
        #expect(remaining.count == 2)
        #expect(remaining.map(\.id) == [snap3.id, snap2.id])
    }

    @Test("Modified resource fork triggers incremental re-copy even if data fork size is unchanged", .timeLimit(.minutes(1)))
    func modifiedResourceForkRecopied() async throws {
        let sourceRoot = try makeTempDir("afp-rsrc-src")
        let destRoot = try makeTempDir("afp-rsrc-dst")
        defer {
            try? FileManager.default.removeItem(at: sourceRoot)
            try? FileManager.default.removeItem(at: destRoot)
        }

        let fileURL = sourceRoot.appendingPathComponent("HyperStack")
        try Data("stack-data".utf8).write(to: fileURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: fileURL.path)

        let (server, serverTask, port) = try await startLoopbackAFPServer(volumeRoot: sourceRoot)
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        try await setFinderInfoOverAFP(port: port, fileName: "HyperStack", finderInfo: makeFinderInfo(type: "STAK", creator: "WILD"))
        try await writeResourceForkOverAFP(port: port, fileName: "HyperStack", resourceFork: Data(repeating: 0x11, count: 100))

        let job = AFPBackupJobConfig(
            id: "rsrc-test",
            name: "HyperCard Backup",
            transport: AFPBackupTransportConfig(transportType: "tcp", host: "127.0.0.1", port: port),
            isGuest: true,
            volumeName: "Macintosh HD",
            destinationPath: destRoot.path
        )

        let s1 = try await openGuestSession(port: port)
        let snap1 = try await AFPBackupEngine.runBackup(session: s1, config: job, now: Date(timeIntervalSince1970: 1_760_100_000))
        await s1.disconnect()
        #expect(snap1.filesCopied == 1)

        // Grow resource fork only over AFP (data fork untouched)
        let newRsrc = Data(repeating: 0x22, count: 240)
        try await writeResourceForkOverAFP(port: port, fileName: "HyperStack", resourceFork: newRsrc)

        let s2 = try await openGuestSession(port: port)
        let snap2 = try await AFPBackupEngine.runBackup(session: s2, config: job, now: Date(timeIntervalSince1970: 1_760_100_120))
        await s2.disconnect()

        #expect(snap2.filesCopied == 1)
        #expect(snap2.filesSkipped == 0)
        let snap2File = URL(fileURLWithPath: snap2.snapshotPath, isDirectory: true)
            .appendingPathComponent("Macintosh HD/HyperStack")
        #expect(MetadataWriter.readResourceFork(at: snap2File) == newRsrc)
    }

    // MARK: - Manager Persistence & Scheduler Tests

    @Test("AFPBackupManager persists jobs securely and runs scheduled backup automatically", .timeLimit(.minutes(1)))
    func managerPersistenceAndAsyncScheduler() async throws {
        let sourceRoot = try makeTempDir("afp-mgr-src")
        let destRoot = try makeTempDir("afp-mgr-dst")
        let configDir = try makeTempDir("afp-mgr-cfg")
        defer {
            try? FileManager.default.removeItem(at: sourceRoot)
            try? FileManager.default.removeItem(at: destRoot)
            try? FileManager.default.removeItem(at: configDir)
        }

        try Data("Scheduled note".utf8).write(to: sourceRoot.appendingPathComponent("Note.txt"))

        let (server, serverTask, port) = try await startLoopbackAFPServer(volumeRoot: sourceRoot)
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        let configURL = configDir.appendingPathComponent("backups.json")
        let manager = AFPBackupManager(
            configURL: configURL,
            pollInterval: .milliseconds(50)
        )

        let job = AFPBackupJobConfig(
            id: "sched-mac",
            name: "Scheduled Mac",
            transport: AFPBackupTransportConfig(transportType: "tcp", host: "127.0.0.1", port: port),
            isGuest: true,
            volumeName: "Macintosh HD",
            destinationPath: destRoot.path,
            interval: .hourly,
            enabled: true
        )
        _ = try await manager.upsertJob(job)

        // Verify persisted JSON exists and reloads cleanly in a new manager instance
        let reloaded = AFPBackupManager(configURL: configURL)
        let reloadedJobs = await reloaded.listJobs()
        #expect(reloadedJobs.count == 1)
        #expect(reloadedJobs[0].id == "sched-mac")

        // Start async scheduler -> due immediately because never backed up yet
        await manager.startScheduler()
        #expect(await manager.isSchedulerRunning == true)

        var completed = false
        for _ in 0..<80 {
            let snaps = (try? await manager.listSnapshots(forJobID: "sched-mac")) ?? []
            if !snaps.isEmpty {
                completed = true
                #expect(snaps[0].filesCopied == 1)
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        await manager.stopScheduler()
        #expect(await manager.isSchedulerRunning == false)
        #expect(completed == true)
    }

    // MARK: - Overdue Health & Change-Detection Unit Tests

    @Test("Overdue warning evaluation covers healthy, overdue, never-backed-up, disabled, and manual jobs")
    func overdueWarningCalculation() {
        let now = Date(timeIntervalSince1970: 1_760_500_000)
        let baseJob = AFPBackupJobConfig(
            id: "se30",
            name: "Macintosh SE/30",
            transport: AFPBackupTransportConfig(host: "65280.226.254"),
            destinationPath: "/tmp/se30",
            interval: .daily,
            enabled: true,
            createdAt: now.addingTimeInterval(-86_400 * 5)
        )

        func makeSnap(completedAt: Date, status: AFPBackupSnapshotStatus = .completed) -> AFPBackupSnapshotManifest {
            AFPBackupSnapshotManifest(
                id: "snap-\(Int(completedAt.timeIntervalSince1970))",
                jobID: "se30",
                jobName: "Macintosh SE/30",
                serverName: "SE/30",
                volumeName: "HD",
                remoteSubpath: "/",
                contentSubdirectory: "HD",
                snapshotPath: "/tmp/se30/snap",
                previousSnapshotID: nil,
                startedAt: completedAt.addingTimeInterval(-10),
                completedAt: completedAt,
                durationSeconds: 10,
                status: status,
                filesCopied: 5,
                filesSkipped: 0,
                directoriesCreated: 1,
                bytesTransferred: 1024,
                totalLogicalBytes: 1024,
                errors: [],
                entries: []
            )
        }

        // 1. Recent backup (2 hours ago, daily window = 36h) -> healthy
        let healthy = AFPBackupHealthEvaluator.evaluate(
            job: baseJob,
            snapshots: [makeSnap(completedAt: now.addingTimeInterval(-7_200))],
            isRunning: false,
            activeProgress: nil,
            lastError: nil,
            now: now
        )
        #expect(healthy.health == .healthy)
        #expect(healthy.overdueWarning == nil)

        // 2. Stale backup (48 hours ago, daily window = 36h) -> overdue
        let overdue = AFPBackupHealthEvaluator.evaluate(
            job: baseJob,
            snapshots: [makeSnap(completedAt: now.addingTimeInterval(-172_800))],
            isRunning: false,
            activeProgress: nil,
            lastError: nil,
            now: now
        )
        #expect(overdue.health == .overdue)
        #expect(overdue.overdueWarning != nil)
        #expect((overdue.overdueBySeconds ?? 0) > 40_000)

        // 3. Never backed up, created 5 days ago -> overdue
        let neverOverdue = AFPBackupHealthEvaluator.evaluate(
            job: baseJob,
            snapshots: [],
            isRunning: false,
            activeProgress: nil,
            lastError: nil,
            now: now
        )
        #expect(neverOverdue.health == .overdue)
        #expect(neverOverdue.overdueWarning?.contains("never") == true)

        // 4. Disabled job -> disabled (never triggers overdue warning)
        var disabledJob = baseJob
        disabledJob.enabled = false
        let disabledStatus = AFPBackupHealthEvaluator.evaluate(
            job: disabledJob,
            snapshots: [],
            isRunning: false,
            activeProgress: nil,
            lastError: nil,
            now: now
        )
        #expect(disabledStatus.health == .disabled)
        #expect(disabledStatus.overdueWarning == nil)

        // 5. Manual job -> neverBackedUp (never triggers overdue warning)
        var manualJob = baseJob
        manualJob.interval = .manual
        let manualStatus = AFPBackupHealthEvaluator.evaluate(
            job: manualJob,
            snapshots: [],
            isRunning: false,
            activeProgress: nil,
            lastError: nil,
            now: now
        )
        #expect(manualStatus.health == .neverBackedUp)
        #expect(manualStatus.overdueWarning == nil)
    }

    @Test("AFPBackupFileRecord change detection checks fork lengths, modification timestamp, and FinderInfo")
    func fileRecordChangeDetection() {
        let hexA = Data(repeating: 0xAA, count: 32).afpLowercaseHexString()
        let hexB = Data(repeating: 0xBB, count: 32).afpLowercaseHexString()
        let rec = AFPBackupFileRecord(
            relativePath: "ReadMe",
            remotePath: "ReadMe",
            dataForkLength: 512,
            resourceForkLength: 128,
            modificationTimestamp: 1_700_000_000,
            creationTimestamp: 1_600_000_000,
            finderInfoHex: hexA,
            fileType: "TEXT",
            fileCreator: "ttxt",
            action: .copied,
            bytesTransferred: 640
        )

        #expect(rec.matchesRemote(dataForkLength: 512, resourceForkLength: 128, modificationTimestamp: 1_700_000_000, finderInfoHex: hexA))
        #expect(!rec.matchesRemote(dataForkLength: 513, resourceForkLength: 128, modificationTimestamp: 1_700_000_000, finderInfoHex: hexA))
        #expect(!rec.matchesRemote(dataForkLength: 512, resourceForkLength: 129, modificationTimestamp: 1_700_000_000, finderInfoHex: hexA))
        #expect(!rec.matchesRemote(dataForkLength: 512, resourceForkLength: 128, modificationTimestamp: 1_700_000_001, finderInfoHex: hexA))
        #expect(!rec.matchesRemote(dataForkLength: 512, resourceForkLength: 128, modificationTimestamp: 1_700_000_000, finderInfoHex: hexB))

        var errRec = rec
        errRec.action = .error
        #expect(!errRec.matchesRemote(dataForkLength: 512, resourceForkLength: 128, modificationTimestamp: 1_700_000_000, finderInfoHex: hexA))
    }

    @Test("Hard-linking preserves companion AppleDouble sidecars (FinderInfo + ResourceFork + FileDates)")
    func hardLinkPreservesAppleDoubleSidecar() throws {
        let dirA = try makeTempDir("afp-ad-a")
        let dirB = try makeTempDir("afp-ad-b")
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }

        let srcFile = dirA.appendingPathComponent("App")
        let dstFile = dirB.appendingPathComponent("App")
        try Data("data-fork".utf8).write(to: srcFile)

        let created = Date(timeIntervalSince1970: 1_600_000_000)
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let finderInfo = makeFinderInfo(type: "APPL", creator: "MACS", flags: 0x0100)
        let rsrc = Data(repeating: 0x7E, count: 192)
        let appleDoubleBytes = AppleDouble.build(
            finderInfo: finderInfo,
            resourceFork: rsrc,
            dates: AppleDouble.FileDates(creationDate: created, modificationDate: modified)
        )
        let srcSidecar = MetadataWriter.appleDoubleURL(for: srcFile)
        try appleDoubleBytes.write(to: srcSidecar)

        try AFPBackupEngine.linkOrCopyWithSidecar(from: srcFile, to: dstFile)

        let dstSidecar = MetadataWriter.appleDoubleURL(for: dstFile)
        #expect(FileManager.default.fileExists(atPath: dstSidecar.path))
        if let srcIno = inodeNumber(at: srcSidecar), let dstIno = inodeNumber(at: dstSidecar) {
            #expect(srcIno == dstIno)
        }
        let parsed = try #require(AppleDouble.parse(try Data(contentsOf: dstSidecar)))
        #expect(parsed.finderInfo?.prefix(10) == finderInfo.prefix(10))
        #expect(parsed.resourceFork == rsrc)
        #expect(parsed.dates?.creationDate?.timeIntervalSince1970 == created.timeIntervalSince1970)
        #expect(parsed.dates?.modificationDate?.timeIntervalSince1970 == modified.timeIntervalSince1970)
    }

    @Test("Many files of one name get different places, without trying every number again for each")
    func manyFilesOfOneName() {
        var plan = AFPBackupEngine.LocalPathPlan(directories: [["Folder"]])
        #expect(plan.addFile("Same (3)", in: []) == "Same (3)")
        #expect(["Same", "same", "SAME", "Same"].map { plan.addFile($0, in: []) } == ["Same", "same (2)", "SAME (4)", "Same (5)"])
        #expect(plan.addFile("Same", in: ["Folder"]) == "Folder/Same")

        // Took about a quarter of an hour before, in an optimized build.
        var paths: Set<String> = []
        let started = ContinuousClock.now
        for _ in 0..<30_000 { paths.insert(plan.addFile("Copy", in: [])) }
        #expect(paths.count == 30_000)
        #expect(ContinuousClock.now - started < .seconds(60))
    }

    @Test("Classic Mac filenames containing '/' preserve full name without path-splitting truncation")
    func classicMacSlashFilenamesPreservedWithoutTruncation() {
        // Mac OS 9.2.2 Installer creates log files with '/' dates in HFS filenames
        // (*Inside AppleTalk*, 2nd Ed., Ch. 13 pp. 13-14–13-16: ':' is the HFS path separator, '/' is valid).
        let logName = "Log File (12/26/26 12.42 PM)"
        let sanitized = AFPBackupEngine.sanitizeLocalComponent(logName, fallback: "_file")
        #expect(sanitized == "Log File (12:26:26 12.42 PM)")

        let logFolder = ["Installer Logs", "Mac OS 9.2.2"]
        var plan = AFPBackupEngine.LocalPathPlan(directories: [["Installer Logs"], logFolder])
        let relPath = plan.addFile(logName, in: logFolder)
        #expect(relPath == "Installer Logs/Mac OS 9.2.2/Log File (12:26:26 12.42 PM)")

        // Distinct files sharing a trailing slash suffix must never collide or overwrite each other.
        let reportA = AFPBackupEngine.sanitizeLocalComponent("Report 1/1", fallback: "_file")
        let reportB = AFPBackupEngine.sanitizeLocalComponent("Report 2/1", fallback: "_file")
        #expect(reportA == "Report 1:1")
        #expect(reportB == "Report 2:1")
        #expect(reportA != reportB)

        // Path traversal and manifest filename remain safely rejected.
        #expect(AFPBackupEngine.sanitizeLocalComponent("..", fallback: "_file") == "_file")
        // An accent after a separator does not hide it.
        let accented = AFPBackupEngine.sanitizeLocalComponent("..:\u{301}a/\u{301}b\\\u{301}c", fallback: "_file")
        #expect(!accented.utf8.contains { $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") })
        #expect(AFPBackupEngine.sanitizeLocalComponent(".", fallback: "_file") == "_file")
        #expect(AFPBackupEngine.sanitizeLocalComponent("manifest.json", fallback: "_file") == "_file")
    }

    // MARK: - Several Jobs, Failures & Name Collisions

    private func makeManifest(
        in destination: URL, id: String, jobID: String, status: AFPBackupSnapshotStatus, completedAt: Date,
        server: String = "Quadra", files: Int = 1, source: AFPBackupSource? = nil
    ) throws -> AFPBackupSnapshotManifest {
        let folder = destination.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = AFPBackupSnapshotManifest(
            id: id, jobID: jobID, jobName: jobID, serverName: server, volumeName: "HD", remoteSubpath: "/",
            contentSubdirectory: "HD", snapshotPath: folder.path, previousSnapshotID: nil,
            startedAt: completedAt, completedAt: completedAt, durationSeconds: 0, status: status,
            filesCopied: files, filesSkipped: 0, directoriesCreated: 0, bytesTransferred: 0, totalLogicalBytes: 0,
            errors: [], entries: [], source: source
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: folder.appendingPathComponent(AFPBackupSnapshotManifest.manifestFilename))
        return manifest
    }

    @Test("Snapshots from the future are the first ones to go")
    func pruningTheFuture() throws {
        let dest = try makeTempDir("prune")
        defer { try? FileManager.default.removeItem(at: dest) }
        let now = Date()
        for (id, days) in [("2025-10-01_000000", -2.0), ("2099-01-01_000000", 400), ("2099-01-02_000000", 401)] {
            _ = try makeManifest(
                in: dest, id: id, jobID: "mine", status: .completed, completedAt: now.addingTimeInterval(days * 86_400))
        }
        let newest = try makeManifest(in: dest, id: "2025-10-03_000000", jobID: "mine", status: .completed, completedAt: now)
        AFPBackupEngine.pruneOldSnapshotsSync(AFPBackupEngine.listSnapshotsSync(in: dest.path), keep: 3, newest: newest)
        #expect(AFPBackupEngine.listSnapshotsSync(in: dest.path).map(\.id) == [
            "2025-10-03_000000", "2025-10-01_000000", "2099-01-02_000000",
        ])
        // A broken-off run that looks like one from the future still has files that only it has.
        _ = try makeManifest(
            in: dest, id: "2099-01-03_000000", jobID: "mine", status: .failed, completedAt: now.addingTimeInterval(402 * 86_400))
        #expect(AFPBackupEngine.findReusableSnapshotsSync(in: dest.path, source: .init(of: newest)).map(\.id) == [
            "2025-10-03_000000", "2099-01-03_000000",
        ])
        // Another job's can be older than the good one.
        let source = job(port: 5480, destination: dest).source
        let other = try makeTempDir("prune")
        defer { try? FileManager.default.removeItem(at: other) }
        let good = try makeManifest(
            in: other, id: "2025-10-03_000000", jobID: "new", status: .completed, completedAt: now, source: source)
        _ = try makeManifest(
            in: other, id: "2099-01-03_000000", jobID: "old", status: .failed, completedAt: now.addingTimeInterval(402 * 86_400),
            source: source)
        #expect(AFPBackupEngine.findReusableSnapshotsSync(in: other.path, source: .init(of: good)).map(\.id) == [good.id])
    }

    @Test("Pruning keeps other jobs' snapshots, and a run with errors never removes a clean one")
    func pruningScope() throws {
        let dest = try makeTempDir("prune")
        defer { try? FileManager.default.removeItem(at: dest) }
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        _ = try makeManifest(in: dest, id: "2025-10-01_000000", jobID: "other", status: .completed, completedAt: start)
        _ = try makeManifest(in: dest, id: "2025-10-02_000000", jobID: "mine", status: .completed, completedAt: start + 1)
        let partial = try makeManifest(in: dest, id: "2025-10-03_000000", jobID: "mine", status: .completedWithErrors, completedAt: start + 2)

        AFPBackupEngine.pruneOldSnapshotsSync(AFPBackupEngine.listSnapshotsSync(in: dest.path), keep: 1, newest: partial)
        #expect(AFPBackupEngine.listSnapshotsSync(in: dest.path).count == 3)

        let clean = try makeManifest(in: dest, id: "2025-10-04_000000", jobID: "mine", status: .completed, completedAt: start + 3)
        AFPBackupEngine.pruneOldSnapshotsSync(AFPBackupEngine.listSnapshotsSync(in: dest.path), keep: 1, newest: clean)
        #expect(Set(AFPBackupEngine.listSnapshotsSync(in: dest.path).map(\.id)) == ["2025-10-01_000000", clean.id])
    }

    @Test("Runs that found nearly nothing do not remove the last full snapshot")
    func pruningKeepsLastFullSnapshot() throws {
        let dest = try makeTempDir("prune-full")
        defer { try? FileManager.default.removeItem(at: dest) }
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        func run(_ day: Int, files: Int) throws -> Set<String> {
            let id = "2025-10-0\(day)_000000"
            let newest = try makeManifest(
                in: dest, id: id, jobID: "mine", status: .completed, completedAt: start + Double(day), files: files
            )
            AFPBackupEngine.pruneOldSnapshotsSync(AFPBackupEngine.listSnapshotsSync(in: dest.path), keep: 2, newest: newest)
            return Set(AFPBackupEngine.listSnapshotsSync(in: dest.path).map { String($0.id.prefix(10)) })
        }
        for day in 1...3 { _ = try run(day, files: 500) }
        #expect(try run(4, files: 0) == ["2025-10-03", "2025-10-04"])
        #expect(try run(5, files: 0) == ["2025-10-03", "2025-10-04", "2025-10-05"])
        #expect(try run(6, files: 20) == ["2025-10-03", "2025-10-05", "2025-10-06"])
        #expect(try run(7, files: 400) == ["2025-10-06", "2025-10-07"])

        // Of two older ones, the one with more files stays.
        for (day, files) in [(7, 2_000), (8, 109)] {
            _ = try makeManifest(
                in: dest, id: "2025-10-0\(day)_000000", jobID: "mine", status: .completed, completedAt: start + Double(day),
                files: files
            )
        }
        let small = try makeManifest(
            in: dest, id: "2025-10-09_000000", jobID: "mine", status: .completed, completedAt: start + 9, files: 10
        )
        AFPBackupEngine.pruneOldSnapshotsSync(AFPBackupEngine.listSnapshotsSync(in: dest.path), keep: 1, newest: small)
        #expect(Set(AFPBackupEngine.listSnapshotsSync(in: dest.path).map { String($0.id.prefix(10)) }) == ["2025-10-07", "2025-10-09"])
    }

    @Test("An older snapshot stays when the newer ones have less than a tenth of its files", arguments: [(109, 2), (101, 2), (100, 1)])
    func pruningThreshold(files: Int, kept: Int) throws {
        let dest = try makeTempDir("prune-tenth")
        defer { try? FileManager.default.removeItem(at: dest) }
        _ = try makeManifest(
            in: dest, id: "2025-10-01_000000", jobID: "mine", status: .completed, completedAt: Date(timeIntervalSince1970: 1_760_000_000),
            files: files
        )
        let newest = try makeManifest(
            in: dest, id: "2025-10-02_000000", jobID: "mine", status: .completed, completedAt: Date(timeIntervalSince1970: 1_760_000_100),
            files: 10
        )
        AFPBackupEngine.pruneOldSnapshotsSync(AFPBackupEngine.listSnapshotsSync(in: dest.path), keep: 1, newest: newest)
        #expect(AFPBackupEngine.listSnapshotsSync(in: dest.path).count == kept)
    }

    @Test("Files are reused only from the same job or the same address")
    func snapshotSource() throws {
        let dest = try makeTempDir("source")
        defer { try? FileManager.default.removeItem(at: dest) }
        func address(_ host: String) -> AFPBackupSource {
            AFPBackupSource(transport: "tcp", host: host, port: 548, volume: "HD", folder: "/")
        }
        let manifest = try makeManifest(
            in: dest, id: "2025-10-01_000000", jobID: "mine", status: .completed, completedAt: .now, source: address("10.0.0.1")
        )
        func reuses(job: String, host: String) -> Bool {
            AFPBackupEngine.SnapshotSource(
                serverName: "Quadra", volumeName: "HD", remoteSubpath: "/", jobID: job, address: address(host)
            ).matches(manifest)
        }
        #expect(reuses(job: "mine", host: "10.0.0.2"))
        #expect(reuses(job: "new", host: "10.0.0.1"))
        #expect(!reuses(job: "new", host: "10.0.0.2"))
    }

    @Test("Only real files inside the earlier snapshot are taken from it")
    func earlierCopies() throws {
        let dest = try makeTempDir("copies")
        defer { try? FileManager.default.removeItem(at: dest) }
        let fm = FileManager.default
        var manifest = try makeManifest(in: dest, id: "2025-10-01_000000", jobID: "mine", status: .completed, completedAt: .now)
        let content = URL(fileURLWithPath: manifest.snapshotPath).appendingPathComponent("HD")
        try fm.createDirectory(at: content.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        let secrets = dest.appendingPathComponent("Secrets")
        try fm.createDirectory(at: secrets, withIntermediateDirectories: true)
        for file in [content.appendingPathComponent("Folder/Letter"), secrets.appendingPathComponent("Key")] {
            try Data("x".utf8).write(to: file)
        }
        try fm.createSymbolicLink(at: content.appendingPathComponent("Link"), withDestinationURL: secrets)
        try fm.createSymbolicLink(at: content.appendingPathComponent("Key"), withDestinationURL: secrets.appendingPathComponent("Key"))
        func exists(_ path: String) -> Bool {
            let record = AFPBackupFileRecord(
                relativePath: path, remotePath: path, dataForkLength: 1, resourceForkLength: 0,
                modificationTimestamp: nil, creationTimestamp: nil, finderInfoHex: nil, fileType: nil, fileCreator: nil,
                action: .copied, bytesTransferred: 1
            )
            var known: [String: Bool] = [:]
            return AFPBackupPlan.PreviousCopy(record, in: manifest)?.exists(knownFolders: &known) ?? false
        }
        #expect(exists("Folder/Letter"))
        for path in ["Folder", "Gone", "Key", "Link/Key", "../../Secrets/Key", "Folder/../Folder/Letter", secrets.path + "/Key", ""] {
            #expect(!exists(path), "\(path)")
        }
        manifest.contentSubdirectory = "../Secrets"
        #expect(!exists("Key"))
    }

    @Test("A path is below a folder only at a slash")
    func pathsBelowFolders() {
        #expect(AFPBackupPlan.isBelow(["A/B"], "A/B/C/D"))
        #expect(AFPBackupPlan.isBelow(["A/B"], "A/B/C"))
        #expect(!AFPBackupPlan.isBelow(["A/B"], "A/B"))
        #expect(!AFPBackupPlan.isBelow(["A/B"], "A/Bc/D"))
    }

    @Test("What the user keeps under the name \"latest\" stays", arguments: ["folder", "file", "link", "ours", "nothing"])
    func latestLink(existing: String) throws {
        let dest = try makeTempDir("latest")
        defer { try? FileManager.default.removeItem(at: dest) }
        let fm = FileManager.default, latest = dest.appendingPathComponent("latest")
        switch existing {
        case "folder":
            try fm.createDirectory(at: latest, withIntermediateDirectories: false)
            try Data("thesis".utf8).write(to: latest.appendingPathComponent("Thesis"))
        case "file": try Data("thesis".utf8).write(to: latest)
        case "link": try fm.createSymbolicLink(atPath: latest.path, withDestinationPath: "My photos")
        case "ours": try fm.createSymbolicLink(atPath: latest.path, withDestinationPath: "2025-10-01_000000-1")
        default: break
        }
        AFPBackupEngine.pointLatestLinkSync(in: dest.path, to: "2025-10-02_000000")
        switch existing {
        case "folder": #expect(try Data(contentsOf: latest.appendingPathComponent("Thesis")) == Data("thesis".utf8))
        case "file": #expect(try Data(contentsOf: latest) == Data("thesis".utf8))
        default:
            #expect(try fm.destinationOfSymbolicLink(atPath: latest.path) == (existing == "link" ? "My photos" : "2025-10-02_000000"))
        }
    }

    @Test("A failed run is only replaced by a later one of the same disk")
    func failedRunOfAnotherDisk() throws {
        let dest = try makeTempDir("failed")
        defer { try? FileManager.default.removeItem(at: dest) }
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        _ = try makeManifest(in: dest, id: "2025-10-01_000000", jobID: "mine", status: .failed, completedAt: start, server: "SE/30")
        _ = try makeManifest(in: dest, id: "2025-10-02_000000", jobID: "mine", status: .failed, completedAt: start + 1)
        let newest = try makeManifest(in: dest, id: "2025-10-03_000000", jobID: "mine", status: .completed, completedAt: start + 2)
        AFPBackupEngine.removeSupersededFailedSnapshotsSync(AFPBackupEngine.listSnapshotsSync(in: dest.path), newest: newest)
        #expect(Set(AFPBackupEngine.listSnapshotsSync(in: dest.path).map(\.id)) == ["2025-10-01_000000", newest.id])
    }

    @Test("Only staging folders that are older than a week are removed")
    func abandonedStagingFolders() throws {
        let dest = try makeTempDir("staging")
        defer { try? FileManager.default.removeItem(at: dest) }
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let old = ".in-progress-" + AFPBackupEngine.formatSnapshotTimestampUTC(now - 8 * 86_400)
        let recent = ".in-progress-" + AFPBackupEngine.formatSnapshotTimestampUTC(now - 86_400)
        for name in [old, recent, ".in-progress-notes"] {
            try FileManager.default.createDirectory(at: dest.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        AFPBackupEngine.removeAbandonedStagingDirectoriesSync(in: dest.path, now: now)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dest.path)) == [recent, ".in-progress-notes"])
    }

    @Test("Remote names that become the same local name get separate files")
    func collidingNames() {
        var plan = AFPBackupEngine.LocalPathPlan(directories: [["A"], ["A "], ["A", ".."]])
        #expect(plan.directoryPaths == ["A", "A (2)", "A/_dir"])
        #expect(plan.addFile("Read Me", in: []) == "Read Me")
        #expect(plan.addFile("Read Me ", in: []) == "Read Me (2)")
        #expect(plan.addFile("read me", in: []) == "read me (3)")
        #expect(plan.addFile("Note", in: ["A "]) == "A (2)/Note")
    }

    @Test("When the server goes away, the run fails and keeps the earlier copies", .timeLimit(.minutes(1)))
    func lostConnection() async throws {
        let sourceRoot = try makeTempDir("afp-lost-src")
        let destRoot = try makeTempDir("afp-lost-dst")
        defer {
            try? FileManager.default.removeItem(at: sourceRoot)
            try? FileManager.default.removeItem(at: destRoot)
        }
        for name in ["One", "Two", "Three"] {
            try Data("first \(name)".utf8).write(to: sourceRoot.appendingPathComponent(name))
        }
        let (server, serverTask, port) = try await startLoopbackAFPServer(volumeRoot: sourceRoot)
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }
        let job = AFPBackupJobConfig(
            id: "lost", name: "Lost",
            transport: AFPBackupTransportConfig(transportType: "tcp", host: "127.0.0.1", port: port),
            isGuest: true, volumeName: "Macintosh HD", destinationPath: destRoot.path, maxSnapshotsToKeep: 1
        )
        let first = try await openGuestSession(port: port)
        let good = try await AFPBackupEngine.runBackup(session: first, config: job, now: Date(timeIntervalSince1970: 1_760_000_000))
        await first.disconnect()
        #expect(good.status == .completed)

        for name in ["One", "Two", "Three"] {
            try Data("second version of \(name)".utf8).write(to: sourceRoot.appendingPathComponent(name))
        }
        let transport = DroppingTransport(port: port, readsBeforeDrop: 1)
        let second = AFPSession(
            config: AFPSessionConfig(transport: .tcp(host: "127.0.0.1", port: port), readOnly: true), transport: transport
        )
        try await second.connect()
        try await second.loginGuest()
        let broken = try await AFPBackupEngine.runBackup(session: second, config: job, now: Date(timeIntervalSince1970: 1_760_100_000))
        await second.disconnect()

        #expect(broken.status == .failed)
        #expect(!broken.status.countsAsSuccess)
        // The good snapshot stays although only one is to be kept.
        #expect(FileManager.default.fileExists(atPath: good.snapshotPath))
        // Every file is in the broken-off snapshot too, as the new or the earlier version.
        let content = URL(fileURLWithPath: broken.snapshotPath).appendingPathComponent(broken.contentSubdirectory)
        for name in ["One", "Two", "Three"] {
            let text = String(decoding: try Data(contentsOf: content.appendingPathComponent(name)), as: UTF8.self)
            #expect(text == "first \(name)" || text == "second version of \(name)")
        }

        let third = try await openGuestSession(port: port)
        let recovered = try await AFPBackupEngine.runBackup(session: third, config: job, now: Date(timeIntervalSince1970: 1_760_200_000))
        await third.disconnect()
        #expect(recovered.status == .completed)
        let restored = URL(fileURLWithPath: recovered.snapshotPath).appendingPathComponent(recovered.contentSubdirectory)
        for name in ["One", "Two", "Three"] {
            #expect(try Data(contentsOf: restored.appendingPathComponent(name)) == Data("second version of \(name)".utf8))
        }
        #expect(!FileManager.default.fileExists(atPath: broken.snapshotPath))
    }

    @Test("A job that fails is not tried again at every poll")
    func retryBackoff() async throws {
        let dest = try makeTempDir("backoff")
        defer { try? FileManager.default.removeItem(at: dest) }
        let attempts = AttemptCounter()
        let manager = AFPBackupManager(sessionOpener: { _, _ in
            await attempts.increment()
            throw AFPBackupError.connectionFailed("switched off")
        })
        _ = try await manager.upsertJob(AFPBackupJobConfig(
            id: "off", name: "Off", transport: AFPBackupTransportConfig(transportType: "tcp", host: "127.0.0.1", port: 9),
            isGuest: true, volumeName: "HD", destinationPath: dest.path, interval: .hourly, enabled: true
        ))
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        for (seconds, expected) in [(0.0, 1), (30, 1), (61, 2), (120, 2), (182, 3)] {
            await manager.runDueJobsIfNeeded(now: start + seconds)
            #expect(await attempts.count == expected, "after \(seconds) s")
        }
    }

    @Test("Without a password store, scheduled backups log in with the passwords of their job")
    func passwordsWithoutStore() async throws {
        actor Logins {
            var seen: [AFPBackupCredentials] = []
            func add(_ login: AFPBackupCredentials) { seen.append(login) }
        }
        let logins = Logins()
        let dest = try makeTempDir("passwords")
        defer { try? FileManager.default.removeItem(at: dest) }
        let manager = AFPBackupManager(sessionOpener: { _, credentials in
            await logins.add(credentials)
            throw AFPBackupError.connectionFailed("no server")
        })
        let job = AFPBackupJobConfig(
            id: "mac", name: "Mac", transport: AFPBackupTransportConfig(host: "127.0.0.1"), isGuest: false,
            username: "alex", destinationPath: dest.path, interval: .hourly
        )
        let given = AFPBackupCredentials(password: "secret", volumePassword: "vol")
        _ = try await manager.upsertJob(job, credentials: given)
        await manager.runDueJobsIfNeeded()
        // An edit without passwords keeps them, a run can bring its own, and a removed job takes them along.
        var changed = job
        changed.transport.uam = "randnum"
        _ = try await manager.upsertJob(changed)
        _ = try? await manager.runBackupNow(jobID: "mac")
        _ = try? await manager.runBackupNow(jobID: "mac", credentials: AFPBackupCredentials(password: "other"))
        await manager.removeJob(id: "mac")
        _ = try await manager.upsertJob(job)
        _ = try? await manager.runBackupNow(jobID: "mac")
        // Another server does not get them.
        _ = try await manager.upsertJob(job, credentials: given)
        var moved = job
        moved.transport.host = "127.0.0.2"
        _ = try await manager.upsertJob(moved)
        _ = try? await manager.runBackupNow(jobID: "mac")
        #expect(await logins.seen == [
            given, given, AFPBackupCredentials(password: "other", volumePassword: "vol"), AFPBackupCredentials(),
            AFPBackupCredentials(),
        ])
    }

    @Test("The health of a folder comes from the newest backup in it")
    func folderHealth() {
        func snapshot(_ host: String, hoursAgo: Double, _ status: AFPBackupSnapshotStatus = .completed) -> AFPBackupSnapshotManifest {
            let date = now - hoursAgo * 3_600
            return AFPBackupSnapshotManifest(
                id: "\(host)-\(hoursAgo)", jobID: host, jobName: host, serverName: host, volumeName: "HD",
                remoteSubpath: "/", contentSubdirectory: "HD", snapshotPath: "/b/\(host)", previousSnapshotID: nil,
                startedAt: date, completedAt: date, durationSeconds: 1, status: status, filesCopied: 1, filesSkipped: 0,
                directoriesCreated: 0, bytesTransferred: 1, totalLogicalBytes: 1, errors: [], entries: [],
                source: AFPBackupJobConfig(
                    name: host, transport: AFPBackupTransportConfig(host: host, port: 5480), destinationPath: "/b"
                ).source
            )
        }
        func health(_ snapshots: [AFPBackupSnapshotManifest], host: String? = nil) -> AFPBackupHealthStatus {
            AFPBackupHealthEvaluator.evaluateFolder(
                name: "b", destinationPath: "/b", snapshots: snapshots, host: host, interval: .daily,
                overdueAfterSeconds: 48 * 3_600, now: now
            ).health
        }
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        #expect(health([]) == .neverBackedUp)
        #expect(health([snapshot("quadra", hoursAgo: 3)]) == .healthy)
        #expect(health([snapshot("quadra", hoursAgo: 72)]) == .overdue)
        #expect(health([snapshot("quadra", hoursAgo: 72), snapshot("quadra", hoursAgo: 1, .failed)]) == .overdue)
        let both = [snapshot("quadra", hoursAgo: 72), snapshot("iici", hoursAgo: 1)]
        #expect(health(both) == .healthy)
        #expect(health(both, host: "Quadra") == .overdue)
        #expect(health(both, host: "other") == .neverBackedUp)
    }

    @Test("A backup the user cancels waits for its next turn", .timeLimit(.minutes(1)))
    func cancelledBackup() async throws {
        let dest = try makeTempDir("cancel")
        defer { try? FileManager.default.removeItem(at: dest) }
        let attempts = AttemptCounter()
        let manager = AFPBackupManager(sessionOpener: { _, _ in
            await attempts.increment()
            try await Task.sleep(for: .seconds(50))
            throw AFPBackupError.connectionFailed("unreachable")
        })
        _ = try await manager.upsertJob(AFPBackupJobConfig(
            id: "slow", name: "Slow", transport: AFPBackupTransportConfig(transportType: "tcp", host: "127.0.0.1", port: 9),
            isGuest: true, volumeName: "HD", destinationPath: dest.path, interval: .hourly, enabled: true
        ))
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let run = Task { await manager.runDueJobsIfNeeded(now: start) }
        while await attempts.count == 0 { try await Task.sleep(for: .milliseconds(5)) }
        await manager.cancelBackup(jobID: "slow")
        await run.value
        await manager.runDueJobsIfNeeded(now: start + 600)
        #expect(await attempts.count == 1)
        let next = Task { await manager.runDueJobsIfNeeded(now: start + 3_601) }
        while await attempts.count == 1 { try await Task.sleep(for: .milliseconds(5)) }
        await manager.cancelBackup(jobID: "slow")
        await next.value
    }

    @Test("Quick edits are saved in order, and a list that cannot be saved is an error")
    func savingJobs() async throws {
        let folder = try makeTempDir("save")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("backups.json")
        func job(_ name: String) -> AFPBackupJobConfig {
            AFPBackupJobConfig(
                id: "job", name: name, transport: AFPBackupTransportConfig(transportType: "tcp", host: "h", port: 548),
                isGuest: true, volumeName: "HD", destinationPath: folder.path
            )
        }
        let manager = AFPBackupManager(configURL: url)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<50 { group.addTask { _ = try await manager.upsertJob(job("\(number)")) } }
            try await group.waitForAll()
        }
        let saved = await AFPBackupManager(configURL: url).listJobs()
        #expect(await manager.listJobs().map(\.name) == saved.map(\.name))

        // A file where the folder should be.
        let blocked = AFPBackupManager(configURL: url.appendingPathComponent("backups.json"))
        await #expect(throws: AFPBackupError.self) { _ = try await blocked.upsertJob(job("x")) }
    }

    @Test("Two backups in the same second get different folders")
    func snapshotReservation() throws {
        let dest = try makeTempDir("reserve")
        defer { try? FileManager.default.removeItem(at: dest) }
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let ids = try (0..<3).map { _ in try AFPBackupEngine.reserveSnapshotID(from: now, destination: dest.path) }
        #expect(Set(ids).count == 3)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dest.path)) == Set(ids.map { ".in-progress-" + $0 }))
        #expect(throws: (any Error).self) {
            _ = try AFPBackupEngine.reserveSnapshotID(from: now, destination: dest.path + "/missing")
        }
    }

    @Test("One unreadable job does not lose the others, and the original file is kept")
    func unreadableJob() async throws {
        let dir = try makeTempDir("jobs")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("backups.json")
        let good = AFPBackupJobConfig(
            id: "good", name: "Good", transport: AFPBackupTransportConfig(transportType: "tcp", host: "h", port: 548),
            isGuest: true, volumeName: "HD", destinationPath: "/tmp/x"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let goodText = String(decoding: try encoder.encode(good), as: UTF8.self)
        try Data("[{\"id\": 7}, \(goodText)]".utf8).write(to: url)

        let jobs = await AFPBackupManager(configURL: url).listJobs()
        #expect(jobs.map(\.id) == ["good"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasPrefix("backups.json.unreadable-") })
    }

    @Test("A backup never sends the password unencrypted unless the job asks for it", .timeLimit(.minutes(1)))
    func cleartextNeedsOptIn() async throws {
        let sourceRoot = try makeTempDir("afp-clear-src")
        let destRoot = try makeTempDir("afp-clear-dst")
        defer {
            try? FileManager.default.removeItem(at: sourceRoot)
            try? FileManager.default.removeItem(at: destRoot)
        }
        try Data("x".utf8).write(to: sourceRoot.appendingPathComponent("Note"))
        let config = AFPServerConfig(
            serverName: "Old Mac", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
            enableBonjour: false, supportedVersions: ["AFP2.2"], supportedUAMs: ["Cleartxt Passwrd"],
            transportUAMPolicy: AFPTransportUAMPolicy(tcpUAMs: ["Cleartxt Passwrd"]),
            allowGuest: false, users: AFPServerConfig.makeUsers(username: "alice", password: "secret")
        )
        let server = try await AFPServerCore(config: config, volumes: [
            LocalFilesystemVolume(name: "Macintosh HD", volumeID: 1, rootPath: sourceRoot, readOnly: true)
        ])
        let serverTask = Task<Void, Never> { _ = try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }
        let port = try #require(await server.boundTCPPort)

        func run(uam: String?) async throws -> AFPBackupSnapshotManifest {
            try await AFPBackupManager().runAdHocBackup(
                config: AFPBackupJobConfig(
                    id: "clear", name: "Clear",
                    transport: AFPBackupTransportConfig(transportType: "tcp", host: "127.0.0.1", port: port, uam: uam),
                    isGuest: false, username: "alice", volumeName: "Macintosh HD", destinationPath: destRoot.path
                ),
                credentials: AFPBackupCredentials(password: "secret")
            )
        }
        do {
            _ = try await run(uam: nil)
            Issue.record("The password was sent unencrypted.")
        } catch AFPError.cleartextPasswordRequired {
            // The job owner has to decide.
        }
        #expect(try await run(uam: "cleartext").status == .completed)
    }

    @Test("A chosen login method takes a name and password with accents on an AFP 3 server", arguments: ["dhx2", "dhcast128"])
    func accentsInChosenLogin(uam: String) async throws {
        let sourceRoot = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-accents-\(UUID().uuidString)")
        let destRoot = sourceRoot.appendingPathExtension("backup")
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: sourceRoot)
            try? FileManager.default.removeItem(at: destRoot)
        }
        let name = uam == "dhx2" ? "DHX2" : "DHCAST128"
        let server = try await AFPServerCore(
            config: AFPServerConfig(
                serverName: "New Mac", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, supportedVersions: ["AFP3.2"], supportedUAMs: [name],
                transportUAMPolicy: AFPTransportUAMPolicy(tcpUAMs: [name]),
                allowGuest: false, users: AFPServerConfig.makeUsers(username: "Zoë", password: "café")
            ),
            volumes: [LocalFilesystemVolume(name: "Macintosh HD", volumeID: 1, rootPath: sourceRoot, readOnly: true)]
        )
        let running = Task { _ = try? await server.start() }
        await server.waitUntilListening()
        let port = try #require(await server.boundTCPPort)
        let manifest = try? await AFPBackupManager().runAdHocBackup(
            config: AFPBackupJobConfig(
                id: "accents", name: "Accents",
                transport: AFPBackupTransportConfig(transportType: "tcp", host: "127.0.0.1", port: port, uam: uam),
                isGuest: false, username: "Zoë", volumeName: "Macintosh HD", destinationPath: destRoot.path
            ),
            credentials: AFPBackupCredentials(password: "café")
        )
        #expect(manifest?.status == .completed)
        await server.stop()
        await running.value
    }
}

private actor AttemptCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

/// A TCP transport whose connection breaks after a number of FPRead commands.
private actor DroppingTransport: AFPTransport {
    private let inner: DSITransport
    private var readsLeft: Int

    init(port: UInt16, readsBeforeDrop: Int) {
        inner = DSITransport(host: "127.0.0.1", port: port)
        readsLeft = readsBeforeDrop
    }

    func connect() async throws { try await inner.connect() }
    func disconnect() async { await inner.disconnect() }
    func getServerStatus() async throws -> Data { try await inner.getServerStatus() }
    func openSession() async throws { try await inner.openSession() }

    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        // FPRead is command 27 (Inside AppleTalk, 2nd Ed., page 13-41).
        if commandData.first == 27 { readsLeft -= 1 }
        guard readsLeft >= 0 else { throw DSIError.connectionClosed }
        return try await inner.sendAFPCommand(commandData)
    }

    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await inner.sendAFPWrite(commandData, writeData: writeData)
    }
}

extension AFPBackupTests {
    private func job(
        port: UInt16, destination: URL, interval: AFPBackupScheduleInterval = .hourly
    ) -> AFPBackupJobConfig {
        AFPBackupJobConfig(
            id: "job", name: "Job",
            transport: AFPBackupTransportConfig(transportType: "tcp", host: "127.0.0.1", port: port),
            isGuest: true, volumeName: "Macintosh HD", destinationPath: destination.path, interval: interval, enabled: true
        )
    }

    @Test("A real ._ file and the resource fork of its namesake get different places", arguments: [false, true])
    func appleDoubleNamesDontCollide(sidecarFirst: Bool) {
        let names = sidecarFirst ? ["._Letter", "Letter"] : ["Letter", "._Letter"]
        for folder in [[], ["Docs"]] as [[String]] {
            var plan = AFPBackupEngine.LocalPathPlan(directories: folder.isEmpty ? [] : [folder])
            let paths = names.map { plan.addFile($0, in: folder) }
            // Where each file goes, and where its resource fork goes on a disk without extended attributes.
            let places = paths.flatMap { path in
                [path, MetadataWriter.appleDoubleURL(for: URL(fileURLWithPath: "/" + path)).path.dropFirst().description]
            }
            #expect(Set(places).count == 4)
            #expect(paths[0] == (folder + [names[0]]).joined(separator: "/"))
        }
    }

    @Test("File sizes that a server makes up can't overflow the totals")
    func hugeSizes() {
        #expect(Int64.max.saturatingAdd(1) == .max)
        #expect(Int64.min.saturatingAdd(-1) == .min)
        #expect(Int64(-5).saturatingAdd(3) == -2)
        let record = AFPBackupFileRecord(
            relativePath: "A", remotePath: "A", dataForkLength: .max, resourceForkLength: .max,
            modificationTimestamp: nil, creationTimestamp: nil, finderInfoHex: nil, fileType: nil, fileCreator: nil,
            action: .copied, bytesTransferred: 0
        )
        #expect(record.totalForkBytes == .max)
    }

    #if os(Linux)
    /// The files are sparse: /dev/shm allows sizes that no real disk has.
    @Test("A backup of files with impossible sizes fails and does not crash")
    func hugeFiles() async throws {
        let root = URL(fileURLWithPath: "/dev/shm/aft-huge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["A", "B"] {
            let file = root.appendingPathComponent(name)
            _ = FileManager.default.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            // A kernel or container may refuse sizes like this; then there is nothing to test.
            guard (try? handle.truncate(atOffset: 5_000_000_000_000_000_000)) != nil else { return }
            try handle.close()
        }
        let destination = try makeTempDir("huge-dst")
        defer { try? FileManager.default.removeItem(at: destination) }
        let volume = LocalFilesystemVolume(name: "Macintosh HD", volumeID: 1, rootPath: root, readOnly: true)
        let server = try await AFPServerCore(
            config: AFPServerConfig(
                serverName: "Huge", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                advertisedTCPAddresses: ["127.0.0.1"], enableBonjour: false, supportedVersions: ["AFP3.1"],
                supportedUAMs: ["No User Authent"], allowGuest: true
            ),
            volumes: [volume]
        )
        let task = Task<Void, Never> { _ = try? await server.start() }
        await server.waitUntilListening()
        let boundPort = await server.boundTCPPort
        let port = try #require(boundPort)
        let session = try await openGuestSession(port: port)
        let manifest = try await AFPBackupEngine.runBackup(
            session: session, config: job(port: port, destination: destination), dryRun: true
        )
        #expect(manifest.totalLogicalBytes == .max)
        #expect(manifest.bytesTransferred == .max)
        await session.disconnect()
        await server.stop()
        task.cancel()
    }
    #endif

    @Test("A run that is cancelled while it copies waits for its next turn", arguments: [false, true])
    func cancelledWhileCopying(startedByHand: Bool) async throws {
        let root = try makeTempDir("src"), destination = try makeTempDir("dst")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: destination)
        }
        try Data(repeating: 1, count: 4_000_000).write(to: root.appendingPathComponent("Big"))
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let opened = AttemptCounter()
        let manager = AFPBackupManager(sessionOpener: { _, _ in
            await opened.increment()
            let session = AFPSession(
                config: AFPSessionConfig(transport: .tcp(host: "127.0.0.1", port: port), readOnly: true),
                transport: SlowTransport(port: port)
            )
            try await session.connect()
            try await session.loginGuest()
            return session
        })
        _ = try await manager.upsertJob(job(port: port, destination: destination))
        let start = Date()
        let run = Task {
            if startedByHand {
                _ = try? await manager.runBackupNow(jobID: "job")
            } else {
                await manager.runDueJobsIfNeeded(now: start)
            }
        }
        while await (manager.snapshot().jobs.first?.activeProgress?.bytesTransferred ?? 0) == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        await manager.cancelBackup(jobID: "job")
        await run.value
        await manager.runDueJobsIfNeeded(now: start + 61)
        #expect(await opened.count == 1)
        await server.stop()
        task.cancel()
    }

    @Test("A snapshot that does not say what it holds counts until the target changes")
    func snapshotWithoutSource() {
        var config = job(port: 548, destination: FileManager.default.temporaryDirectory)
        let snapshot = AFPBackupSnapshotManifest(
            id: "a", jobID: "job", jobName: "", serverName: "", volumeName: "", remoteSubpath: "/",
            contentSubdirectory: "", snapshotPath: "", previousSnapshotID: nil, startedAt: Date(), completedAt: Date(),
            durationSeconds: 0, status: .completed, filesCopied: 0, filesSkipped: 0, directoriesCreated: 0,
            bytesTransferred: 0, totalLogicalBytes: 0, errors: [], entries: [])
        #expect(config.lastSuccess(in: [snapshot], now: Date()) != nil)
        config.sourceChangedAt = Date()
        #expect(config.lastSuccess(in: [snapshot], now: Date()) == nil)
    }

    @Test("A backup folder that disappeared is not made again on the system disk", .timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func missingBackupDisk(leavesMountPoint: Bool, jobsAreSaved: Bool) async throws {
        let root = try makeTempDir("src"), destination = try makeTempDir("dst")
        let other = destination.appendingPathExtension("other")
        defer {
            for folder in [root, destination, other] { try? FileManager.default.removeItem(at: folder) }
        }
        try Data("a".utf8).write(to: root.appendingPathComponent("A"))
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let settings = root.appendingPathExtension("json")
        defer { try? FileManager.default.removeItem(at: settings) }
        func makeManager() -> AFPBackupManager {
            AFPBackupManager(
                configURL: jobsAreSaved ? settings : nil, destinationNotes: jobsAreSaved ? nil : settings,
                sessionOpener: { _, _ in try await openGuestSession(port: port) })
        }

        // The first run makes the folder.
        try FileManager.default.removeItem(at: destination)
        var config = job(port: port, destination: destination)
        var manager = makeManager()
        try await manager.upsertJob(config)
        try await manager.runBackupNow(jobID: "job")
        if !jobsAreSaved {
            // Another service can have a job with the same ID.
            let second = makeManager()
            try await second.upsertJob(job(port: port, destination: other))
            try await second.runBackupNow(jobID: "job")
            try FileManager.default.removeItem(at: other)
        }

        try FileManager.default.removeItem(at: destination)
        if leavesMountPoint { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false) }
        // Also after a restart, and when the job is saved again.
        manager = makeManager()
        try await manager.upsertJob(config)
        await #expect(throws: AFPBackupError.self) { try await manager.runBackupNow(jobID: "job") }
        #expect(await manager.snapshot().jobs.first?.lastError?.contains("Connect its disk") == true)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) == (leavesMountPoint ? [] : nil))

        if !jobsAreSaved { await manager.removeJob(id: "job") }
        config.destinationPath = jobsAreSaved ? other.path : destination.path
        try await manager.upsertJob(config)
        #expect(try await manager.runBackupNow(jobID: "job").status == .completed)
        await server.stop()
        task.cancel()
    }

    @Test("A backup that is changed to another server is due at once")
    func changedSourceIsDue() async throws {
        let root = try makeTempDir("src"), destination = try makeTempDir("dst")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: destination)
        }
        try Data("a".utf8).write(to: root.appendingPathComponent("A"))
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let opened = AttemptCounter()
        let session: @Sendable () async throws -> AFPSession = { try await openGuestSession(port: port) }
        let manager = AFPBackupManager(sessionOpener: { _, _ in
            await opened.increment()
            return try await session()
        })
        var config = job(port: port, destination: destination, interval: .weekly)
        _ = try await manager.upsertJob(config)
        await manager.runDueJobsIfNeeded()
        #expect(await manager.snapshot().jobs.first?.health == .healthy)

        // Any other change leaves it alone.
        config.name = "Renamed"
        _ = try await manager.upsertJob(config)
        await manager.runDueJobsIfNeeded()
        #expect(await opened.count == 1)

        config.transport.host = "192.0.2.7"
        _ = try await manager.upsertJob(config)
        #expect(await manager.snapshot().jobs.first?.health == .neverBackedUp)
        await manager.runDueJobsIfNeeded()
        #expect(await opened.count == 2)
        #expect(await manager.snapshot().jobs.first?.health == .healthy)
        await server.stop()
        task.cancel()
    }

    @Test("A target's own password goes when its server or user changes, and stays otherwise")
    func passwordOfChangedTarget() async throws {
        let destination = try makeTempDir("dst")
        defer { try? FileManager.default.removeItem(at: destination) }
        let store = MemoryCredentials()
        let manager = AFPBackupManager(credentialsStore: store)
        var config = job(port: 548, destination: destination)
        config.isGuest = false
        config.username = "ann"
        _ = try await manager.upsertJob(config, credentials: AFPBackupCredentials(password: "first"))
        let key = config.credentialKey
        #expect(store.get(serverKey: key, kind: .loginPassword) == "first")

        config.name = "Renamed"
        _ = try await manager.upsertJob(config)
        #expect(store.get(serverKey: key, kind: .loginPassword) == "first")

        config.transport.host = "192.0.2.7"
        _ = try await manager.upsertJob(config)
        #expect(store.get(serverKey: key, kind: .loginPassword) == "")

        config.username = "bob"
        _ = try await manager.upsertJob(config, credentials: AFPBackupCredentials(password: "second"))
        #expect(store.get(serverKey: key, kind: .loginPassword) == "second")
    }

    @Test("A destination that changes during a backup does not count as backed up", .timeLimit(.minutes(1)))
    func destinationChangedDuringBackup() async throws {
        let root = try makeTempDir("src"), first = try makeTempDir("dst1"), second = try makeTempDir("dst2")
        defer { for folder in [root, first, second] { try? FileManager.default.removeItem(at: folder) } }
        try Data("a".utf8).write(to: root.appendingPathComponent("A"))
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let (opening, opened) = AsyncStream.makeStream(of: Void.self)
        let (changes, changed) = AsyncStream.makeStream(of: Void.self)
        let session: @Sendable () async throws -> AFPSession = { try await openGuestSession(port: port) }
        let manager = AFPBackupManager(sessionOpener: { _, _ in
            opened.yield()
            for await _ in changes { break }
            return try await session()
        })
        var config = job(port: port, destination: first)
        _ = try await manager.upsertJob(config)
        let run = Task { try await manager.runBackupNow(jobID: "job") }
        for await _ in opening { break }
        config.destinationPath = second.path
        _ = try await manager.upsertJob(config)
        changed.yield()
        #expect(try await run.value.snapshotPath.hasPrefix(first.path))
        #expect(await manager.snapshot().jobs.first?.health == .neverBackedUp)
        await server.stop()
        task.cancel()
    }

    @Test("After the clock was wrong, a backup from the future does not hold up the next ones", .timeLimit(.minutes(1)))
    func backupFromTheFuture() async throws {
        let root = try makeTempDir("src"), destination = try makeTempDir("dst")
        defer { for folder in [root, destination] { try? FileManager.default.removeItem(at: folder) } }
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        var config = job(port: port, destination: destination)
        let now = Date()
        config.createdAt = now - 60 * 86_400
        let manager = AFPBackupManager(sessionOpener: { _, _ in try await self.openGuestSession(port: port) })
        _ = try await manager.upsertJob(config)
        _ = try await manager.runBackupNow(jobID: "job")
        // A clock that is a few minutes off is normal and needs no second backup.
        await manager.runDueJobsIfNeeded(now: now - 120)
        #expect(AFPBackupEngine.listSnapshotsSync(in: destination.path).count == 1)
        await manager.runDueJobsIfNeeded(now: now - 30 * 86_400)
        #expect(AFPBackupEngine.listSnapshotsSync(in: destination.path).count == 2)
        await server.stop()
        task.cancel()
    }

    @Test("Shutting down waits until a running backup has cleaned up", .timeLimit(.minutes(1)))
    func shutDownWaits() async throws {
        let destination = try makeTempDir("dst")
        defer { try? FileManager.default.removeItem(at: destination) }
        let attempts = AttemptCounter(), cleanups = AttemptCounter()
        let manager = AFPBackupManager(sessionOpener: { _, _ in
            await attempts.increment()
            try? await Task.sleep(for: .seconds(50))
            await Task { try? await Task.sleep(for: .milliseconds(200)) }.value
            await cleanups.increment()
            throw CancellationError()
        })
        _ = try await manager.upsertJob(job(port: 9, destination: destination))
        let run = Task { try await manager.runBackupNow(jobID: "job") }
        while await attempts.count == 0 { try await Task.sleep(for: .milliseconds(5)) }
        await manager.shutDown()
        #expect(await cleanups.count == 1)
        await #expect(throws: CancellationError.self) { _ = try await manager.runBackupNow(jobID: "job") }
        _ = await run.result
    }

    @Test("A kept copy goes to the folder's place now, and never over another file")
    func keptCopyPlace() {
        // Earlier, only "Foo " was there, in "Foo". Now there is a "Foo" too, and it comes first.
        var plan = AFPBackupEngine.LocalPathPlan(directories: [["Foo"], ["Foo "]])
        #expect(plan.addFile("x", in: ["Foo"]) == "Foo/x")
        #expect(plan.keepFile("Foo /x", earlierPath: "Foo/x") == "Foo (2)/x")
        #expect(plan.keepFile("Foo /Sub/y", earlierPath: "Foo/Sub/y") == "Foo (2)/Sub/y")
        #expect(plan.keepFile("Foo /Sub/z", earlierPath: "Foo/Sub/z") == "Foo (2)/Sub/z")
        #expect(plan.keepFile("x", earlierPath: "Foo") == "Foo (3)")
        // A file "B/C" in "A" has nothing to do with a folder "A/B".
        plan = AFPBackupEngine.LocalPathPlan(directories: [["A"], ["A/B"]])
        let name = AFPBackupEngine.sanitizeLocalComponent("B/C", fallback: "")
        #expect(plan.keepFile("A/B/C", earlierPath: "A/\(name)") == "A/\(name)")
    }

    @Test("A server that can't be reached is named, with the reason")
    func unreachableServer() async throws {
        let destination = try makeTempDir("dst")
        defer { try? FileManager.default.removeItem(at: destination) }
        let config = job(port: 1, destination: destination)
        let session = AFPSession(
            config: AFPSessionConfig(transport: .tcp(host: "127.0.0.1", port: 1)),
            transport: DSITransport(host: "127.0.0.1", port: 1))
        let error = await #expect(throws: AFPBackupError.self) {
            _ = try await AFPBackupManager.logIn(session, to: config, password: nil)
        }
        let text = error?.localizedDescription ?? ""
        #expect(text.contains("127.0.0.1") && text.contains("refused"), "\(text)")
        #expect(!text.contains("NIO"), "\(text)")
    }

    @Test("Of a saved AppleTalk server, the backup signs in only at the one with its name", .timeLimit(.minutes(1)))
    func namedServer() async throws {
        let root = try makeTempDir("src"), destination = try makeTempDir("dst")
        defer { for folder in [root, destination] { try? FileManager.default.removeItem(at: folder) } }
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        func logIn(as name: String?) async throws {
            var config = job(port: port, destination: destination)
            config.transport.transportType = "ethertalk"
            config.transport.serverName = name
            let session = AFPSession(
                config: AFPSessionConfig(transport: .tcp(host: "127.0.0.1", port: port)),
                transport: DSITransport(host: "127.0.0.1", port: port))
            await (try AFPBackupManager.logIn(session, to: config, password: nil)).disconnect()
        }
        try await logIn(as: nil)
        await #expect(throws: AFPBackupError.self) { try await logIn(as: "Somebody Else") }
        await server.stop()
        task.cancel()
    }

    @Test("A backup has logged out when it returns", .timeLimit(.minutes(1)), arguments: [false, true])
    func logsOut(adHoc: Bool) async throws {
        let root = try makeTempDir("src"), destination = try makeTempDir("dst")
        defer { for folder in [root, destination] { try? FileManager.default.removeItem(at: folder) } }
        try Data("a".utf8).write(to: root.appendingPathComponent("A"))
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let transport = CountingTransport(port: port)
        let manager = AFPBackupManager(sessionOpener: { _, _ in
            let session = AFPSession(
                config: AFPSessionConfig(transport: .tcp(host: "127.0.0.1", port: port), readOnly: true), transport: transport)
            try await session.connect()
            try await session.loginGuest()
            return session
        })
        let config = job(port: port, destination: destination)
        if adHoc {
            _ = try await manager.runAdHocBackup(config: config)
        } else {
            _ = try await manager.upsertJob(config)
            _ = try await manager.runBackupNow(jobID: "job")
        }
        #expect(await transport.disconnects > 0)
        await server.stop()
        task.cancel()
    }

    @Test("A resource of more than 4 MB is read whole from a server", .timeLimit(.minutes(1)))
    func largeRemoteResource() async throws {
        let root = try makeTempDir("src")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("Sounds"))
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let sound = Data((0..<(5 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        func be32(_ value: Int) -> Data { Data(UInt32(value).bigEndianBytes) }
        // Inside Macintosh: More Macintosh Toolbox, p. 1-121: header, data, and a map with one type and one resource.
        let data = be32(sound.count) + sound
        var map = Data(count: 24) + Data([0, 28, 0, 50, 0, 0]) + Data("snd ".utf8)
        map += Data([0, 0, 0, 10, 0, 128, 0xFF, 0xFF, 0, 0, 0, 0, 0, 0, 0, 0])
        var fork = be32(256) + be32(256 + data.count) + be32(data.count) + be32(map.count)
        fork += Data(count: 240) + data + map
        try await writeResourceForkOverAFP(port: port, fileName: "Sounds", resourceFork: fork)

        let session = try await openGuestSession(port: port)
        try await session.openVolume("Macintosh HD")
        let read = try await ResourceForkInspector.readRemote(session: session, path: "Sounds", type: "snd ", id: 128).data
        #expect(read == sound)
        await session.disconnect()
        await server.stop()
        task.cancel()
    }

    @Test("A backup that fails removes its partial copy", .timeLimit(.minutes(1)))
    func failedRunIsRemoved() async throws {
        let root = try makeTempDir("src"), destination = try makeTempDir("dst")
        defer { for folder in [root, destination] { try? FileManager.default.removeItem(at: folder) } }
        try Data("a".utf8).write(to: root.appendingPathComponent("A"))
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let session = try await openGuestSession(port: port)
        await #expect(throws: (any Error).self) {
            try await AFPBackupEngine.runBackup(session: session, config: job(port: port, destination: destination)) { update in
                // A folder in the place of the manifest makes the last step fail.
                guard update.phase == .backingUp, let staging = try? FileManager.default.contentsOfDirectory(
                    at: destination, includingPropertiesForKeys: nil
                ).first else { return }
                let manifest = staging.appendingPathComponent(AFPBackupSnapshotManifest.manifestFilename)
                try? FileManager.default.createDirectory(
                    at: manifest.appendingPathComponent("x"), withIntermediateDirectories: true)
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        await session.disconnect()
        await server.stop()
        task.cancel()
    }
}

/// A TCP transport on which each FPRead takes a while.
private actor SlowTransport: AFPTransport {
    private let inner: DSITransport

    init(port: UInt16) { inner = DSITransport(host: "127.0.0.1", port: port) }

    func connect() async throws { try await inner.connect() }
    func disconnect() async { await inner.disconnect() }
    func getServerStatus() async throws -> Data { try await inner.getServerStatus() }
    func openSession() async throws { try await inner.openSession() }
    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        if commandData.first == 27 { try await Task.sleep(for: .milliseconds(50)) }
        return try await inner.sendAFPCommand(commandData)
    }
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await inner.sendAFPWrite(commandData, writeData: writeData)
    }
}

// MARK: - What each kind of file gives

extension AFPBackupTests {
    /// A run with one file of each kind, and what the snapshot says about it.
    @Test("Each kind of file is counted and recorded once", .timeLimit(.minutes(1)))
    func everyOutcome() async throws {
        let root = try makeTempDir("kinds-src"), destination = try makeTempDir("kinds-dst")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: destination)
        }
        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(name))
        }
        for name in ["1 same", "2 changed", "4 unreadable"] { try write(name, "first") }
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let config = job(port: port, destination: destination)

        let first = try await openGuestSession(port: port)
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let baseline = try await AFPBackupEngine.runBackup(session: first, config: config, now: start)
        await first.disconnect()
        #expect(baseline.status == .completed)

        try write("2 changed", "second version")
        try write("3 new", "brand new")
        try write("4 unreadable", "second try")
        try write("5 new and unreadable", "never seen")
        let names = ["1 same", "2 changed", "3 new", "4 unreadable", "5 new and unreadable"]

        // Without copying anything, every changed file counts, readable or not.
        let dry = try await openGuestSession(port: port)
        let preview = try await AFPBackupEngine.runBackup(session: dry, config: config, dryRun: true, now: start + 50)
        await dry.disconnect()
        #expect(preview.status == .dryRun)
        #expect(preview.entries.map(\.relativePath).sorted() == names)
        #expect(actions(preview) == [.linked, .wouldCopy, .wouldCopy, .wouldCopy, .wouldCopy])
        #expect(preview.filesCopied == 4 && preview.filesSkipped == 1)
        #expect(preview.bytesTransferred == 14 + 9 + 10 + 10)

        let progress = ProgressLog()
        let second = try await session(port: port, refusing: ["4 unreadable", "5 new and unreadable"])
        let run = try await AFPBackupEngine.runBackup(session: second, config: config, now: start + 100) { progress.add($0) }
        await second.disconnect()

        #expect(run.status == .completedWithErrors)
        #expect(run.entries.map(\.relativePath).sorted() == names)
        #expect(actions(run) == [.linked, .copied, .copied, .linked, .error])
        #expect(run.filesCopied == 2 && run.filesSkipped == 1)
        #expect(run.bytesTransferred == 14 + 9)
        #expect(run.totalLogicalBytes == 5 + 14 + 9 + 10 + 10)
        #expect(run.errors.map(\.relativePath).sorted() == ["4 unreadable", "5 new and unreadable"])
        #expect(run.previousSnapshotID == baseline.id)
        let records = Dictionary(uniqueKeysWithValues: run.entries.map { ($0.relativePath, $0) })
        #expect(records["2 changed"]?.bytesTransferred == 14 && records["2 changed"]?.dataForkLength == 14)
        #expect(records["1 same"]?.bytesTransferred == 0 && records["1 same"]?.dataForkLength == 5)
        // The record of a kept copy describes that copy, so that the next run tries again.
        #expect(records["4 unreadable"]?.dataForkLength == 5)
        #expect(records["5 new and unreadable"]?.dataForkLength == 10)

        let content = URL(fileURLWithPath: run.snapshotPath).appendingPathComponent(run.contentSubdirectory)
        let texts = names.map { try? String(decoding: Data(contentsOf: content.appendingPathComponent($0)), as: UTF8.self) }
        #expect(texts == ["first", "second version", "brand new", "first", nil])
        #expect(try manifestOnDisk(run) == run.entries)

        let last = try #require(progress.all.last)
        #expect(last.phase == .finalizing)
        #expect(last.filesCopied == 2 && last.filesSkipped == 1 && last.filesProcessed == 5 && last.totalFiles == 5)
        #expect(last.bytesTransferred == 23 && last.totalBytesToTransfer == 14 + 9 + 10 + 10)
        #expect(progress.all.first?.phase == .scanning)

        await server.stop()
        task.cancel()
    }

    /// The earlier copy disappears between the plan and the moment it is linked.
    @Test("An unchanged file whose earlier copy is gone is read from the server", .timeLimit(.minutes(1)), arguments: [
        false, true,
    ])
    func earlierCopyGone(unreadable: Bool) async throws {
        let root = try makeTempDir("gone-src"), destination = try makeTempDir("gone-dst")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: destination)
        }
        try Data("content".utf8).write(to: root.appendingPathComponent("Letter"))
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let config = job(port: port, destination: destination)
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let first = try await openGuestSession(port: port)
        let baseline = try await AFPBackupEngine.runBackup(session: first, config: config, now: start)
        await first.disconnect()
        let earlier = URL(fileURLWithPath: baseline.snapshotPath).appendingPathComponent(baseline.contentSubdirectory)

        let second = try await session(port: port, refusing: unreadable ? ["Letter"] : [])
        let run = try await AFPBackupEngine.runBackup(session: second, config: config, now: start + 100) { update in
            if update.phase == .backingUp { try? FileManager.default.removeItem(at: earlier.appendingPathComponent("Letter")) }
        }
        await second.disconnect()
        #expect(actions(run) == [unreadable ? .error : .copied])
        #expect(run.filesCopied == (unreadable ? 0 : 1) && run.filesSkipped == 0)
        #expect(run.bytesTransferred == (unreadable ? 0 : 7))
        #expect(run.status == (unreadable ? .failed : .completed))
        #expect(run.errors.count == (unreadable ? 1 : 0))
        await server.stop()
        task.cancel()
    }

    @Test("A cancelled run leaves no folder behind", .timeLimit(.minutes(1)))
    func cancelledRunIsRemoved() async throws {
        let root = try makeTempDir("cancel-src"), destination = try makeTempDir("cancel-dst")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: destination)
        }
        for name in ["A", "B", "C"] { try Data("text".utf8).write(to: root.appendingPathComponent(name)) }
        let (server, task, port) = try await startLoopbackAFPServer(volumeRoot: root)
        let config = job(port: port, destination: destination)
        let session = try await openGuestSession(port: port)
        let run = try await Task {
            try await AFPBackupEngine.runBackup(session: session, config: config) { update in
                // The callback runs in the backup's own task.
                if update.filesProcessed == 1, update.phase == .backingUp { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }.value
        #expect(run.status == .cancelled)
        #expect(run.entries.count < 3 && run.errors.isEmpty)
        #expect(run.filesCopied == run.entries.count)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        await session.disconnect()
        await server.stop()
        task.cancel()
    }

    /// The actions in the order of the file names.
    private func actions(_ manifest: AFPBackupSnapshotManifest) -> [AFPBackupEntryAction] {
        manifest.entries.sorted { $0.relativePath < $1.relativePath }.map(\.action)
    }

    private func manifestOnDisk(_ manifest: AFPBackupSnapshotManifest) throws -> [AFPBackupFileRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let file = URL(fileURLWithPath: manifest.snapshotPath).appendingPathComponent(AFPBackupSnapshotManifest.manifestFilename)
        return try decoder.decode(AFPBackupSnapshotManifest.self, from: Data(contentsOf: file)).entries
    }

    private func session(port: UInt16, refusing names: [String]) async throws -> AFPSession {
        let session = AFPSession(
            config: AFPSessionConfig(transport: .tcp(host: "127.0.0.1", port: port), readOnly: true),
            transport: RefusingTransport(port: port, names: names)
        )
        try await session.connect()
        try await session.loginGuest()
        return session
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [AFPBackupProgress] = []
    var all: [AFPBackupProgress] { lock.withLock { updates } }
    func add(_ update: AFPBackupProgress) { lock.withLock { updates.append(update) } }
}

private final class MemoryCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var passwords: [String: String] = [:]
    func set(_ password: String, serverKey: String, kind: CredentialKind) throws {
        lock.withLock { passwords["\(serverKey) \(kind.rawValue)"] = password }
    }
    func get(serverKey: String, kind: CredentialKind) -> String {
        lock.withLock { passwords["\(serverKey) \(kind.rawValue)"] ?? "" }
    }
    func removeAll(serverKey: String) throws {
        lock.withLock { passwords = passwords.filter { !$0.key.hasPrefix("\(serverKey) ") } }
    }
}

/// A TCP transport that takes a moment to disconnect, and counts it.
private actor CountingTransport: AFPTransport {
    private let inner: DSITransport
    private(set) var disconnects = 0

    init(port: UInt16) { inner = DSITransport(host: "127.0.0.1", port: port) }

    func connect() async throws { try await inner.connect() }
    func disconnect() async {
        try? await Task.sleep(for: .milliseconds(200))
        await inner.disconnect()
        disconnects += 1
    }
    func getServerStatus() async throws -> Data { try await inner.getServerStatus() }
    func openSession() async throws { try await inner.openSession() }
    func sendAFPCommand(_ commandData: Data) async throws -> Data { try await inner.sendAFPCommand(commandData) }
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await inner.sendAFPWrite(commandData, writeData: writeData)
    }
}

/// A TCP transport to a server that does not let some files be opened.
private actor RefusingTransport: AFPTransport {
    private let inner: DSITransport
    private let names: [Data]

    init(port: UInt16, names: [String]) {
        inner = DSITransport(host: "127.0.0.1", port: port)
        self.names = names.map { Data($0.utf8) }
    }

    func connect() async throws { try await inner.connect() }
    func disconnect() async { await inner.disconnect() }
    func getServerStatus() async throws -> Data { try await inner.getServerStatus() }
    func openSession() async throws { try await inner.openSession() }
    func sendAFPCommand(_ commandData: Data) async throws -> Data {
        // FPOpenFork is command 26 (Inside AppleTalk, 2nd Ed., Ch. 13) and ends with the file's name.
        if commandData.first == 26, names.contains(where: { commandData.range(of: $0) != nil }) {
            throw AFPError.afpError(code: AFPResultCode.accessDenied.rawValue)
        }
        return try await inner.sendAFPCommand(commandData)
    }
    func sendAFPWrite(_ commandData: Data, writeData: Data) async throws -> Data {
        try await inner.sendAFPWrite(commandData, writeData: writeData)
    }
}
