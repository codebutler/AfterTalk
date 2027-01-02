// AFPServerMessageSessionTests.swift
// AFPSessionTests
//
// End-to-end integration tests for AFPSession login greetings, live server
// broadcasts, and shutdown warnings across both TCP/DSI and AppleTalk/ASP.

import Foundation
import Testing
import TestSupport
@testable import AFPServer
import AFPProtocol
import AFPSession
import AppleTalkCore
import Shared

@Suite("AFPSession Server Messages Integration Tests")
struct AFPServerMessageSessionTests {

    /// Runs `body` with a guest session on the folder `root`, shared by a server on this computer.
    private func withShare(
        of root: URL, over wrap: (any AFPTransport) -> any AFPTransport = { $0 }, _ body: (AFPSession) async throws -> Void
    ) async throws {
        let server = try await AFPServerCore(
            config: AFPServerConfig(
                serverName: "Replace", enableAppleTalk: false, enableTCP: true, tcpHost: "127.0.0.1", tcpPort: 0,
                enableBonjour: false, enableSLP: false, allowGuest: true,
                volumeAccess: [1: AFPVolumeAccess(guestReadOnly: false)]
            ),
            volumes: [LocalFilesystemVolume(name: "Share", volumeID: 1, rootPath: root, readOnly: false)]
        )
        let running = Task { try? await server.start() }
        #expect(await server.waitUntilListening())
        let port = try #require(await server.boundTCPPort)
        let session = AFPSession(
            config: AFPSessionConfig(transport: .tcp(host: "127.0.0.1", port: port)),
            transport: wrap(DSITransport(host: "127.0.0.1", port: port))
        )
        try await session.connect()
        try await session.loginGuest()
        try await session.openVolume("Share")
        var failure: (any Error)?
        do { try await body(session) } catch { failure = error }
        await session.disconnect()
        await server.stop()
        await running.value
        if let failure { throw failure }
    }

    @Test("Disconnecting from a server that has stopped answering takes seconds, also during an upload", .timeLimit(.minutes(2)))
    func disconnectWhileServerHangs() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        var stalling: StallingTransport?
        try await withShare(of: root, over: { stalling = StallingTransport($0); return stalling! }) { session in
            let transport = try #require(stalling)
            await transport.stall()
            let upload = Task { try await session.upload(Data(count: 100_000), to: "New") }
            while await transport.waitingRequests == 0 { try await Task.sleep(for: .milliseconds(5)) }
            let start = ContinuousClock.now
            await session.disconnect()
            #expect(ContinuousClock.now - start < .seconds(20))
            await #expect(throws: (any Error).self) { try await upload.value }
        }
    }

    @Test("Replacing a file keeps a slash in its name, and works in a folder that is not the current one", .timeLimit(.minutes(1)))
    func replaceFile() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("old".utf8).write(to: folder.appendingPathComponent("May:June"))
        try await withShare(of: root) { session in
            let (directoryID, name) = try await session.locate(AFPPath("/Folder/May:June"))
            #expect(name == "May/June")
            try await session.replaceFile(name, in: directoryID) {
                try await session.upload(Data("new".utf8), to: $0, in: directoryID)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") } == ["May:June"])
            #expect(try Data(contentsOf: folder.appendingPathComponent("May:June")) == Data("new".utf8))
        }
    }

    /// Cancels the task that reports progress.
    private struct CancelAtFirstProgress: ProgressHandler {
        func update(bytesTransferred: Int64, totalBytes: Int64?) { withUnsafeCurrentTask { unsafe $0?.cancel() } }
        func complete() {}
        func failed(_ error: any Error) {}
    }

    @Test("A cancelled upload leaves nothing behind, and keeps the file it was to replace", .timeLimit(.minutes(1)))
    func cancelledUpload() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("old".utf8).write(to: root.appendingPathComponent("Report"))
        try await withShare(of: root) { session in
            let data = Data(repeating: 65, count: 3_000_000)
            let replacing = Task {
                try await session.replaceFile("Report") { try await session.upload(data, to: $0, progress: CancelAtFirstProgress()) }
            }
            await #expect(throws: CancellationError.self) { try await replacing.value }
            let creating = Task { try await session.upload(data, to: "New", progress: CancelAtFirstProgress()) }
            await #expect(throws: CancellationError.self) { try await creating.value }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") } == ["Report"])
        #expect(try Data(contentsOf: root.appendingPathComponent("Report")) == Data("old".utf8))
    }

    @Test("A replacement cancelled at any of its steps leaves the old or the new file under the name, and no other", .timeLimit(.minutes(1)))
    func cancelledReplacement() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        try await withShare(of: root) { session in
            for step in 0..<40 {
                try Data("old".utf8).write(to: root.appendingPathComponent("Report"))
                let replacing = Task {
                    try await session.replaceFile("Report") { try await session.upload(Data("new".utf8), to: $0) }
                }
                try await Task.sleep(for: .microseconds(step * 250))
                replacing.cancel()
                let isDone = (try? await replacing.value) != nil
                let names = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }
                #expect(names == ["Report"], "step \(step)")
                let text = try String(contentsOf: root.appendingPathComponent("Report"), encoding: .utf8)
                #expect(isDone ? text == "new" : text == "old", "step \(step)")
            }
        }
    }

    @Test("TCP/DSI: AFPSession fetches login greeting, live server message, and shutdown warning", .timeLimit(.minutes(1)))
    func dsiLoginGreetingLiveBroadcastAndShutdown() async throws {
        let volume = MemoryVolume(name: "Macintosh HD", volumeID: 1, files: ["ReadMe.txt": Data("hi".utf8)])
        let config = AFPServerConfig(
            serverName: "Quadra 800 DSI",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            advertisedTCPAddresses: ["127.0.0.1"],
            enableBonjour: false,
            supportedVersions: ["AFP2.2", "AFPVersion 2.1"],
            supportedUAMs: ["No User Authent"],
            allowGuest: true,
            loginMessage: "Welcome to Quadra 800!"
        )
        let server = try await AFPServerCore(config: config, volumes: [volume])
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        let port = try #require(await server.boundTCPPort)
        let transport = DSITransport(host: "127.0.0.1", port: port)
        let session = AFPSession(
            config: AFPSessionConfig(transport: .tcp(host: "127.0.0.1", port: port)),
            transport: transport
        )

        let events = await session.serverEvents()
        var iterator = events.makeAsyncIterator()

        try await session.connect()
        try await session.loginGuest()

        // 1. Login greeting fetched automatically
        let greeting = await iterator.next()
        #expect(greeting?.kind == AFPServerEventKind.loginMessage("Welcome to Quadra 800!"))

        // 2. Live server message delivered over DSIAttention -> auto-fetched via FPGetSrvrMsg
        let acked = await server.sendServerMessage("Maintenance in 10 minutes")
        #expect(acked == 1)

        let liveMsg = await iterator.next()
        #expect(liveMsg?.kind == AFPServerEventKind.serverMessage("Maintenance in 10 minutes"))

        // 3. Server shutdown grace warning with message (0xA003 = 3 min + message)
        let stopTask = Task {
            await server.stop(grace: .seconds(180), message: "Rebooting for updates")
        }
        let shutdownNotice = await iterator.next()
        #expect(shutdownNotice?.kind == AFPServerEventKind.shutdownWarning(
            minutes: 3,
            isUserDisconnect: false,
            message: "Rebooting for updates"
        ))
        let activeShutdown = await session.activeShutdown
        #expect(activeShutdown?.minutesRemaining == 3)
        #expect(activeShutdown?.message == "Rebooting for updates")

        // 4. History recorded cleanly on AFPSession
        let recorded = await session.serverMessages
        #expect(recorded.count == 3)
        #expect(recorded[0].kind == .loginMessage("Welcome to Quadra 800!"))
        #expect(recorded[1].kind == .serverMessage("Maintenance in 10 minutes"))
        #expect(recorded[2].kind == .shutdownWarning(
            minutes: 3,
            isUserDisconnect: false,
            message: "Rebooting for updates"
        ))

        await session.disconnect()
        await server.stop() // Cut grace immediately
        await stopTask.value
    }

    @Test("AppleTalk/ASP: AFPSession receives login greeting and live ASP Attention server message", .timeLimit(.minutes(1)))
    func appleTalkASPLoginGreetingAndLiveBroadcast() async throws {
        let lan = VirtualEthernet()
        let serverMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x10, 0x01]
        let clientMac: [UInt8] = [0x02, 0x00, 0x00, 0x00, 0x10, 0x02]

        let serverIO = LocalAppleTalkService(device: lan.attach(mac: serverMac), mac: serverMac)
        let serverAddress = try await AppleTalkAddressAcquirer.acquire(interface: "lan", io: serverIO)
        let volume = MemoryVolume(name: "Share", volumeID: 1, files: [:])
        let config = AFPServerConfig(
            serverName: "SE30 ASP",
            interface: "lan",
            localNode: serverAddress.node,
            network: serverAddress.network,
            enableAppleTalk: true,
            enableTCP: false,
            enableBonjour: false,
            supportedVersions: ["AFPVersion 2.1", "AFPVersion 2.0"],
            supportedUAMs: ["No User Authent"],
            allowGuest: true,
            loginMessage: "Hello over EtherTalk!"
        )
        let server = try await AFPServerCore(config: config, volumes: [volume], ioFactory: { serverIO })
        let serverTask = Task { try? await server.start() }
        await server.waitUntilListening()
        defer {
            Task {
                await server.stop()
                serverTask.cancel()
            }
        }

        // Discover server SLS via NBP lookup
        let clientIO = LocalAppleTalkService(device: lan.attach(mac: clientMac), mac: clientMac)
        let clientAddress = try await AppleTalkAddressAcquirer.acquire(interface: "lan", io: clientIO)
        try await clientIO.setLocalAddress(network: clientAddress.network, node: clientAddress.node)
        let lookup = NBPBuilder.lookupPacket(
            object: "=", type: "AFPServer", zone: "*", id: 9,
            address: AppleTalkAddress(network: clientAddress.network, node: clientAddress.node, socket: 0xFD)
        )
        var found: NBPTuple?
        for _ in 0..<5 where found == nil {
            try await clientIO.sendDDP(
                destination: AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                sourceSocket: 0xFD, protocolType: DDPConstants.protocolNBP, payload: lookup
            )
            let deadline = ContinuousClock.now + .seconds(1)
            while found == nil, let datagram = try await clientIO.readDDP(until: deadline) {
                guard datagram.protocolType == DDPConstants.protocolNBP else { continue }
                found = NBPParser.parseLookupReply(datagram.payload).first
            }
        }
        let tuple = try #require(found)

        let transport = AppleTalkTransport(
            interface: "lan",
            serverSLS: AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket),
            ioFactory: { clientIO }
        )
        let session = AFPSession(
            config: AFPSessionConfig(transport: .appleTalk(EtherTalkLink(interface: "lan"))),
            transport: transport
        )

        let events = await session.serverEvents()
        var iterator = events.makeAsyncIterator()

        try await session.connect()
        try await session.loginGuest()

        // 1. Login greeting fetched over ASP
        let greeting = await iterator.next()
        #expect(greeting?.kind == AFPServerEventKind.loginMessage("Hello over EtherTalk!"))

        // 2. Live ASP Attention (SPFunction = 8, code = 0x2000) -> auto-fetched via FPGetSrvrMsg
        let acked = await server.sendServerMessage("Lunch break reboot soon")
        #expect(acked == 1)

        let broadcast = await iterator.next()
        #expect(broadcast?.kind == AFPServerEventKind.serverMessage("Lunch break reboot soon"))

        await session.disconnect()
    }
}
