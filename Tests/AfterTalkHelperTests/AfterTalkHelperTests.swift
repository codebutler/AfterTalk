// AfterTalkHelperTests.swift
// AfterTalkHelperTests
//
// The privileged helper on macOS. The Finder extension may not open network connections, so the
// helper opens them and passes the server's messages on. These tests use the helper's connection
// with a real file server on this computer. They leave out launchd and XPC, which need an
// installed and signed helper.

#if os(macOS)

import AFPProtocol
import AFPServer
@testable import AfterTalkHelper
import Foundation
import Security
import Synchronization
import TestSupport
import Testing

@Suite("Helper: file server connection", .timeLimit(.minutes(1)))
struct HelperConnectionTests {
    /// Runs `body` with a file server on a TCP port of this computer.
    private func withServer(_ body: (AFPServerCore, UInt16) async throws -> Void) async throws {
        let folder = try makeTempDir("helper")
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = AFPServerConfig(
            serverName: "Attic Mac",
            interface: "",
            localNode: 1,
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            enableBonjour: false,
            enableSLP: false
        )
        let volume = LocalFilesystemVolume(name: "Projects", volumeID: 1, rootPath: folder, readOnly: true)
        let server = try await AFPServerCore(config: config, volumes: [volume])
        let running = Task { try await server.start() }
        await server.waitUntilListening()
        let result: Result<Void, any Error>
        do {
            result = .success(try await body(server, try #require(await server.boundTCPPort)))
        } catch {
            result = .failure(error)
        }
        await server.stop()
        _ = await running.result
        try result.get()
    }

    @Test("The server's answers arrive whole and in order, even when the extension is slow to read them")
    func answersInOrder() async throws {
        try await withServer { _, port in
            let helper = DSIHandler()
            try await helper.connect(to: port)
            // More answers than the helper keeps in memory before it stops reading.
            let count: UInt16 = 200
            for request in 1...count {
                try await helper.send(DSIPacketBuilder.getStatusPacket(requestID: request))
            }
            for request in 1...count {
                var framer = DSIFramer()
                let answers = try framer.feed(try await helper.receive())
                #expect(answers.count == 1)
                #expect(answers.first?.header.requestID == request)
                #expect(answers.first?.payload.isEmpty == false)
            }
            await helper.disconnect()
        }
    }

    @Test("When the server goes away, the extension hears it once and can connect again")
    func serverGoesAway() async throws {
        let losses = Mutex(0)
        let helper = DSIHandler(onDisconnected: { losses.withLock { $0 += 1 } })
        try await withServer { server, port in
            try await helper.connect(to: port)
            try await helper.send(DSIPacketBuilder.openSessionPacket(requestID: 1))
            _ = try await helper.receive()
            // The server says goodbye before it hangs up, so read until there is nothing more.
            let reading = Task { while true { _ = try await helper.receive() } }
            await server.stop()
            await #expect(throws: (any Error).self) { try await reading.value }
        }
        #expect(losses.withLock { $0 } == 1)
        await #expect(throws: (any Error).self) {
            try await helper.send(DSIPacketBuilder.getStatusPacket(requestID: 1))
        }

        try await withServer { _, port in
            try await helper.connect(to: port)
            try await helper.send(DSIPacketBuilder.getStatusPacket(requestID: 1))
            #expect(try await !helper.receive().isEmpty)
            await helper.disconnect()
        }
    }

    @Test("The extension recognises a lost connection after the error has gone through XPC")
    func lossSurvivesXPC() throws {
        for error in [DSIError.connectionClosed, .notConnected, .timeout] {
            // XPC archives errors, which leaves only the domain, the code and simple details.
            let sent = DSIHandler.xpcError(error) as NSError
            let data = try NSKeyedArchiver.archivedData(withRootObject: sent, requiringSecureCoding: true)
            let received = try #require(try NSKeyedUnarchiver.unarchivedObject(ofClass: NSError.self, from: data))
            #expect(AFPConnectionLoss.isLoss(received), "\(error)")
        }
    }

    @Test("A server that is not there is an error")
    func noServer() async throws {
        let helper = DSIHandler()
        await #expect(throws: (any Error).self) {
            try await helper.send(DSIPacketBuilder.getStatusPacket(requestID: 1))
        }
        // Port 1 of this computer has no server.
        await #expect(throws: (any Error).self) { try await helper.connect(to: 1) }
    }
}

@Suite("Helper: who may use it")
struct HelperPolicyTests {
    @Test("macOS accepts the rule for callers, and the rule turns other programs away")
    func otherProgramsAreRefused() {
        let rule = XPCPeerPolicy.codeSigningRequirement(teamID: "ABCDE12345")
        var requirement: SecRequirement?
        #expect(SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess)

        // The program that runs this test is not one of the callers.
        var program: SecCode?
        #expect(SecCodeCopySelf([], &program) == errSecSuccess)
        guard let program, let requirement else { return }
        #expect(SecCodeCheckValidity(program, [], requirement) != errSecSuccess)
    }

    @Test("HelperAddressRegistry prevents (network, node) collisions per interface and releases on unbind")
    func addressRegistryTracksNodesPerInterface() {
        let registry = HelperAddressRegistry()
        #expect(registry.isAvailable(interface: "en0", network: 100, node: 42))
        #expect(registry.tryReserve(interface: "en0", network: 100, node: 42))
        #expect(!registry.isAvailable(interface: "en0", network: 100, node: 42))
        // Second reservation of the same (network, node) on en0 collides.
        #expect(!registry.tryReserve(interface: "en0", network: 100, node: 42))
        // Distinct node on en0 or same (network, node) on en1 succeeds.
        #expect(registry.tryReserve(interface: "en0", network: 100, node: 43))
        #expect(registry.tryReserve(interface: "en1", network: 100, node: 42))

        // After release, the original (network, node) on en0 can be claimed again.
        registry.release(interface: "en0", network: 100, node: 42)
        #expect(registry.isAvailable(interface: "en0", network: 100, node: 42))
        #expect(registry.tryReserve(interface: "en0", network: 100, node: 42))
    }
}

/// The helper's XPC calls as `async` functions.
extension DSIHandler {
    func connect(to port: UInt16) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            connect(host: "127.0.0.1", port: port) { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
        }
    }

    func send(_ frame: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            sendFrame(frame) { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
        }
    }

    func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { done in
            recvFrame { frame, error in
                if let frame { done.resume(returning: frame) } else { done.resume(throwing: error ?? DSIError.connectionClosed) }
            }
        }
    }

    func disconnect() async {
        await withCheckedContinuation { done in
            disconnect { _ in done.resume() }
        }
    }
}

#endif
