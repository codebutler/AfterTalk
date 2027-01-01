// Phase2TunnelAndTransferTests.swift
// AfterTalkDaemonTests
//
// Tests for Phase 2:
// - Plane 2 `BinaryTunnelFrame` encode/decode & flow-control credit windowing
// - Concurrent multiplexed channels over `BinaryTunnelMultiplexer`
// - Streaming bidirectional `ChunkedFileTransfer` upload & download with SHA-256 verification
//   and `allowedBrowseRoots` sandboxing (including multi-window >256 KiB payload exercising credit grants!)

#if !os(WASI)

import Foundation
import Testing
import Crypto
import AppleTalkP2P
@testable import AfterTalkDaemon

@Suite("Phase 2 Binary Tunnel Mux & Chunked File Transfer Tests")
struct Phase2TunnelAndTransferTests {

    @Test("BinaryTunnelFrame round-trips [0x02][u32 BE channelID][u8 opcode][payload]")
    func binaryTunnelFrameRoundTrip() throws {
        let payload = Data([0x01, 0x02, 0xAA, 0xBB, 0xCC])
        let frame = BinaryTunnelFrame(channelID: 0x0001_0203, opcode: .data, payload: payload)
        let wire = frame.encode()
        #expect(wire.count == 6 + payload.count)
        #expect(wire[0] == 0x02)
        #expect(wire[1] == 0x00 && wire[2] == 0x01 && wire[3] == 0x02 && wire[4] == 0x03)
        #expect(wire[5] == BinaryTunnelOpcode.data.rawValue)

        let decoded = try BinaryTunnelFrame.decode(wire)
        #expect(decoded == frame)

        let creditPayload = BinaryTunnelFrame.encodeCredit(131_072)
        #expect(BinaryTunnelFrame.decodeCredit(creditPayload) == 131_072)
    }

    @Test("Data sent while a channel is being accepted arrives after the acknowledgement", .timeLimit(.minutes(1)))
    func earlyDataIsNotLost() async throws {
        let (toServer, serverIn) = AsyncStream.makeStream(of: Data.self)
        let (toClient, clientIn) = AsyncStream.makeStream(of: Data.self)
        let server = BinaryTunnelMultiplexer(
            isClient: false,
            sendRawFrame: { clientIn.yield($0) },
            onOpenChannel: { channel, _ in
                try? await channel.send(Data("first".utf8))
                try? await channel.sendEOF()
                return BinaryTunnelOpenAck(ok: true)
            }
        )
        let client = BinaryTunnelMultiplexer(isClient: true, sendRawFrame: { serverIn.yield($0) })
        let pumps = [
            Task { for await frame in toServer { await server.handleIncomingFrame(frame) } },
            Task { for await frame in toClient { await client.handleIncomingFrame(frame) } },
        ]
        defer { pumps.forEach { $0.cancel() } }

        let (channel, _) = try await client.openChannel(kind: .fileDownload)
        var received = Data()
        for await chunk in channel.incoming { received.append(chunk) }
        #expect(received == Data("first".utf8))
        #expect(await channel.receivedEOF())
    }

    @Test("Bidirectional ChunkedFileTransfer streams >384 KiB across flow-control credit windows with SHA-256 match")
    func chunkedFileTransferUploadAndDownload() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-p2-xfer-\(UUID().uuidString)", isDirectory: true)
        let remoteRoot = dir.appendingPathComponent("remote_shares", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create a 400 KiB deterministic test file (> 256 KiB default window to prove flow-control credits work!)
        var sourceBytes = Data(capacity: 400 * 1024)
        for i in 0..<(400 * 1024) {
            sourceBytes.append(UInt8((i * 31 + 7) & 0xFF))
        }
        let expectedSHA = SHA256.hash(data: sourceBytes).map { String(format: "%02x", $0) }.joined()
        let localSource = dir.appendingPathComponent("MacOS9.dsk")
        let localDownloaded = dir.appendingPathComponent("MacOS9-downloaded.dsk")
        try sourceBytes.write(to: localSource)

        var cfg = DaemonConfig(hostName: "Transfer Pi")
        cfg.remoteManagement.allowedBrowseRoots = [remoteRoot.path]
        let daemonID = try NodeIdentity()
        let clientID = try NodeIdentity()
        let supervisor = DaemonSupervisor(config: cfg)
        let dispatcher = RemoteAdminDispatcher(supervisor: supervisor, daemonIdentity: daemonID, config: cfg)

        // Pre-authorize clientID
        let (_, pending, _) = try AdminPairingAuthority.generateInvite(daemonIdentity: daemonID, hostName: "Transfer Pi", role: .admin)
        var mutableCfg = cfg
        mutableCfg.remoteManagement.pendingInvites.append(pending)
        let server = LocalAdminControlServer(dispatcher: dispatcher, daemonIdentity: daemonID, bindHost: "127.0.0.1", port: 0)
        let port = try await server.start()

        // Pair via dispatcher invite
        let invite = try await dispatcher.createInvite(role: .admin, label: "Test")
        let parsedKey = try AdminPairingKey.parse(invite.adminKey)
        let (client, _) = try await LocalAdminControlClientConnector.connectAndPair(
            host: "127.0.0.1",
            port: port,
            clientIdentity: clientID,
            clientLabel: "Test",
            pairingKey: parsedKey
        )
        let mux = await client.makeBinaryTunnelMultiplexer()

        // 1. Upload 400 KiB local file -> remote daemon host
        let remoteFilePath = remoteRoot.appendingPathComponent("MacOS9.dsk").path
        let uploadSummary = try await ChunkedFileTransfer.uploadFile(
            localURL: localSource,
            toRemotePath: remoteFilePath,
            via: mux
        )
        #expect(uploadSummary.bytesTransferred == UInt64(sourceBytes.count))
        #expect(uploadSummary.sha256Hex == expectedSHA)

        // 2. Download 400 KiB remote file -> local file and verify SHA-256. A link keeps leading to its file.
        let linkedFile = localDownloaded.appendingPathExtension("linked")
        try Data("old".utf8).write(to: linkedFile)
        try FileManager.default.createSymbolicLink(at: localDownloaded, withDestinationURL: linkedFile)
        let downloadSummary = try await ChunkedFileTransfer.downloadFile(
            fromRemotePath: remoteFilePath,
            toLocalURL: localDownloaded,
            via: mux
        )
        #expect(downloadSummary.bytesTransferred == UInt64(sourceBytes.count))
        #expect(downloadSummary.sha256Hex == expectedSHA)
        #expect(try Data(contentsOf: localDownloaded) == sourceBytes)
        #expect(try Data(contentsOf: linkedFile) == sourceBytes)

        // 3. Sandbox check: upload outside allowedBrowseRoots MUST fail
        await #expect(throws: (any Error).self) {
            _ = try await ChunkedFileTransfer.uploadFile(
                localURL: localSource,
                toRemotePath: "/tmp/escape-\(UUID().uuidString).bin",
                via: mux
            )
        }

        await mux.closeAll()
        await client.close()
        await server.stop()
        await supervisor.shutdown()
    }
}

#endif
