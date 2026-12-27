// ANATextChatTests.swift
// AppleNetworkAssistantTests
//
// Unit and loopback integration tests for authentic Apple Network Assistant 4.0 / ARD 1.0–1.2
// real-time two-way Text Chat (`0x0035` Admin→Client / `0x0036` Client→Admin).
//
// Wire layouts verified against `Remote Desktop` `FUN_000639e0 @ 0x000639e0`,
// `ARD Agent` `Handler_0x35 @ 0x0003b56c` / `FUN_0000ec88 @ 0x0000ec88`, and
// Classic Mac OS 9 `Network Assistant Startup` v4.0.3 `DLOG`/`DITL 15160` (`0x3B38`).

import Foundation
import Testing
@testable import AppleNetworkAssistant
import AppleTalkCore
import Utilities

/// In-memory virtual Ethernet switch for DDP socket `0x27` Text Chat loopback tests.
private final class ANAChatTestSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [(mac: [UInt8], device: QueuedFrameDevice)] = []

    func makeNode(_ id: UInt8) -> AppleTalkNode {
        let mac: [UInt8] = [0x02, 0xAA, 0x43, 0x48, 0x00, id]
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

@Suite("ANA Text Chat Wire Codec & Session", .timeLimit(.minutes(1)))
struct ANATextChatTests {

    /// Poll an async condition until it becomes true or `timeout` elapses, avoiding fixed-sleep
    /// timing flakes under heavy parallel CI load.
    private func waitUntil(
        timeout: Duration = .seconds(3),
        pollInterval: Duration = .milliseconds(15),
        condition: @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: pollInterval)
        }
        return await condition()
    }

    // MARK: - Wire Codec Tests

    @Test func encodeDecodeOpenPacketExactLayout() throws {
        let packet = ANAChatPacket.open(
            adminUserName: "Eric Butler",
            adminComputerName: "AfterTalk-922"
        )
        let data = ANAWireCodec.encodeTextChat(packet)
        // Exact 258-byte (`0x102`) struct matching `Remote Desktop` `FUN_000639e0`.
        #expect(data.count == 258)
        #expect(data[0] == 0x01)
        #expect(data[1] == 0x00)
        // `+0x02`: Pascal Str31 admin user name
        #expect(data[0x02] == 11)
        #expect(String(data: data[0x03..<(0x03 + 11)], encoding: .ascii) == "Eric Butler")
        // `+0x22`: Pascal Str31 admin computer name read by `ARD Agent` `FUN_0000ec88`
        #expect(data[0x22] == 13)
        #expect(String(data: data[0x23..<(0x23 + 13)], encoding: .ascii) == "AfterTalk-922")
        // Remainder zero-padded
        #expect(data[0x42..<258].allSatisfy { $0 == 0 })

        let decoded = try ANAWireCodec.decodeTextChat(data)
        #expect(decoded == packet)
    }

    @Test func encodeDecodeControlAndTextSubcommands() throws {
        // Close (`sub=2`, 2 bytes)
        let closeBytes = ANAWireCodec.encodeTextChat(.close)
        #expect(closeBytes == Data([0x02, 0x00]))
        #expect(try ANAWireCodec.decodeTextChat(closeBytes) == .close)

        // Keepalive (`sub=4`, 2 bytes)
        let keepaliveBytes = ANAWireCodec.encodeTextChat(.keepalive)
        #expect(keepaliveBytes == Data([0x04, 0x00]))
        #expect(try ANAWireCodec.decodeTextChat(keepaliveBytes) == .keepalive)

        // Next Line commit (`sub=3`, len=0, flag=0x00)
        let nextLineBytes = ANAWireCodec.encodeTextChat(.nextLine)
        #expect(nextLineBytes == Data([0x03, 0x00, 0x00, 0x00]))
        #expect(try ANAWireCodec.decodeTextChat(nextLineBytes) == .nextLine)

        // Backspace clear (`sub=3`, len=0, flag=0xFF)
        let clearBytes = ANAWireCodec.encodeTextChat(.clearLine)
        #expect(clearBytes == Data([0x03, 0x00, 0x00, 0xFF]))
        #expect(try ANAWireCodec.decodeTextChat(clearBytes) == .clearLine)

        // Empty `.text("")` normalizes to `.clearLine` (never accidental commit)
        #expect(ANAWireCodec.encodeTextChat(.text("")) == Data([0x03, 0x00, 0x00, 0xFF]))

        // Non-empty text (`len + 4` bytes with trailing NUL matching `FUN_000639e0`)
        let textBytes = ANAWireCodec.encodeTextChat(.text("Hello Mac!"))
        #expect(textBytes.count == 14)
        #expect(textBytes[0] == 0x03)
        #expect(textBytes[1] == 0x00)
        #expect(textBytes[2] == 10)
        #expect(textBytes[13] == 0x00)
        #expect(try ANAWireCodec.decodeTextChat(textBytes) == .text("Hello Mac!"))

        // Also accept `len + 3`-byte Classic / `ARD Agent` idle-poll format (no trailing NUL)
        let agentLiveBytes = Data([0x03, 0x00, 0x05]) + Data("Hi 9!".utf8)
        #expect(try ANAWireCodec.decodeTextChat(agentLiveBytes) == .text("Hi 9!"))
    }

    @Test func macRomanRoundTripAndLineSplitting() throws {
        // Authentic Classic MacRoman characters: curly quotes, accents, bullet, copyright, em-dash.
        let macRomanSample = "Café “Mac OS 9” — ©1999 • résumé!"
        let encoded = ANAWireCodec.encodeTextChat(.text(macRomanSample))
        let decoded = try ANAWireCodec.decodeTextChat(encoded)
        #expect(decoded == .text(macRomanSample))

        // Open packet admin name also uses MacRoman Str31 and clamps to 31 bytes.
        let longAdmin = "Administrateur — Bibliothèque 1234567890"
        let openEncoded = ANAWireCodec.encodeTextChat(
            .open(adminUserName: "René", adminComputerName: longAdmin)
        )
        #expect(openEncoded[0x22] == 31)
        let openDecoded = try ANAWireCodec.decodeTextChat(openEncoded)
        if case .open(let user, let comp) = openDecoded {
            #expect(user == "René")
            #expect(MacRomanCodec.encodeWithReplacement(comp).count == 31)
        } else {
            Issue.record("Expected .open packet")
        }

        // Multi-line + >255-byte splitting
        let longLine = String(repeating: "A", count: 300)
        let split = ANAWireCodec.splitTextChatLines("Line 1\r\nLine 2\r\(longLine)\nLine 4")
        #expect(split.count == 5)
        #expect(split[0] == "Line 1")
        #expect(split[1] == "Line 2")
        #expect(split[2].count == 255)
        #expect(split[3].count == 45)
        #expect(split[4] == "Line 4")
    }

    @Test func decodeErrorsForTruncatedAndInvalidSubcommand() {
        #expect(throws: ANAWireError.self) {
            _ = try ANAWireCodec.decodeTextChat(Data([0x03]))
        }
        #expect(throws: ANAWireError.self) {
            _ = try ANAWireCodec.decodeTextChat(Data([0x03, 0x00]))
        }
        #expect(throws: ANAWireError.self) {
            _ = try ANAWireCodec.decodeTextChat(Data([0x03, 0x00, 0x10, 0x41, 0x42]))
        }
        #expect(throws: ANAWireError.self) {
            _ = try ANAWireCodec.decodeTextChat(Data([0x09, 0x00]))
        }
    }

    // MARK: - Live Loopback Session Tests (UDP & DDP)

    @Test func udpBidirectionalChatLifecycleTypingKeepaliveAndClose() async throws {
        let agent = ANAMockClientAgent(
            configuration: .init(
                computerName: "Lab Mac 922",
                username: "admin",
                password: "xyzzy",
                authProfile: .classicANA4,
                privileges: .allAdmin
            )
        )
        let port = try await agent.startUDP(port: 0)
        defer { Task { await agent.stop() } }

        let session = try await ANAClient.connectUDP(
            host: "127.0.0.1",
            port: port,
            username: "admin",
            password: "xyzzy",
            adminName: "AfterTalk-Host"
        )
        defer { Task { await session.disconnect() } }

        let chat = try await session.startTextChat(
            adminName: "AfterTalk-Host",
            adminUserName: "Eric",
            keepaliveInterval: .milliseconds(120),
            peerTimeout: .seconds(5)
        )
        #expect(await session.isChatting)
        #expect(await chat.state == .active)

        // Status beacon (`0x14` → `0x01`) should report `.textChat` (`0x12` = 18)!
        let status = try await session.pollStatus()
        #expect(status.activity == .textChat)

        // Start draining events in background
        let collector = Task<[ANAChatEvent], Never> {
            var collected: [ANAChatEvent] = []
            for await event in chat.events {
                collected.append(event)
            }
            return collected
        }

        // Send two admin messages (first stays displayed; second commits first then displays second)
        let sent1 = try await chat.sendMessage("Hi Lab Mac 922! Ready for today's demo?")
        #expect(sent1.count == 1)
        let sent2 = try await chat.sendMessage("Testing Café “Mac OS 9”!")
        #expect(sent2.count == 1)

        // Wait for UDP delivery to the mock agent (bounded poll instead of fixed sleep for CI stability)
        let sawSecondLine = await waitUntil {
            await agent.currentChatAdminLine() == "Testing Café “Mac OS 9”!"
        }
        #expect(sawSecondLine)
        #expect(await agent.currentChatAdminLine() == "Testing Café “Mac OS 9”!")

        // Commit the second message cleanly before testing live draft / clear / commit flow
        _ = try await chat.commitLocalLine()
        let secondCommitted = await waitUntil {
            await agent.snapshotLog().chatLines.contains("Testing Café “Mac OS 9”!")
        }
        #expect(secondCommitted)

        try await chat.updateLocalDraft("Draft...")
        let sawDraft = await waitUntil {
            await agent.currentChatAdminLine() == "Draft..."
        }
        #expect(sawDraft)
        #expect(await agent.currentChatAdminLine() == "Draft...")

        try await chat.updateLocalDraft("")
        let clearedDraft = await waitUntil {
            await agent.currentChatAdminLine() == ""
        }
        #expect(clearedDraft)
        #expect(await agent.currentChatAdminLine() == "")

        try await chat.updateLocalDraft("Final line")
        let sawFinalDraft = await waitUntil {
            await agent.currentChatAdminLine() == "Final line"
        }
        #expect(sawFinalDraft)
        _ = try await chat.commitLocalLine()
        let finalCommitted = await waitUntil {
            await agent.snapshotLog().chatLines.contains("Final line")
        }
        #expect(finalCommitted)

        // Simulate Classic Mac user typing, erasing (clearLine should NOT commit!), then typing & hitting Next Line!
        await agent.simulatePeerChatTyping("Typo")
        await agent.simulatePeerChatClearLine()
        await agent.simulatePeerChatTyping("Yes! AppleTalk")
        await agent.simulatePeerChatTyping("Yes! AppleTalk + ANA 4.0 looks awesome!")
        await agent.simulatePeerChatNextLine()

        // Wait for the committed remote reply and at least one automatic `sub=4` keepalive round-trip (`keepaliveInterval = 120ms`)
        let sawRemoteAndKeepalive = await waitUntil {
            let rxKA = await chat.receivedKeepaliveCount
            let agentKA = await agent.snapshotLog().chatKeepaliveCount
            let hasRemote = await chat.messages.contains {
                $0.sender == .remote && $0.text == "Yes! AppleTalk + ANA 4.0 looks awesome!"
            }
            return rxKA >= 1 && agentKA >= 1 && hasRemote
        }
        #expect(sawRemoteAndKeepalive)

        // Clean close (idempotent)
        await chat.close()
        await chat.close()

        #expect(await chat.state == .closed)
        #expect(await chat.closeReason == .localClosed)
        #expect(await session.isChatting == false)

        let events = await collector.value
        let expectedWS = session.endpoint.name
        let hasOpened = events.contains {
            if case .opened(let ws, let admin) = $0 { return ws == expectedWS && admin == "AfterTalk-Host" }
            return false
        }
        let remoteMessages = events.compactMap { event -> String? in
            if case .message(let msg) = event, msg.sender == .remote { return msg.text }
            return nil
        }
        let sawTyping = events.contains {
            if case .peerTyping("Yes! AppleTalk") = $0 { return true }
            return false
        }
        let sawKeepalive = events.contains {
            if case .keepaliveReceived = $0 { return true }
            return false
        }
        let closedLocal = events.contains {
            if case .closed(.localClosed) = $0 { return true }
            return false
        }

        #expect(hasOpened)
        #expect(sawTyping)
        #expect(remoteMessages == ["Yes! AppleTalk + ANA 4.0 looks awesome!"])
        #expect(sawKeepalive)
        #expect(closedLocal)

        let log = await agent.snapshotLog()
        #expect(log.chatOpenCount == 1)
        #expect(log.chatCloseCount == 1)
        #expect(log.chatAdminName == "AfterTalk-Host")
        #expect(log.chatKeepaliveCount >= 1)
        #expect(log.chatLines.contains("Hi Lab Mac 922! Ready for today's demo?"))
        #expect(log.chatLines.contains("Testing Café “Mac OS 9”!"))
        #expect(log.chatLines.contains("Final line"))
    }

    @Test func remoteRejectionCodesNoPrivilegesLockedAndInUse() async throws {
        // 1. Missing `.sendMessages` privilege -> `0x13` (`noPrivileges`)
        let restrictedAgent = ANAMockClientAgent(
            configuration: .init(
                computerName: "Restricted Mac",
                password: "xyzzy",
                privileges: [.enabled, .observeControlLock]
            )
        )
        let restrictedPort = try await restrictedAgent.startUDP(port: 0)
        defer { Task { await restrictedAgent.stop() } }

        let restrictedSession = try await ANAClient.connectUDP(
            host: "127.0.0.1",
            port: restrictedPort,
            username: "admin",
            password: "xyzzy"
        )
        defer { Task { await restrictedSession.disconnect() } }

        do {
            _ = try await restrictedSession.startTextChat()
            Issue.record("Expected noPrivileges rejection")
        } catch let err as ANAClientError {
            if case .remoteError(let code, _) = err {
                #expect(code == .noPrivileges)
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        // 2. Screen locked -> `0x1E` (`screenLocked`), and second admin -> `0x20` (`inUse`)
        let labAgent = ANAMockClientAgent(
            configuration: .init(computerName: "Lab Mac 02", password: "xyzzy")
        )
        let labPort = try await labAgent.startUDP(port: 0)
        defer { Task { await labAgent.stop() } }

        let admin1 = try await ANAClient.connectUDP(host: "127.0.0.1", port: labPort, username: "admin", password: "xyzzy")
        let admin2 = try await ANAClient.connectUDP(host: "127.0.0.1", port: labPort, username: "admin", password: "xyzzy")
        defer {
            Task {
                await admin1.disconnect()
                await admin2.disconnect()
            }
        }

        _ = try await admin1.setScreenLocked(true, message: "Testing")
        do {
            _ = try await admin1.startTextChat()
            Issue.record("Expected screenLocked rejection")
        } catch let err as ANAClientError {
            if case .remoteError(let code, _) = err {
                #expect(code == .screenLocked)
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        _ = try await admin1.setScreenLocked(false)
        let chat1 = try await admin1.startTextChat(keepaliveInterval: .seconds(5), peerTimeout: .seconds(30))
        defer { Task { await chat1.close() } }

        do {
            _ = try await admin2.startTextChat()
            Issue.record("Expected inUse rejection for second concurrent admin")
        } catch let err as ANAClientError {
            if case .remoteError(let code, _) = err {
                #expect(code == .inUse)
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
    }

    @Test func peerTimeoutClosesSessionAndFlushesPendingDraft() async throws {
        let agent = ANAMockClientAgent(
            configuration: .init(computerName: "Silent Mac", password: "xyzzy")
        )
        let port = try await agent.startUDP(port: 0)
        defer { Task { await agent.stop() } }

        let session = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, username: "admin", password: "xyzzy")
        defer { Task { await session.disconnect() } }

        // Keepalive disabled (`.zero`), very short peer timeout so we deterministically observe `.peerTimedOut`.
        let chat = try await session.startTextChat(
            keepaliveInterval: .zero,
            peerTimeout: .milliseconds(160)
        )
        await agent.simulatePeerChatTyping("Unfinished reply")

        var events: [ANAChatEvent] = []
        for await event in chat.events {
            events.append(event)
        }

        #expect(await chat.state == .closed)
        #expect(await chat.closeReason == .peerTimedOut)
        let flushed = events.contains {
            if case .message(let msg) = $0 { return msg.sender == .remote && msg.text == "Unfinished reply" }
            return false
        }
        #expect(flushed)
        #expect(events.contains(.closed(.peerTimedOut)))
    }

    @Test func ddpAppleTalkSocket0x27TextChatRoundTrip() async throws {
        let lan = ANAChatTestSwitch()
        let adminNode = lan.makeNode(1)
        let macNode = lan.makeNode(2)
        defer {
            adminNode.close()
            macNode.close()
        }

        _ = try await adminNode.start()
        _ = try await macNode.start()

        let agent = ANAMockClientAgent(
            node: macNode,
            configuration: .init(computerName: "DDP Mac 9", password: "xyzzy", authProfile: .classicANA4)
        )
        try await agent.startDDP()
        defer { Task { await agent.stop() } }

        await agent.setChatAutoResponder { incoming in
            "Echo over DDP: \(incoming)"
        }

        let found = try await ANAClient.discoverClients(on: adminNode, timeout: .milliseconds(500))
        let endpoint = try #require(found.first { $0.name == "DDP Mac 9" })

        let session = try await ANAClient.connect(
            to: endpoint,
            using: adminNode,
            password: "xyzzy",
            adminName: "AfterTalk DDP"
        )
        defer { Task { await session.disconnect() } }

        let chat = try await session.startTextChat(adminName: "AfterTalk DDP")
        _ = try await chat.sendMessage("Hello over AppleTalk DDP!")

        var reply: String?
        for await event in chat.events {
            if case .message(let msg) = event, msg.sender == .remote {
                reply = msg.text
                await chat.close()
            }
        }
        #expect(reply == "Echo over DDP: Hello over AppleTalk DDP!")
    }
}
