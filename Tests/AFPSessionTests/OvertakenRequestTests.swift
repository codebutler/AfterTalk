// OvertakenRequestTests.swift
// AFPSessionTests
//
// Something else happens while a request to the server is on its way.

#if !os(WASI)

import AFPServer
import ClassicMacFormats
import Foundation
import TestSupport
import Testing
@testable import AFPProtocol

/// Passes everything on to a server, and holds its answer to one command until the test lets it go.
private actor HoldingTransport: AFPTransport {
    private let volume: any AFPServerVolume
    private var server: DirectTransport
    private var heldCommand: AFPCommand?
    private var arrived: CheckedContinuation<Void, Never>?
    private var held: CheckedContinuation<Void, Never>?
    private(set) var isSessionOpen = false
    private(set) var openedSessions = 0

    init(volume: any AFPServerVolume) {
        self.volume = volume
        server = DirectTransport(volume: volume)
    }

    func connect() async throws {}
    func disconnect() async {
        isSessionOpen = false
        await server.disconnect()
    }
    func getServerStatus() async throws -> Data { try await server.getServerStatus() }
    func openSession() async throws {
        server = DirectTransport(volume: volume)
        isSessionOpen = true
        openedSessions += 1
    }
    func sendAFPCommand(_ command: Data) async throws -> Data {
        // What the server had at this moment.
        let reply = try await server.sendAFPCommand(command)
        if let heldCommand, command.first == heldCommand.rawValue {
            self.heldCommand = nil
            arrived?.resume()
            arrived = nil
            await withCheckedContinuation { held = $0 }
        }
        return reply
    }
    func sendAFPWrite(_ command: Data, writeData: Data) async throws -> Data {
        try await server.sendAFPWrite(command, writeData: writeData)
    }

    /// Runs `start`, and returns when the server has answered its `command`.
    func hold<T: Sendable>(_ command: AFPCommand, of start: @escaping @Sendable () async throws -> T) async -> Task<T, any Error> {
        heldCommand = command
        let task = Task { try await start() }
        await withCheckedContinuation { arrived = $0 }
        return task
    }

    func letGo() {
        held?.resume()
        held = nil
    }
}

@Suite("AFP: overtaken requests", .timeLimit(.minutes(1)))
struct OvertakenRequestTests {
    private func share() throws -> (URL, LocalFilesystemVolume) {
        let root = try makeTempDir()
        try Data("x".utf8).write(to: root.appendingPathComponent("Note"))
        return (root, LocalFilesystemVolume(name: "Disk", volumeID: 1, rootPath: root))
    }

    @Test("Disconnecting during a reconnect leaves no session open")
    func disconnectDuringReconnect() async throws {
        let (root, volume) = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = HoldingTransport(volume: volume)
        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()
        let reconnect = await transport.hold(.login) { try await client.reconnect(username: "", password: "", isGuest: true) }
        await client.disconnect()
        await transport.letGo()
        await #expect(throws: AFPError.self) { try await reconnect.value }
        #expect(await transport.openedSessions == 2)
        #expect(await !transport.isSessionOpen)
    }

    @Test("A ._ file that was read before a change is not kept after it")
    func changeDuringRead() async throws {
        let (root, volume) = try share()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = HoldingTransport(volume: volume)
        let client = AFPClient(transport: transport)
        try await client.connect()
        try await client.loginGuest()
        let volumeID = try await client.openVolume(name: "Disk")
        let helper = AppleDoubleHelper(client: client, cacheTTL: 60)
        @Sendable func read() async throws -> String? {
            let data = try await helper.readAppleDouble(volumeID: volumeID, directoryID: 2, filename: "Note")
            return data.flatMap { AppleDouble.parse($0)?.finderInfo }.map { FinderInfo(data: $0).fileType.stringValue }
        }
        func setType(_ type: ClassicMacFormats.FourCharCode) async throws {
            var info = FinderInfo()
            info.fileType = type
            try await client.setFileDirParams(volumeID: volumeID, directoryID: 2, path: "Note", finderInfo: info)
            await helper.invalidateCache(volumeID: volumeID, directoryID: 2, filename: "Note")
        }
        try await setType(ClassicMacFormats.FourCharCode("TEXT"))
        let early = await transport.hold(.getFileDirParams) { try await read() }
        try await setType(ClassicMacFormats.FourCharCode("PICT"))
        await transport.letGo()
        #expect(try await early.value == "TEXT")
        #expect(try await read() == "PICT")
    }
}
#endif
