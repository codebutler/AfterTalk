// RemoteAFPProxyVolumeTests.swift
// AFPServerTests
//
// End-to-end integration tests for GitHub Issue #400:
// AFP-over-AppleTalk (ASP) to AFP-over-TCP (DSI) Proxy Volume (`RemoteAFPProxyVolume`).
//
// Exercises:
// - Structured RFC 3986 `RemoteAFPProxyConfig.parse` URL parsing & secret redaction
// - Real upstream AFP 3.2 TCP/DSI server (DHX2 auth, UTF-8 names, dual forks, 32-byte FinderInfo)
//   bridged via `RemoteAFPProxyVolume` into a real downstream AFP 2.1 AppleTalk/ASP server
//   mounted by a real downstream AFP 2.1 AppleTalk/ASP `AFPClient`
// - Full round-trip: `getVolumeParams`, `FPEnumerate`, `FPCreateDir`, `FPCreateFile`,
//   data fork + resource fork read/write/truncate/flush, `FPGetFileDirParms` / `FPSetFileDirParms`
//   (32-byte FinderInfo + timestamps), `FPRename`, `FPMoveAndRename`, `FPDelete`
// - Read-only enforcement (`kFPVolLocked -5031`) on a writable upstream volume
// - Transparent upstream TCP/DSI disconnect & reconnect recovery without dropping the downstream ASP mount

#if !os(WASI)

import Foundation
import Testing
import TestSupport
@testable import AFPProtocol
@testable import AFPServer
import AppleTalkCore
import ClassicMacFormats
import Utilities

@Suite("RemoteAFPProxyVolume End-to-End Tests (Issue #400)", .serialized)
struct RemoteAFPProxyVolumeTests {

    /// Build a realistic 32-byte HFS `FinderInfo` (FInfo + FXInfo) with custom Type, Creator,
    /// Finder flags, and icon location for lossless round-trip verification.
    private func makeTestFinderInfo(
        type: String,
        creator: String,
        flags: UInt16 = 0x0104,
        locationY: Int16 = 48,
        locationX: Int16 = 96
    ) -> FinderInfo {
        var data = Data(count: 32)
        let typeBytes = Array(type.utf8.prefix(4))
        let creatorBytes = Array(creator.utf8.prefix(4))
        for i in 0..<min(4, typeBytes.count) { data[i] = typeBytes[i] }
        for i in 0..<min(4, creatorBytes.count) { data[4 + i] = creatorBytes[i] }
        data[8] = UInt8((flags >> 8) & 0xFF)
        data[9] = UInt8(flags & 0xFF)
        let yBits = UInt16(bitPattern: locationY)
        let xBits = UInt16(bitPattern: locationX)
        data[10] = UInt8((yBits >> 8) & 0xFF)
        data[11] = UInt8(yBits & 0xFF)
        data[12] = UInt8((xBits >> 8) & 0xFF)
        data[13] = UInt8(xBits & 0xFF)
        // Non-zero FXInfo bytes (bytes 16..31) to prove all 32 bytes round-trip intact
        data[24] = 0x12
        data[25] = 0x34
        return FinderInfo(data: data, isDirectory: false)
    }

    // MARK: - 1. Structured RFC 3986 URL Parser & Redaction

    @Test("RemoteAFPProxyConfig.parse handles guest, credentials, custom port, IPv6, percent-encoding, and query flags")
    func parseProxyConfigURLs() throws {
        // Guest with default port and space in volume name
        let guest = try RemoteAFPProxyConfig.parse("afp://192.168.1.50/Snow%20Leopard%20HD")
        #expect(guest.host == "192.168.1.50")
        #expect(guest.port == 548)
        #expect(guest.remoteVolume == "Snow Leopard HD")
        #expect(guest.effectiveDisplayName == "Snow Leopard HD")
        #expect(guest.isGuest == true)
        #expect(guest.username == "")
        #expect(guest.password == nil)
        #expect(guest.isReadOnly == false)
        #expect(guest.formattedURL(includeCredentials: false) == "afp://192.168.1.50/Snow%20Leopard%20HD")

        // Authenticated with custom port, query display name, and ro=1
        let auth = try RemoteAFPProxyConfig.parse(
            "afp://alex:p%40ss%3Aword@mac-mini.local:5480/Archive%20Disk?name=Retro+Archive&ro=1"
        )
        #expect(auth.host == "mac-mini.local")
        #expect(auth.port == 5480)
        #expect(auth.remoteVolume == "Archive Disk")
        #expect(auth.effectiveDisplayName == "Retro Archive")
        #expect(auth.isGuest == false)
        #expect(auth.username == "alex")
        #expect(auth.password == "p@ss:word")
        #expect(auth.isReadOnly == true)
        #expect(auth.withoutSecrets().password == nil)
        #expect(auth.formattedURL(includeCredentials: false) == "afp://alex@mac-mini.local:5480/Archive%20Disk")
        #expect(!auth.formattedURL(includeCredentials: false).contains("p@ss"))

        // Bracketed IPv6 literal with port
        let ipv6 = try RemoteAFPProxyConfig.parse("afp://[::1]:10548/Shared")
        #expect(ipv6.host == "::1")
        #expect(ipv6.port == 10548)
        #expect(ipv6.remoteVolume == "Shared")
        #expect(ipv6.formattedURL() == "afp://[::1]:10548/Shared")

        // Error cases
        #expect(throws: RemoteAFPProxyConfigError.invalidScheme("http")) {
            _ = try RemoteAFPProxyConfig.parse("http://host/Share")
        }
        #expect(throws: RemoteAFPProxyConfigError.missingVolumeName) {
            _ = try RemoteAFPProxyConfig.parse("afp://192.168.1.50")
        }
        #expect(throws: RemoteAFPProxyConfigError.missingVolumeName) {
            _ = try RemoteAFPProxyConfig.parse("afp://192.168.1.50/")
        }
        #expect(throws: RemoteAFPProxyConfigError.missingHost) {
            _ = try RemoteAFPProxyConfig.parse("afp:///Share")
        }
        #expect(throws: RemoteAFPProxyConfigError.invalidPort("99999")) {
            _ = try RemoteAFPProxyConfig.parse("afp://host:99999/Share")
        }
    }

    // MARK: - 2. Full End-to-End ASP (AFP 2.1) -> RemoteAFPProxyVolume -> DSI (AFP 3.2)

    @Test("End-to-end AFP 2.1 AppleTalk/ASP client through RemoteAFPProxyVolume to AFP 3.2 TCP/DSI server")
    func endToEndASPToDSIRoundTrip() async throws {
        let upstreamRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: upstreamRoot) }

        // 1. Start real upstream AFP 3.2-only TCP/DSI server (matching Mac OS X 10.6+ Snow Leopard:
        //    AFP 3.x + UTF-8 + DHX2 authenticated, zero AppleTalk)
        let upstreamLocalVol = LocalFilesystemVolume(
            name: "SnowLeopardHD",
            volumeID: 1,
            rootPath: upstreamRoot,
            readOnly: false
        )
        let upstreamUser = AFPServerUser(username: "snow", password: "leopard106")
        let upstreamConfig = AFPServerConfig.build(
            serverName: "Snow Leopard Server",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            enableSLP: false,
            supportedVersions: ["AFP3.2", "AFP3.1", "AFPX03"],
            allowGuest: false,
            users: [upstreamUser],
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let upstreamServer = try await AFPServerCore(config: upstreamConfig, volumes: [upstreamLocalVol])
        let upstreamTask = Task { try? await upstreamServer.start() }
        await upstreamServer.waitUntilListening()
        let upstreamPort = try #require(await upstreamServer.boundTCPPort)

        // Seed upstream server via a real AFP 3.2 TCP/DSI client with a UTF-8 file, data fork,
        // resource fork, and 32-byte FinderInfo.
        let seedClient = AFPClient(host: "127.0.0.1", port: upstreamPort)
        try await seedClient.connect()
        #expect(await seedClient.afpVersion >= .afp32)
        try await seedClient.login(username: "snow", password: "leopard106")
        let seedVol = try await seedClient.openVolume(name: "SnowLeopardHD")

        let utf8FileName = "Café Notes.txt"
        try await seedClient.createFile(volumeID: seedVol, directoryID: 2, name: utf8FileName)
        let seedData = Data("Hello from Mac OS X 10.6 Snow Leopard AFP 3.2!".utf8)
        let seedDataFork = try await seedClient.openFork(
            volumeID: seedVol,
            directoryID: 2,
            path: utf8FileName,
            resourceFork: false,
            accessMode: .readWrite
        )
        _ = try await seedClient.writeExt(forkRefNum: seedDataFork, offset: 0, data: seedData)
        try await seedClient.closeFork(seedDataFork)

        let seedRsrc = Data([0x00, 0x00, 0x01, 0x00, 0xDE, 0xAD, 0xBE, 0xEF, 0x54, 0x45, 0x58, 0x54])
        let seedRsrcFork = try await seedClient.openFork(
            volumeID: seedVol,
            directoryID: 2,
            path: utf8FileName,
            resourceFork: true,
            accessMode: .readWrite
        )
        _ = try await seedClient.writeExt(forkRefNum: seedRsrcFork, offset: 0, data: seedRsrc)
        try await seedClient.closeFork(seedRsrcFork)

        let seedFinderInfo = makeTestFinderInfo(type: "TEXT", creator: "ttxt", flags: 0x0104, locationY: 40, locationX: 80)
        try await seedClient.setFileDirParams(
            volumeID: seedVol,
            directoryID: 2,
            path: utf8FileName,
            finderInfo: seedFinderInfo
        )
        await seedClient.disconnect()

        // 2. Start real downstream AFP 2.1 AppleTalk/ASP server exposing RemoteAFPProxyVolume
        let bus = LToUDPPacketBus()
        let proxyConfig = RemoteAFPProxyConfig(
            host: "127.0.0.1",
            port: upstreamPort,
            remoteVolume: "SnowLeopardHD",
            displayName: "Bridged Snow HD",
            isGuest: false,
            username: "snow",
            password: "leopard106",
            isReadOnly: false
        )
        let proxyVolume = RemoteAFPProxyVolume(config: proxyConfig, volumeID: 1)

        let downstreamConfig = AFPServerConfig(
            serverName: "AfterTalk Bridge",
            interface: "ltoudp",
            localNode: 160,
            network: 0,
            enableAppleTalk: true,
            enableTCP: false,
            enableBonjour: false,
            enableSLP: false,
            supportedVersions: ["AFPVersion 2.1", "AFPVersion 2.0"],
            supportedUAMs: ["No User Authent"],
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let downstreamServer = try await AFPServerCore(
            config: downstreamConfig,
            volumes: [proxyVolume],
            ioFactory: {
                LToUDPService(
                    isServerNode: true,
                    preferredNode: 160,
                    senderID: 0xAA40_0160,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        )
        let downstreamTask = Task { try? await downstreamServer.start() }
        await downstreamServer.waitUntilListening()

        // 3. Connect real downstream AFP 2.1 AppleTalk/ASP client (Classic Mac simulation)
        let classicClient = AFPClient(transport: AppleTalkTransport(
            interface: "ltoudp",
            serverSLS: AppleTalkAddress(network: 0, node: 160, socket: 250),
            sourceSocket: 244,
            localNode: 25,
            ioFactory: {
                LToUDPService(
                    preferredNode: 25,
                    senderID: 0xAA40_0025,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        ))

        defer {
            Task {
                await classicClient.disconnect()
                await downstreamServer.stop()
                downstreamTask.cancel()
                await upstreamServer.stop()
                upstreamTask.cancel()
            }
        }

        try await classicClient.connect()
        #expect(await classicClient.afpVersion == .afp21)
        try await classicClient.loginGuest()

        // Verify volume list and volume parameters
        let listedVolumes = try await classicClient.getVolumes()
        #expect(listedVolumes.map(\.name) == ["Bridged Snow HD"])

        let volID = try await classicClient.openVolume(name: "Bridged Snow HD")
        let volParms = try await classicClient.getVolumeParams(volID)
        #expect(volParms.totalBytes > 0)
        #expect(!volParms.attributes.contains(.readOnly))

        // Verify FPEnumerate sees the pre-seeded UTF-8 file with exact dual fork lengths & FinderInfo
        let rootItems = try await classicClient.enumerate(volumeID: volID, directoryID: 2)
        #expect(rootItems.count == 1)
        let seededItem = try #require(rootItems.first)
        #expect(seededItem.name == utf8FileName)
        #expect(seededItem.dataForkLength == Int64(seedData.count))
        #expect(seededItem.resourceForkLength == Int64(seedRsrc.count))
        #expect(seededItem.finderInfo?.data == seedFinderInfo.data)

        // Read pre-seeded data fork and resource fork through ASP -> Proxy -> DSI
        let readDataFork = try await classicClient.openFork(
            volumeID: volID, directoryID: 2, path: utf8FileName, resourceFork: false, accessMode: .readOnly
        )
        let readDataBytes = try await classicClient.read(forkRefNum: readDataFork, offset: 0, length: 4096)
        #expect(readDataBytes == seedData)
        try await classicClient.closeFork(readDataFork)

        let readRsrcFork = try await classicClient.openFork(
            volumeID: volID, directoryID: 2, path: utf8FileName, resourceFork: true, accessMode: .readOnly
        )
        let readRsrcBytes = try await classicClient.read(forkRefNum: readRsrcFork, offset: 0, length: 4096)
        #expect(readRsrcBytes == seedRsrc)
        try await classicClient.closeFork(readRsrcFork)

        // FPCreateDir + FPCreateFile + Data Fork & Resource Fork Write/Truncate/Flush/Read
        let docsDirID = try await classicClient.createDirectory(volumeID: volID, directoryID: 2, name: "Classic Docs")
        #expect(docsDirID >= 3)
        let archiveDirID = try await classicClient.createDirectory(volumeID: volID, directoryID: 2, name: "Archive")
        #expect(archiveDirID >= 3 && archiveDirID != docsDirID)

        try await classicClient.createFile(volumeID: volID, directoryID: docsDirID, name: "ReadMe")

        let writeDataPayload = Data("Written by Classic Mac over AppleTalk ASP -> DSI proxy! (with extra tail)".utf8)
        let truncatedLen = 55
        let dfWrite = try await classicClient.openFork(
            volumeID: volID, directoryID: docsDirID, path: "ReadMe", resourceFork: false, accessMode: .readWrite
        )
        let lastOff = try await classicClient.write(forkRefNum: dfWrite, offset: 0, data: writeDataPayload)
        #expect(Int(lastOff) == writeDataPayload.count)
        try await classicClient.setForkParams(dfWrite, length: Int64(truncatedLen), resourceFork: false)
        try await classicClient.flushFork(dfWrite)
        try await classicClient.closeFork(dfWrite)

        let writeRsrcPayload = Data([0x01, 0x02, 0x03, 0x04, 0xCA, 0xFE, 0xBA, 0xBE, 0x53, 0x54, 0x59, 0x4C])
        let rfWrite = try await classicClient.openFork(
            volumeID: volID, directoryID: docsDirID, path: "ReadMe", resourceFork: true, accessMode: .readWrite
        )
        _ = try await classicClient.write(forkRefNum: rfWrite, offset: 0, data: writeRsrcPayload)
        try await classicClient.flushFork(rfWrite)
        try await classicClient.closeFork(rfWrite)

        // FPSetFileDirParms + FPGetFileDirParms (32-byte FinderInfo preservation)
        let customFinderInfo = makeTestFinderInfo(type: "APPL", creator: "MWRT", flags: 0x0120, locationY: 64, locationX: 128)
        try await classicClient.setFileDirParams(
            volumeID: volID,
            directoryID: docsDirID,
            path: "ReadMe",
            finderInfo: customFinderInfo
        )
        let readBackParms = try await classicClient.getFileDirParams(volumeID: volID, directoryID: docsDirID, path: "ReadMe")
        #expect(readBackParms.dataForkLength == Int64(truncatedLen))
        #expect(readBackParms.resourceForkLength == Int64(writeRsrcPayload.count))
        #expect(readBackParms.finderInfo?.data == customFinderInfo.data)

        // FPRename inside Classic Docs
        try await classicClient.rename(volumeID: volID, directoryID: docsDirID, oldPath: "ReadMe", newName: "ReadMe Final")
        let docsAfterRename = try await classicClient.enumerate(volumeID: volID, directoryID: docsDirID)
        #expect(docsAfterRename.map(\.name) == ["ReadMe Final"])

        // FPMoveAndRename into Archive directory
        try await classicClient.moveAndRename(
            volumeID: volID,
            sourceDirectoryID: docsDirID,
            destDirectoryID: archiveDirID,
            sourcePath: "ReadMe Final",
            newName: "Moved ReadMe"
        )
        let docsAfterMove = try await classicClient.enumerate(volumeID: volID, directoryID: docsDirID)
        #expect(docsAfterMove.isEmpty)
        let archiveItems = try await classicClient.enumerate(volumeID: volID, directoryID: archiveDirID)
        #expect(archiveItems.map(\.name) == ["Moved ReadMe"])

        // Verify data fork, resource fork, and FinderInfo survived rename + move intact!
        let movedParms = try await classicClient.getFileDirParams(volumeID: volID, directoryID: archiveDirID, path: "Moved ReadMe")
        #expect(movedParms.finderInfo?.data == customFinderInfo.data)
        #expect(movedParms.dataForkLength == Int64(truncatedLen))
        #expect(movedParms.resourceForkLength == Int64(writeRsrcPayload.count))

        let verifyDF = try await classicClient.openFork(
            volumeID: volID, directoryID: archiveDirID, path: "Moved ReadMe", resourceFork: false, accessMode: .readOnly
        )
        let verifyDFBytes = try await classicClient.read(forkRefNum: verifyDF, offset: 0, length: 4096)
        #expect(verifyDFBytes == writeDataPayload.prefix(truncatedLen))
        try await classicClient.closeFork(verifyDF)

        let verifyRF = try await classicClient.openFork(
            volumeID: volID, directoryID: archiveDirID, path: "Moved ReadMe", resourceFork: true, accessMode: .readOnly
        )
        let verifyRFBytes = try await classicClient.read(forkRefNum: verifyRF, offset: 0, length: 4096)
        #expect(verifyRFBytes == writeRsrcPayload)
        try await classicClient.closeFork(verifyRF)

        // Direct upstream check: confirm upstream TCP/DSI server holds the exact same dual forks & FinderInfo!
        let verifyUpstream = AFPClient(host: "127.0.0.1", port: upstreamPort)
        try await verifyUpstream.connect()
        try await verifyUpstream.login(username: "snow", password: "leopard106")
        let upVol = try await verifyUpstream.openVolume(name: "SnowLeopardHD")
        let upArchiveParms = try await verifyUpstream.getFileDirParams(volumeID: upVol, directoryID: 2, path: "Archive")
        let upMovedParms = try await verifyUpstream.getFileDirParams(
            volumeID: upVol,
            directoryID: upArchiveParms.nodeID,
            path: "Moved ReadMe"
        )
        #expect(upMovedParms.finderInfo?.data == customFinderInfo.data)
        #expect(upMovedParms.dataForkLength == Int64(truncatedLen))
        #expect(upMovedParms.resourceForkLength == Int64(writeRsrcPayload.count))
        await verifyUpstream.disconnect()

        // FPFlush + FPDelete (file then empty directories)
        try await classicClient.flushVolume(volID)
        try await classicClient.delete(volumeID: volID, directoryID: archiveDirID, path: "Moved ReadMe")
        try await classicClient.delete(volumeID: volID, directoryID: 2, path: "Archive")
        try await classicClient.delete(volumeID: volID, directoryID: 2, path: "Classic Docs")

        let rootFinal = try await classicClient.enumerate(volumeID: volID, directoryID: 2)
        #expect(rootFinal.map(\.name) == [utf8FileName])

        await classicClient.disconnect()
        await downstreamServer.stop()
        downstreamTask.cancel()
        await upstreamServer.stop()
        upstreamTask.cancel()
    }

    // MARK: - 3. Read-Only Proxy Enforcement

    @Test("RemoteAFPProxyVolume with isReadOnly enforces kFPVolLocked (-5031) over ASP while allowing full dual-fork reads")
    func readOnlyEnforcement() async throws {
        let upstreamRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: upstreamRoot) }

        let upstreamVol = LocalFilesystemVolume(name: "WritableUpstream", volumeID: 1, rootPath: upstreamRoot, readOnly: false)
        let upstreamConfig = AFPServerConfig.build(
            serverName: "Upstream TCP",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            enableBonjour: false,
            enableSLP: false,
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let upstreamServer = try await AFPServerCore(config: upstreamConfig, volumes: [upstreamVol])
        let upstreamTask = Task { try? await upstreamServer.start() }
        await upstreamServer.waitUntilListening()
        let upstreamPort = try #require(await upstreamServer.boundTCPPort)

        // Seed one file directly on upstream
        try Data("Read-only check payload".utf8).write(to: upstreamRoot.appendingPathComponent("Notice.txt"))

        let bus = LToUDPPacketBus()
        let roProxyConfig = RemoteAFPProxyConfig(
            host: "127.0.0.1",
            port: upstreamPort,
            remoteVolume: "WritableUpstream",
            displayName: "Locked Bridge",
            isGuest: true,
            isReadOnly: true
        )
        let roProxyVol = RemoteAFPProxyVolume(config: roProxyConfig, volumeID: 1)

        let downstreamConfig = AFPServerConfig(
            serverName: "RO Bridge",
            interface: "ltoudp",
            localNode: 161,
            network: 0,
            enableAppleTalk: true,
            enableTCP: false,
            enableBonjour: false,
            enableSLP: false,
            supportedVersions: ["AFPVersion 2.1"],
            supportedUAMs: ["No User Authent"],
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let downstreamServer = try await AFPServerCore(
            config: downstreamConfig,
            volumes: [roProxyVol],
            ioFactory: {
                LToUDPService(
                    isServerNode: true,
                    preferredNode: 161,
                    senderID: 0xAA41_0161,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        )
        let downstreamTask = Task { try? await downstreamServer.start() }
        await downstreamServer.waitUntilListening()

        let client = AFPClient(transport: AppleTalkTransport(
            interface: "ltoudp",
            serverSLS: AppleTalkAddress(network: 0, node: 161, socket: 250),
            sourceSocket: 245,
            localNode: 26,
            ioFactory: {
                LToUDPService(
                    preferredNode: 26,
                    senderID: 0xAA41_0026,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        ))

        defer {
            Task {
                await client.disconnect()
                await downstreamServer.stop()
                downstreamTask.cancel()
                await upstreamServer.stop()
                upstreamTask.cancel()
            }
        }

        try await client.connect()
        try await client.loginGuest()
        let volID = try await client.openVolume(name: "Locked Bridge")

        let parms = try await client.getVolumeParams(volID)
        #expect(parms.attributes.contains(.readOnly))

        // Reads succeed
        let fork = try await client.openFork(volumeID: volID, directoryID: 2, path: "Notice.txt", accessMode: .readOnly)
        let bytes = try await client.read(forkRefNum: fork, offset: 0, length: 1024)
        #expect(bytes == Data("Read-only check payload".utf8))
        try await client.closeFork(fork)

        // All mutating commands fail with kFPVolLocked (-5031)
        do {
            try await client.createFile(volumeID: volID, directoryID: 2, name: "Blocked.txt")
            Issue.record("Expected createFile on read-only proxy volume to fail with kFPVolLocked")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPResultCode.volLocked.rawValue)
        }

        do {
            _ = try await client.createDirectory(volumeID: volID, directoryID: 2, name: "BlockedDir")
            Issue.record("Expected createDirectory on read-only proxy volume to fail with kFPVolLocked")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPResultCode.volLocked.rawValue)
        }

        do {
            try await client.delete(volumeID: volID, directoryID: 2, path: "Notice.txt")
            Issue.record("Expected delete on read-only proxy volume to fail with kFPVolLocked")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPResultCode.volLocked.rawValue)
        }

        do {
            try await client.rename(volumeID: volID, directoryID: 2, oldPath: "Notice.txt", newName: "Other.txt")
            Issue.record("Expected rename on read-only proxy volume to fail with kFPVolLocked")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPResultCode.volLocked.rawValue)
        }

        do {
            _ = try await client.openFork(volumeID: volID, directoryID: 2, path: "Notice.txt", accessMode: .readWrite)
            Issue.record("Expected readWrite openFork on read-only proxy volume to fail with kFPVolLocked")
        } catch AFPError.afpError(let code, _) {
            #expect(code == AFPResultCode.volLocked.rawValue)
        }

        await client.disconnect()
        await downstreamServer.stop()
        downstreamTask.cancel()
        await upstreamServer.stop()
        upstreamTask.cancel()
    }

    // MARK: - 4. Transparent Upstream TCP/DSI Reconnect Recovery

    @Test("RemoteAFPProxyVolume transparently reconnects when upstream TCP/DSI server drops and restarts")
    func upstreamTCPReconnectRecovery() async throws {
        let upstreamRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: upstreamRoot) }

        try Data("Before restart".utf8).write(to: upstreamRoot.appendingPathComponent("Persist.txt"))

        func startUpstream(port: UInt16) async throws -> (AFPServerCore, Task<Void, Never>, UInt16) {
            let vol = LocalFilesystemVolume(name: "ReconnectVol", volumeID: 1, rootPath: upstreamRoot, readOnly: false)
            let cfg = AFPServerConfig.build(
                serverName: "Upstream Reconnect",
                enableAppleTalk: false,
                enableTCP: true,
                tcpHost: "127.0.0.1",
                tcpPort: port,
                enableBonjour: false,
                enableSLP: false,
                allowGuest: true,
                volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
            )
            let srv = try await AFPServerCore(config: cfg, volumes: [vol])
            let task = Task<Void, Never> {
                _ = try? await srv.start()
            }
            await srv.waitUntilListening()
            let bound = try #require(await srv.boundTCPPort)
            return (srv, task, bound)
        }

        // Start upstream server #1 on an ephemeral port
        let (upstream1, task1, boundPort) = try await startUpstream(port: 0)

        let bus = LToUDPPacketBus()
        let proxyVol = RemoteAFPProxyVolume(
            config: RemoteAFPProxyConfig(
                host: "127.0.0.1",
                port: boundPort,
                remoteVolume: "ReconnectVol",
                displayName: "Resilient Share",
                isGuest: true
            ),
            volumeID: 1
        )
        let downstreamCfg = AFPServerConfig(
            serverName: "Resilient Bridge",
            interface: "ltoudp",
            localNode: 162,
            network: 0,
            enableAppleTalk: true,
            enableTCP: false,
            enableBonjour: false,
            enableSLP: false,
            supportedVersions: ["AFPVersion 2.1"],
            supportedUAMs: ["No User Authent"],
            allowGuest: true,
            volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
        )
        let downstreamServer = try await AFPServerCore(
            config: downstreamCfg,
            volumes: [proxyVol],
            ioFactory: {
                LToUDPService(
                    isServerNode: true,
                    preferredNode: 162,
                    senderID: 0xAA42_0162,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        )
        let downstreamTask = Task { try? await downstreamServer.start() }
        await downstreamServer.waitUntilListening()

        let client = AFPClient(transport: AppleTalkTransport(
            interface: "ltoudp",
            serverSLS: AppleTalkAddress(network: 0, node: 162, socket: 250),
            sourceSocket: 246,
            localNode: 27,
            ioFactory: {
                LToUDPService(
                    preferredNode: 27,
                    senderID: 0xAA42_0027,
                    probeCount: 2,
                    probeInterval: .milliseconds(5),
                    bus: bus
                )
            }
        ))

        try await client.connect()
        try await client.loginGuest()
        let volID = try await client.openVolume(name: "Resilient Share")

        // Create a subdirectory before the disconnect to also verify subdir path re-resolution!
        let subDirID = try await client.createDirectory(volumeID: volID, directoryID: 2, name: "SubFolder")
        try await client.createFile(volumeID: volID, directoryID: subDirID, name: "Inside.txt")

        // Verify initial read before disconnect
        let beforeItems = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(beforeItems.map(\.name).contains("Persist.txt"))

        // Drop the upstream TCP/DSI server completely and restart a fresh server on the same port!
        await upstream1.stop()
        task1.cancel()
        try await Task.sleep(for: .milliseconds(100))

        let (upstream2, task2, _) = try await startUpstream(port: boundPort)
        defer {
            Task {
                await client.disconnect()
                await downstreamServer.stop()
                downstreamTask.cancel()
                await upstream2.stop()
                task2.cancel()
            }
        }

        // Downstream ASP client stays connected on the SAME volume handle and continues working seamlessly!
        let afterItems = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(afterItems.map(\.name).contains("Persist.txt"))

        // Subdirectory access also recovers cleanly across the upstream server restart
        let subItems = try await client.enumerate(volumeID: volID, directoryID: subDirID)
        #expect(subItems.map(\.name) == ["Inside.txt"])

        // Writes also succeed after transparent reconnect
        try await client.createFile(volumeID: volID, directoryID: 2, name: "AfterReconnect.txt")
        let finalItems = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(finalItems.map(\.name).contains("AfterReconnect.txt"))

        await client.disconnect()
        await downstreamServer.stop()
        downstreamTask.cancel()
        await upstream2.stop()
        task2.cancel()
    }

    @Test("A server that numbers its folders anew can't make a client change the wrong folder", arguments: [nil, 20, 45])
    func folderIDsAfterRenumbering(limit: Int?) async throws {
        let first = try makeTempDir(), second = try makeTempDir()
        defer { for root in [first, second] { try? FileManager.default.removeItem(at: root) } }
        let before = ["Mine"], after = (0..<30).map { "Other \($0)" } + ["Mine"]
        for name in before { try FileManager.default.createDirectory(at: first.appendingPathComponent(name), withIntermediateDirectories: true) }
        for name in after { try FileManager.default.createDirectory(at: second.appendingPathComponent(name), withIntermediateDirectories: true) }

        for number in 0..<30 { try Data().write(to: second.appendingPathComponent("File \(number)")) }

        func start(_ root: URL, port: UInt16) async throws -> (server: AFPServerCore, task: Task<Void, Never>, port: UInt16) {
            let server = try await AFPServerCore(
                config: AFPServerConfig.build(
                    serverName: "Renumbering", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: port,
                    enableBonjour: false, enableSLP: false, allowGuest: true,
                    volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
                ),
                volumes: [LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root, readOnly: false)]
            )
            let task = Task<Void, Never> { _ = try? await server.start() }
            await server.waitUntilListening()
            return (server, task, try #require(await server.boundTCPPort))
        }

        let old = try await start(first, port: 0)
        let proxy = RemoteAFPProxyVolume(
            config: RemoteAFPProxyConfig(host: "127.0.0.1", port: old.port, remoteVolume: "Share", displayName: "Share", isGuest: true),
            volumeID: 1, directoryLimit: limit.map { AFPTreeLimit(items: $0) } ?? AFPTreeLimit()
        )
        let mine = try #require(try await proxy.enumerate(directoryID: 2, path: "").first { $0.name == "Mine" }).nodeID
        // Every ID the new server can give out is known to the client already, for this folder or a new one.
        var known: [UInt32: String] = [mine: "Mine"]
        for number in 0..<40 { known[try await proxy.createDirectory(directoryID: mine, name: "Inner \(number)")] = "Inner \(number)" }
        await old.server.stop()
        old.task.cancel()

        let new = try await start(second, port: old.port)
        let items = try await proxy.enumerate(directoryID: 2, path: "")
        #expect(items.count == 61)
        #expect(Set(items.map(\.nodeID)).count == items.count)
        for item in items where item.isDirectory { #expect(known[item.nodeID] == nil || known[item.nodeID] == item.name) }
        if limit != nil {
            // The table was full in between. An ID from before then is refused, never passed on to the new server.
            for id in known.keys {
                do { try await proxy.createFile(directoryID: id, name: "Stray") } catch {
                    #expect((error as? AFPVolumeError)?.resultCode == AFPResultCode.dirNotFound.rawValue
                        || (error as? AFPVolumeError)?.resultCode == AFPResultCode.objectNotFound.rawValue, "\(error)")
                }
            }
            for name in after where name != "Mine" {
                #expect(!FileManager.default.fileExists(atPath: second.appendingPathComponent("\(name)/Stray").path), "\(name)")
            }
            let last = try #require(try await proxy.enumerate(directoryID: 2, path: "").last { $0.isDirectory })
            try await proxy.createFile(directoryID: last.nodeID, name: "Note")
            #expect(FileManager.default.fileExists(atPath: second.appendingPathComponent("\(last.name)/Note").path))
            await proxy.disconnect()
            await new.server.stop()
            new.task.cancel()
            return
        }
        #expect(items.first { $0.name == "Mine" }?.nodeID == mine)
        try await proxy.createFile(directoryID: mine, name: "Letter")
        #expect(FileManager.default.fileExists(atPath: second.appendingPathComponent("Mine/Letter").path))
        let other = try #require(items.first { $0.name == "Other 3" })
        try await proxy.createFile(directoryID: other.nodeID, name: "Note")
        #expect(FileManager.default.fileExists(atPath: second.appendingPathComponent("Other 3/Note").path))

        await proxy.disconnect()
        await new.server.stop()
        new.task.cancel()
    }

    @Test("An Apple II can set the ProDOS type of a file, and no other than its own of a folder")
    func proDOSInfo() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("Game"))
        let server = try await AFPServerCore(
            config: AFPServerConfig.build(
                serverName: "Upstream", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, enableSLP: false, allowGuest: true,
                volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
            ),
            volumes: [LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: root, readOnly: false)]
        )
        let task = Task<Void, Never> { _ = try? await server.start() }
        await server.waitUntilListening()
        let proxy = RemoteAFPProxyVolume(
            config: RemoteAFPProxyConfig(
                host: "127.0.0.1", port: try #require(await server.boundTCPPort), remoteVolume: "Vol", displayName: "Proxy", isGuest: true),
            volumeID: 1
        )
        // $06 is a binary file, here with auxiliary type $DB03 (low byte first).
        var params = SettableFileDirParams()
        params.bitmap = SettableFileDirParams.proDOSInfoBit
        params.proDOSInfo = Data([0x06, 0, 0x03, 0xDB, 0, 0])
        try await proxy.setFileDirParams(directoryID: 2, path: "Game", params: params)
        let game = try await proxy.getFileDirParams(directoryID: 2, path: "Game")
        // Inside AppleTalk p. 13-19: 'p', the type and the auxiliary type, high byte first.
        #expect(Data(game.finderInfo.prefix(8)) == Data([0x70, 0x06, 0xDB, 0x03]) + Data("pdos".utf8))
        #expect(AFPSessionHandler.proDOSInfo6(for: game) == params.proDOSInfo)
        // Applications and files of no known type keep their auxiliary type too.
        for type: UInt8 in [0xB3, 0xFF, 0x00] {
            for aux: [UInt8] in [[0x03, 0xDB], [0, 0]] {
                var info = SettableFileDirParams()
                info.bitmap = SettableFileDirParams.proDOSInfoBit
                info.proDOSInfo = Data([type, 0] + aux + [0, 0])
                try await proxy.setFileDirParams(directoryID: 2, path: "Game", params: info)
                let read = try await proxy.getFileDirParams(directoryID: 2, path: "Game")
                #expect(AFPSessionHandler.proDOSInfo6(for: read) == info.proDOSInfo)
            }
        }

        await #expect(throws: AFPVolumeError.self) { try await proxy.setFileDirParams(directoryID: 2, path: "Folder", params: params) }
        params.proDOSInfo = Data([0x0F, 0, 0, 2, 0, 0])
        try await proxy.setFileDirParams(directoryID: 2, path: "Folder", params: params)

        await proxy.disconnect()
        await server.stop()
        task.cancel()
    }

    // MARK: - 5. File Identity after a Reconnect

    @Test("Only a file with the same ID and creation date passes for the one that was open")
    func fileIdentity() {
        let date = Date(timeIntervalSince1970: 1_000_000_000)
        let file = RemoteFileIdentity(nodeID: 20, creationDate: date)
        #expect(file.matches(RemoteFileIdentity(nodeID: 20, creationDate: date)))
        #expect(!file.matches(RemoteFileIdentity(nodeID: 20, creationDate: date.addingTimeInterval(1))))
        #expect(!file.matches(RemoteFileIdentity(nodeID: 21, creationDate: date)))
        let undated = RemoteFileIdentity(nodeID: 20, creationDate: nil)
        #expect(!undated.matches(undated))
    }

    @Test("An open fork goes on after the connection drops, unless its file was replaced meanwhile", arguments: [false, true])
    func openForkAfterReconnect(replaced: Bool) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Open.txt")
        try Data("original".utf8).write(to: file)
        // The same volume behind both servers keeps its IDs, also for a replaced file.
        let volume = LocalFilesystemVolume(name: "Vol", volumeID: 1, rootPath: root, readOnly: false)

        func start(port: UInt16) async throws -> (server: AFPServerCore, task: Task<Void, Never>, port: UInt16) {
            let server = try await AFPServerCore(
                config: AFPServerConfig.build(
                    serverName: "Upstream", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: port,
                    enableBonjour: false, enableSLP: false, allowGuest: true,
                    volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
                ),
                volumes: [volume]
            )
            let task = Task<Void, Never> { _ = try? await server.start() }
            await server.waitUntilListening()
            return (server, task, try #require(await server.boundTCPPort))
        }

        let first = try await start(port: 0)
        let proxy = RemoteAFPProxyVolume(
            config: RemoteAFPProxyConfig(host: "127.0.0.1", port: first.port, remoteVolume: "Vol", displayName: "Proxy", isGuest: true),
            volumeID: 1
        )
        let fork = try await proxy.openFork(directoryID: 2, path: "Open.txt", resourceFork: false, accessMode: 0x0003)
        _ = try await fork.write(offset: 0, data: Data("ORIG".utf8))
        // The Finder sets the dates of a copy while it is open.
        var dates = SettableFileDirParams()
        dates.bitmap = SettableFileDirParams.creationDateBit
        dates.creationDate = UInt32(bitPattern: -130_000_000)
        if !replaced { try await proxy.setFileDirParams(directoryID: 2, path: "Open.txt", params: dates) }

        await first.server.stop()
        first.task.cancel()
        if replaced {
            // Creation dates have a resolution of one second in AFP.
            try await Task.sleep(for: .milliseconds(1100))
            try FileManager.default.removeItem(at: file)
            try Data("another file".utf8).write(to: file)
        }
        let second = try await start(port: first.port)
        if replaced {
            // Dates set on the new file do not make it the one that the fork was opened on.
            try await proxy.setFileDirParams(directoryID: 2, path: "Open.txt", params: dates)
        }

        if replaced {
            await #expect(throws: AFPVolumeError.self) { _ = try await fork.write(offset: 0, data: Data("LOST".utf8)) }
            #expect(try Data(contentsOf: file) == Data("another file".utf8))
        } else {
            _ = try await fork.write(offset: 4, data: Data("INAL".utf8))
            #expect(try Data(contentsOf: file) == Data("ORIGINAL".utf8))
        }
        try await fork.close(reason: .cleanup)
        await proxy.disconnect()
        await second.server.stop()
        second.task.cancel()
    }
}

#endif // !os(WASI)
