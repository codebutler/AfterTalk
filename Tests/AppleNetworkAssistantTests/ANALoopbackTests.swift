// ANALoopbackTests.swift
// AppleNetworkAssistantTests
//
// Full end-to-end tests of authentic `NetCommander` `ANAClient` <-> `ANAMockClientAgent`
// across BOTH transports and ALL major authentication tiers:
// 1. AppleTalk DDP on static socket `0x27` (39) with DDP protocol type `0xAF` (175) &
//    NBP `"MLS 2.0"` — Classic ANA 4.0 / Classic ARD `Hash32` + `"Mike"` (`0x0001` -> `100`)
// 2. AppleTalk DDP — Classic ANA 3.x `Hash32` (`0x0001` -> `1`, 64 B) + Classic 8-bit CLUT/rect streaming
// 3. Real IPv4 UDP (`127.0.0.1`) — Unauthenticated `0x15`->`0x06` discovery, `0x14`->`0x01` status,
//    ARD 1.2 OS X `"DHEX"` (`0x012D` 512-bit DH + MD5 + AES-128-ECB), encrypted 48 B `0x20` input,
//    and 32×32 adaptive-palette RGB555 tile streaming with cache hits!

import Foundation
import Testing
@testable import AppleNetworkAssistant
import AppleTalkCore

/// In-memory virtual Ethernet switch interconnecting `AppleTalkNode` instances.
private final class ANATestSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], device: QueuedFrameDevice)] = []

    func makeNode(_ id: UInt8) -> AppleTalkNode {
        let mac: [UInt8] = [0x02, 0xAA, 0x4E, 0x41, 0x00, id]
        let device = QueuedFrameDevice { [weak self] frame in
            self?.forward(frame, from: mac)
        }
        lock.withLock { ports.append((mac, device)) }
        return AppleTalkNode(device: device, mac: mac)
    }

    private func forward(_ frame: Data, from source: [UInt8]) {
        guard frame.count >= 14 else { return }
        let dst = Array(frame.prefix(6))
        let isMulticast = (dst[0] & 0x01) != 0
        let targets = lock.withLock {
            ports.filter { $0.mac != source && (isMulticast || $0.mac == dst) }
        }
        for port in targets {
            port.device.deliver(frame)
        }
    }
}

@Suite("Authentic NetCommander End-to-End DDP & UDP Loopback", .timeLimit(.minutes(1)))
struct ANALoopbackTests {

    @Test func classicANA4AppleTalkDDPSocket0x27AndMLS20Loopback() async throws {
        let lan = ANATestSwitch()
        let adminNode = lan.makeNode(1)
        let mac1Node = lan.makeNode(2)
        let mac2Node = lan.makeNode(3)
        defer {
            adminNode.close()
            mac1Node.close()
            mac2Node.close()
        }

        _ = try await adminNode.start()
        _ = try await mac1Node.start()
        _ = try await mac2Node.start()

        let agent1 = ANAMockClientAgent(
            node: mac1Node,
            configuration: ANAMockClientAgent.Configuration(
                computerName: "Lab PowerMac G3",
                zone: "*",
                ddpSocket: ANAConstants.ddpSocket,
                password: "xyzzy",
                authProfile: .classicANA4
            )
        )
        let agent2 = ANAMockClientAgent(
            node: mac2Node,
            configuration: ANAMockClientAgent.Configuration(
                computerName: "iMac DV 400",
                zone: "*",
                ddpSocket: ANAConstants.ddpSocket,
                password: "xyzzy",
                authProfile: .classicANA4
            )
        )

        let addr1 = try await agent1.startDDP()
        let addr2 = try await agent2.startDDP()
        #expect(addr1.socket == 0x27)
        #expect(addr2.socket == 0x27)
        defer {
            Task {
                await agent1.stop()
                await agent2.stop()
            }
        }

        // 1. NBP discovery finds both Classic Macs advertising authentic "MLS 2.0" on socket 0x27 (39).
        let discovered = try await ANAClient.discoverClients(
            on: adminNode,
            zone: "*",
            timeout: .seconds(2),
            interval: .milliseconds(120)
        )
        #expect(discovered.count == 2)
        let target = try #require(discovered.first(where: { $0.name == "Lab PowerMac G3" }))
        #expect(target.nbpType == "MLS 2.0")
        #expect(target.appleTalkAddress?.socket == 0x27)

        // 2. Unauthenticated 0x14 -> 0x01 workstation status beacon works before login.
        let unauthStatus = try await ANAClient.pollStatus(endpoint: target, using: adminNode)
        #expect(unauthStatus.computerName == "Lab PowerMac G3")
        #expect(unauthStatus.formattedOSVersion == "Mac OS 9.2.2")
        #expect(unauthStatus.lastError == 0x0012) // Authentic unauthenticated status flag

        // 3. Wrong password must fail cleanly.
        do {
            _ = try await ANAClient.connect(
                to: target,
                using: adminNode,
                password: "wrong-password",
                requestTimeout: .seconds(3)
            )
            Issue.record("Expected authentication failure for wrong password")
        } catch ANAClientError.authenticationFailed {
            // Expected!
        }

        // 4. Valid password negotiates Classic ANA 4.0 (`Hash32` + "Mike") over raw DDP socket 0x27 / type 0xAF.
        let session = try await ANAClient.connect(
            to: target,
            using: adminNode,
            password: "xyzzy",
            adminName: "Lab Admin",
            requestTimeout: .seconds(4)
        )
        #expect(session.authTier == .classicANA4)
        #expect(!session.isInputEncrypted)
        #expect(session.loginReply.appleTalkAddress.socket == 0x27)

        // 5. Exercise authentic admin opcodes: 0x12, 0x16, 0x1E, 0x1F, 0x42, 0x26, 0x41, 0x0C, 0x2D->0x2E, 0x3D.
        let privs = try await session.getPrivileges()
        #expect(privs == .allAdmin)

        let inv = try await session.fetchInventory()
        #expect(inv.computerName == "Lab PowerMac G3")
        #expect(!inv.isScreenLocked)

        #expect(try await session.sendMessage("Save your work.", title: "Lab Notice") == .ok)
        #expect(try await session.setScreenLocked(true, message: "Eyes up front.") == .ok)

        // Authentic NetCommander behavior: 0x1E Send Message fails with 0x1E (screenLocked) while locked!
        do {
            _ = try await session.sendMessage("Blocked while locked")
            Issue.record("Expected screenLocked (0x1E) error")
        } catch ANAClientError.remoteError(let code, _) {
            #expect(code == .screenLocked)
        }

        #expect(try await session.setScreenLocked(false, message: "") == .ok)
        #expect(try await session.openApplication("ClarisWorks") == .ok)
        #expect(try await session.emptyTrash() == .ok)
        #expect(try await session.logoutUser() == .ok)
        #expect(try await session.renameComputer("Lab PowerMac G3-A") == .ok)
        let rtt = try await session.ping(sequence: 7)
        #expect(rtt >= .zero)

        #expect(try await session.restart() == .ok)
        #expect(try await session.shutDown(force: true) == .ok)
        #expect(try await session.sleep() == .ok)
        #expect(try await session.wake() == .ok)

        // 6. Screen Sharing (0x23 sub=9 + sub=1 -> 0x03 32×32 RGB555 tiles + 0x05 ARQ) & 0x20 cleartext input.
        let stream = try await session.startObserving(controlMode: .controlShared, useTileProtocol: true)
        var iter = stream.makeAsyncIterator()
        let first = try #require(await iter.next())
        #expect(first.framebuffer.width == 320 && first.framebuffer.height == 240)
        #expect(first.appliedTileCount > 0)
        #expect(first.framebuffer.tileCache.populatedCount > 0)

        try await session.sendMouseEvent(ANAMouseEvent(x: 90, y: 80, action: .buttonDown, buttonMask: 0x01))
        try await session.sendKeyEvent(
            ANAKeyEvent(
                virtualKeyCode: ANAKeyEvent.adbKeyCode(forASCII: UInt8(ascii: "A")),
                macRomanChar: UInt8(ascii: "A"),
                action: .keyDown
            )
        )
        // Synchronize with the agent so both one-way 0x20 datagrams are processed before disconnect.
        _ = try await session.ping(sequence: 8)

        // Wait for an updated frame after input.
        let afterInput = try #require(await iter.next())
        #expect(afterInput.sequence > first.sequence)

        let thumb = afterInput.framebuffer.makeThumbnail(maxWidth: 160, maxHeight: 120)
        #expect(thumb.width == 160 && thumb.height == 120)

        // Wait (bounded poll) for the agent's DDP reader loop to drain both one-way 0x20
        // input datagrams before stopping observation and logging out (`0x7D02`).
        await waitForAgentLog(agent1, timeout: .seconds(3)) { snapshot in
            let hasMouse = snapshot.inputEvents.contains { ev in
                ev.what == .mouseDown && ev.location.h == 90 && ev.location.v == 80
            }
            let hasKey = snapshot.inputEvents.contains { ev in
                ev.what == .keyDown && ev.macRomanChar == UInt8(ascii: "A")
            }
            return hasMouse && hasKey
        }

        try await session.stopObserving()
        await session.disconnect()

        let log = await agent1.snapshotLog()
        #expect(log.failedAuthCount == 1)
        #expect(log.successfulAuthCount == 1)
        #expect(log.messages.count == 1)
        #expect(log.emptyTrashCount == 1)
        #expect(log.logoutUserCount == 1)
        #expect(log.renamedTo == ["Lab PowerMac G3-A"])
        #expect(log.powerActions == [.restart, .forceShutDown, .sleep, .wake])
        let sawMouseDown = log.inputEvents.contains { ev in
            ev.what == .mouseDown && ev.location.h == 90 && ev.location.v == 80
        }
        let sawKeyA = log.inputEvents.contains { ev in
            ev.what == .keyDown && ev.macRomanChar == UInt8(ascii: "A")
        }
        #expect(sawMouseDown)
        #expect(sawKeyA)
        #expect(log.encryptedInputCount == 0)
    }

    @Test func classicANA3FallbackAndLegacyCLUTRectStreamingOverDDP() async throws {
        let lan = ANATestSwitch()
        let adminNode = lan.makeNode(10)
        let macNode = lan.makeNode(11)
        defer { adminNode.close(); macNode.close() }

        _ = try await adminNode.start()
        _ = try await macNode.start()

        let agent = ANAMockClientAgent(
            node: macNode,
            configuration: ANAMockClientAgent.Configuration(
                computerName: "Performa 6400",
                password: "legacy-pass",
                authProfile: .classicANA3,
                osVersionBCD: 0x0000_0860,
                clientVersionBCD: 0x0361_8000
            )
        )
        let addr = try await agent.startDDP()
        defer { Task { await agent.stop() } }

        let endpoint = ANAClientEndpoint(name: "Performa 6400", address: addr)
        let session = try await ANAClient.connect(
            to: endpoint,
            using: adminNode,
            password: "legacy-pass",
            requestTimeout: .seconds(4)
        )
        #expect(session.authTier == .classicANA3)

        // Observe using Classic 8-bit CLUT (`sub=5`) + legacy scanline rects (`sub=2`).
        let stream = try await session.startObserving(controlMode: .observe, useTileProtocol: false)
        var iter = stream.makeAsyncIterator()
        let frame = try #require(await iter.next())
        #expect(frame.framebuffer.width == 320 && frame.framebuffer.height == 240)

        try await session.stopObserving()
        await session.disconnect()
    }

    /// The mock declines DHEX like anyone who forges a `-6411` reply can.
    @Test func userNameIsNeverDowngradedToClassicHash() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(password: "xyzzy", authProfile: .classicANA4)
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        await #expect(throws: ANAClientError.self) {
            _ = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, username: "admin", password: "xyzzy")
        }
        let session = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, password: "xyzzy")
        #expect(session.authTier == .classicANA4)
        await session.disconnect()
    }

    @Test func ard12OSXUDPDiscoveryDHEXAuthAndEncryptedInputLoopback() async throws {
        let agent = ANAMockClientAgent(
            configuration: ANAMockClientAgent.Configuration(
                computerName: "Power Mac G4 OSX",
                username: "osxadmin",
                password: "ard12-secret",
                authProfile: .ard12DHEX,
                osVersionBCD: 0x0000_1028,
                clientVersionBCD: 0x0120_8000
            )
        )
        let udpPort = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        // 1. Unauthenticated 0x15 -> 0x06 UDP discovery probe on loopback port.
        // Unicast discovery returns immediately upon the first reply; generous 10s ceiling
        // prevents CI starvation flakes on loaded 3-core macOS runners.
        let discovered = try await ANAClient.discoverUDPClients(
            targetHost: "127.0.0.1",
            port: udpPort,
            immediate: true,
            timeout: .seconds(10)
        )
        #expect(discovered.count == 1)
        let found = try #require(discovered.first)
        #expect(found.discovery.computerName == "Power Mac G4 OSX")

        // 2. Unauthenticated 0x14 -> 0x01 status beacon over UDP.
        let status = try await ANAClient.pollStatusUDP(host: "127.0.0.1", port: udpPort, timeout: .seconds(10))
        #expect(status.computerName == "Power Mac G4 OSX")
        #expect(status.formattedOSVersion == "Mac OS X 10.2.8")

        // 3. Connect via ARD 1.2 "DHEX" (512-bit DH + MD5 + AES-128-ECB) over UDP.
        let session = try await ANAClient.connectUDP(
            host: "127.0.0.1",
            port: udpPort,
            name: "Power Mac G4 OSX",
            username: "osxadmin",
            password: "ard12-secret",
            adminName: "AfterTalk Admin",
            requestTimeout: .seconds(10)
        )
        #expect(session.authTier == .ard12DHEX)
        #expect(session.isInputEncrypted)
        #expect(session.loginReply.isMacOSX)

        // 4. Stream 32×32 RGB555 tiles over UDP and forward AES-128-ECB encrypted 48-byte 0x20 input!
        let stream = try await session.startObserving(controlMode: .controlShared, useTileProtocol: true)
        var iter = stream.makeAsyncIterator()
        let first = try #require(await iter.next())
        #expect(first.framebuffer.width == 320 && first.framebuffer.height == 240)
        #expect(first.appliedTileCount > 0)

        try await session.sendMouseEvent(ANAMouseEvent(x: 120, y: 140, action: .buttonDown, buttonMask: 0x01))
        try await session.sendKeyEvent(
            ANAKeyEvent(
                virtualKeyCode: ANAKeyEvent.adbKeyCode(forASCII: UInt8(ascii: "Z")),
                macRomanChar: UInt8(ascii: "Z"),
                action: .keyDown,
                modifiers: [.command]
            )
        )
        // Synchronize with the UDP agent so both encrypted 48-byte 0x20 datagrams are processed.
        _ = try await session.ping(sequence: 9)

        // Wait for the agent to process encrypted input and push updated tiles.
        let updated = try #require(await iter.next())
        #expect(updated.sequence > first.sequence)

        // Wait (bounded poll) for the UDP agent's reader loop to drain both encrypted 48-byte
        // 0x20 input datagrams before stopping observation and logging out (`0x7D02`).
        await waitForAgentLog(agent, timeout: .seconds(3)) { snapshot in
            let hasCmdZ = snapshot.inputEvents.contains { ev in
                ev.what == .keyDown && ev.macRomanChar == UInt8(ascii: "Z") && ev.keyMap.modifiers.contains(.command)
            }
            return snapshot.encryptedInputCount >= 2 && hasCmdZ
        }

        try await session.stopObserving()
        await session.disconnect()

        let log = await agent.snapshotLog()
        #expect(log.successfulAuthCount == 1)
        #expect(log.encryptedInputCount >= 2)
        let sawCmdZ = log.inputEvents.contains { ev in
            ev.what == .keyDown && ev.macRomanChar == UInt8(ascii: "Z") && ev.keyMap.modifiers.contains(.command)
        }
        #expect(sawCmdZ)
    }

    /// Bounded poll waiting for `agent.snapshotLog()` to satisfy `predicate` (10 ms step).
    private func waitForAgentLog(
        _ agent: ANAMockClientAgent,
        timeout: Duration = .seconds(3),
        step: Duration = .milliseconds(10),
        until predicate: @Sendable (ANAMockAgentLog) -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate(await agent.snapshotLog()) {
                return
            }
            try? await Task.sleep(for: step)
        }
    }

    /// Records sent datagrams and replies only when the test says so.
    private actor ScriptedTransport: ANADatagramTransport {
        nonisolated var transportKind: ANATransportKind { .udpIPv4 }
        nonisolated var maxPayloadSize: Int { 1450 }
        nonisolated let localNetAddress: ANANetAddress = .ipv4(address: 0x7F00_0001, port: 3283)
        private(set) var sent: [UInt16] = []
        private var inbound: [ANADatagram] = []
        private var isClosed = false
        func send(_ datagram: ANADatagram) async throws { sent.append(datagram.handlerID) }
        func receive() async throws -> ANADatagram? {
            while inbound.isEmpty && !isClosed && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return inbound.isEmpty ? nil : inbound.removeFirst()
        }
        func close() async { isClosed = true }
        func reply(to opcode: UInt16, status: Int16) {
            // `0x0000` envelope: echoed opcode, then a 2-byte status (01-ana-ard.md; PROC_600 FUN_10001888).
            var payload = Data([UInt8(opcode >> 8), UInt8(opcode & 0xFF)])
            payload.append(contentsOf: [UInt8(UInt16(bitPattern: status) >> 8), UInt8(UInt16(bitPattern: status) & 0xFF)])
            inbound.append(ANADatagram(handlerID: 0x0000, payload: payload))
        }
        func count(of opcode: UInt16) -> Int { sent.filter { $0 == opcode }.count }
    }

    private func makeSession(_ transport: ScriptedTransport, timeout: Duration) async -> ANASession {
        let session = ANASession(
            endpoint: ANAClientEndpoint(name: "Mac", host: "127.0.0.1"),
            transport: transport,
            authTier: .classicANA4,
            loginReply: ANALoginReply(),
            sessionCipher: nil,
            requestTimeout: timeout
        )
        await session.startReaderLoop()
        return session
    }

    @Test("Send Message is sent once even without a reply, because each copy shows a dialog")
    func sendMessageIsNotRetransmitted() async throws {
        let transport = ScriptedTransport()
        let session = await makeSession(transport, timeout: .milliseconds(200))
        await #expect(throws: (any Error).self) { _ = try await session.sendMessage("Hello") }
        #expect(await transport.count(of: ANAOpcodes.sendMessage) == 1)
        await #expect(throws: (any Error).self) { _ = try await session.emptyTrash() }
        #expect(await transport.count(of: ANAOpcodes.emptyTrash) == 2)
        await session.disconnect()
    }

    @Test("The second reply to a retransmitted request does not complete the next request")
    func duplicateReplyIsDropped() async throws {
        let transport = ScriptedTransport()
        let session = await makeSession(transport, timeout: .seconds(1))
        async let first = session.emptyTrash()
        while await transport.count(of: ANAOpcodes.emptyTrash) < 2 { try await Task.sleep(for: .milliseconds(5)) }
        await transport.reply(to: ANAOpcodes.emptyTrash, status: 0)
        #expect(try await first == .ok)

        async let second = session.emptyTrash()
        while await transport.count(of: ANAOpcodes.emptyTrash) < 3 { try await Task.sleep(for: .milliseconds(5)) }
        await transport.reply(to: ANAOpcodes.emptyTrash, status: 0)     // late duplicate for `first`
        await transport.reply(to: ANAOpcodes.emptyTrash, status: 0x1E)  // the answer to `second`
        let status = try? await second
        #expect(status != .ok)
        await session.disconnect()
    }

    @Test("Client sockets that share port 3283 all receive a reply")
    func sharedClientPortDeliversToEverySocket() async throws {
        // Broadcast targets accept replies from any host, so loopback can stand in for the workstations.
        let broadcast: UInt32 = 0x0A00_00FF
        let first = try ANAUDPSocket.openClientSocket(remoteIPv4: broadcast, remotePort: ANAConstants.udpPort)
        let second = try ANAUDPSocket.openClientSocket(remoteIPv4: broadcast, remotePort: ANAConstants.udpPort)
        defer {
            first.closeSync()
            second.closeSync()
        }
        try #require(first.boundPort == ANAConstants.udpPort && second.boundPort == ANAConstants.udpPort)
        let sender = try ANAUDPSocket(bindHost: "127.0.0.1")
        defer { sender.closeSync() }
        try sender.send(Data("hello".utf8), toIPv4: 0x7F00_0001, port: ANAConstants.udpPort)
        #expect(try await first.receiveOnceAsync(timeout: .seconds(3))?.data == Data("hello".utf8))
        #expect(try await second.receiveOnceAsync(timeout: .seconds(3))?.data == Data("hello".utf8))
    }
}
