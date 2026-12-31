// SessionHandlerAccessTests.swift
// AFPSessionTests
//
// The session handler, not each volume, enforces read-only volumes and
// fork access modes: a fork opened without write access never reaches its
// volume's write path, and nothing mutates a read-only volume.

import Foundation
import Testing
@testable import AFPProtocol
@testable import AFPServer

/// Feeds the handler a fixed list of commands and records its responses.
actor ScriptedSession: AFPServerSession {
    nonisolated let sessionID: UInt8 = 1
    nonisolated let clientDescription = "script"
    nonisolated let transportKind = AFPTransportKind.etherTalk
    private var pending: [AFPIncomingCommand] = []
    private(set) var responses: [AFPServerResponse] = []

    func add(_ payload: Data, writeData: Data? = nil) {
        pending.append(AFPIncomingCommand(commandCode: payload[0], payload: payload, writeData: writeData))
    }

    func receiveCommand() async throws -> AFPIncomingCommand {
        guard !pending.isEmpty else { throw CancellationError() }
        return pending.removeFirst()
    }

    func sendResponse(_ response: AFPServerResponse) async throws { responses.append(response) }
    func requestWriteData(bufferSize: Int) async throws -> Data { Data() }
    func sendAttention(_ flags: UInt16) async throws {}
    func close() async {}
}

@Suite("AFP session handler access rules")
struct SessionHandlerAccessTests {
    private func run(_ volumes: [any AFPServerVolume], _ script: (ScriptedSession) async throws -> Void) async rethrows -> [Int32] {
        let session = ScriptedSession()
        await session.add(AFPCommandBuilder.loginGuest(afpVersion: "AFPVersion 2.1"))
        try await script(session)
        let handler = AFPSessionHandler(session: session, serverName: "Test", volumes: volumes,
            volumeAccess: Dictionary(uniqueKeysWithValues: volumes.map { ($0.volumeID, AFPVolumeAccess(guestReadOnly: false)) }))
        await handler.run()
        return await session.responses.map(\.errorCode)
    }

    @Test("A fork opened read-only rejects FPWrite and FPSetForkParms")
    func readOnlyFork() async throws {
        let volume = MemoryVolume(name: "Shared", volumeID: 1, files: ["Read Me": Data("hello".utf8)])
        let codes = try await run([volume]) { session in
            await session.add(AFPCommandBuilder.openVolume(name: "Shared"))
            await session.add(try AFPCommandBuilder.openFork(volumeID: 1, directoryID: 2, path: "Read Me", accessMode: .read))
            // Fork refs start at 1.
            await session.add(AFPCommandBuilder.write(forkRefNum: 1, offset: 0, length: 3), writeData: Data("bad".utf8))
            await session.add(AFPCommandBuilder.setForkParams(forkRefNum: 1, dataForkLength: 0))
            await session.add(try AFPCommandBuilder.openFork(volumeID: 1, directoryID: 2, path: "Read Me", accessMode: .readWrite))
            await session.add(AFPCommandBuilder.write(forkRefNum: 2, offset: 0, length: 3), writeData: Data("new".utf8))
        }
        #expect(codes == [0, 0, 0, AFPResultCode.accessDenied.rawValue, AFPResultCode.accessDenied.rawValue, 0, 0])
        #expect(await volume.contents(of: "Read Me") == Data("newlo".utf8))
    }

    @Test("A read-only volume rejects every mutation")
    func readOnlyVolume() async throws {
        let volume = MemoryVolume(name: "Locked", volumeID: 1, files: ["Read Me": Data("hello".utf8)], readOnly: true)
        let codes = try await run([volume]) { session in
            await session.add(AFPCommandBuilder.openVolume(name: "Locked"))
            await session.add(try AFPCommandBuilder.openFork(volumeID: 1, directoryID: 2, path: "Read Me", accessMode: .readWrite))
            await session.add(try AFPCommandBuilder.createFile(volumeID: 1, directoryID: 2, name: "New"))
            await session.add(try AFPCommandBuilder.createDirectory(volumeID: 1, directoryID: 2, name: "Dir"))
            await session.add(try AFPCommandBuilder.delete(volumeID: 1, directoryID: 2, path: "Read Me"))
            await session.add(try AFPCommandBuilder.rename(volumeID: 1, directoryID: 2, oldPath: "Read Me", newName: "X"))
            await session.add(try AFPCommandBuilder.openFork(volumeID: 1, directoryID: 2, path: "Read Me", accessMode: .readOnly))
        }
        let locked = AFPResultCode.volLocked.rawValue
        #expect(codes == [0, 0, locked, locked, locked, locked, locked, 0])
        #expect(await volume.names() == ["Read Me"])
    }
}
