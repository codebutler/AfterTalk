// ANASpecialKeysTests.swift
// AppleNetworkAssistantTests
//
// Verifies Classic Mac special key combinations (`Cmd+Shift+3`, `Cmd+Shift+4`,
// `Cmd+Opt+Esc`, `Cmd+Power`, `Cmd+Tab`, `F1`-`F15`, `Help`, `Clear`, `Forward Delete`)
// resolution in `ANAAdbKeyMapper` and ordered modifier-down/key-down/key-up/modifier-up
// transmission over opcode `0x20` against `ANAMockClientAgent`.

import Foundation
import Testing
import TestSupport
import AppleTalkCore
@testable import AppleNetworkAssistant
import Utilities

@Suite("ANA Special Key Combos Tests", .timeLimit(.minutes(1)))
struct ANASpecialKeysTests {

    @Test("ANAAdbKeyMapper resolves extended keys and curated Classic Mac combos")
    func testANASpecialKeyResolution() throws {
        let cmdShift3 = try ANAAdbKeyMapper.resolveKey("cmd+shift+3")
        #expect(cmdShift3.virtualKeyCode == 0x14)
        #expect(cmdShift3.macRomanChar == UInt8(ascii: "3"))
        #expect(cmdShift3.impliedModifiers == [.command, .shift])

        let forceQuit = try ANAAdbKeyMapper.resolveKey("cmd+opt+esc")
        #expect(forceQuit.virtualKeyCode == 0x35)
        #expect(forceQuit.macRomanChar == 0x1B)
        #expect(forceQuit.impliedModifiers == [.command, .option])

        let macsBug = try ANAAdbKeyMapper.resolveKey("cmd+power")
        #expect(macsBug.virtualKeyCode == 0x7F)
        #expect(macsBug.macRomanChar == 0x00)
        #expect(macsBug.impliedModifiers == [.command])

        let help = try ANAAdbKeyMapper.resolveKey("help")
        #expect(help.virtualKeyCode == 0x72 && help.macRomanChar == 0x05)

        let clear = try ANAAdbKeyMapper.resolveKey("clear")
        #expect(clear.virtualKeyCode == 0x47 && clear.macRomanChar == 0x1B)

        let del = try ANAAdbKeyMapper.resolveKey("del")
        #expect(del.virtualKeyCode == 0x75 && del.macRomanChar == 0x7F)

        let f13 = try ANAAdbKeyMapper.resolveKey("f13")
        #expect(f13.virtualKeyCode == 0x69 && f13.macRomanChar == 0x10)

        let f14 = try ANAAdbKeyMapper.resolveKey("f14")
        #expect(f14.virtualKeyCode == 0x6B && f14.macRomanChar == 0x10)

        let f15 = try ANAAdbKeyMapper.resolveKey("f15")
        #expect(f15.virtualKeyCode == 0x71 && f15.macRomanChar == 0x10)
    }

    @Test("ANASession.sendSpecialKeyCombo delivers ordered modifier down/up sequence over opcode 0x20")
    func testANASpecialKeyComboWireOrdering() async throws {
        let lan = VirtualEthernet()
        let adminNode = lan.node(1)
        let macNode = lan.node(2)
        defer {
            adminNode.close()
            macNode.close()
        }

        _ = try await adminNode.start()
        _ = try await macNode.start()

        let agent = ANAMockClientAgent(
            node: macNode,
            configuration: ANAMockClientAgent.Configuration(
                computerName: "PowerMac G3",
                zone: "*",
                ddpSocket: ANAConstants.ddpSocket,
                password: "xyzzy",
                authProfile: .classicANA4
            )
        )
        let clientAddr = try await agent.startDDP()
        defer { Task { await agent.stop() } }

        let target = ANAClientEndpoint(
            name: "PowerMac G3",
            zone: "*",
            address: clientAddr,
            interface: "mem0"
        )
        let session = try await ANAClient.connect(
            to: target,
            using: adminNode,
            password: "xyzzy",
            adminName: "Lab Admin",
            requestTimeout: .seconds(4)
        )
        defer { Task { await session.disconnect() } }

        _ = try await session.startObserving(controlMode: .controlShared)
        try await session.sendSpecialKeyCombo(.cmdOptEsc)
        // Synchronize with agent so all 6 one-way 0x20 datagrams are processed
        _ = try await session.ping(sequence: 1)

        var keyEvents: [ANAInputEvent] = []
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let log = await agent.snapshotLog()
            keyEvents = log.inputEvents.filter { $0.what == .keyDown || $0.what == .keyUp }
            if keyEvents.count >= 6 { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        #expect(keyEvents.count == 6)

        // Verify strict Command down -> Option down -> Esc down -> Esc up -> Option up -> Command up
        #expect(keyEvents[0].what == .keyDown && keyEvents[0].adbKeyCode == 0x37)
        #expect(keyEvents[1].what == .keyDown && keyEvents[1].adbKeyCode == 0x3A)
        #expect(keyEvents[2].what == .keyDown && keyEvents[2].adbKeyCode == 0x35 && keyEvents[2].macRomanChar == 0x1B)
        #expect(keyEvents[2].keyMap.modifiers.contains(.command))
        #expect(keyEvents[2].keyMap.modifiers.contains(.option))
        #expect(keyEvents[3].what == .keyUp   && keyEvents[3].adbKeyCode == 0x35)
        #expect(keyEvents[4].what == .keyUp   && keyEvents[4].adbKeyCode == 0x3A)
        #expect(keyEvents[5].what == .keyUp   && keyEvents[5].adbKeyCode == 0x37)

        // A double-click is two whole clicks.
        try await session.sendDoubleClick(x: 40, y: 50)
        var clicks: [ANAEventKind] = []
        let clickDeadline = ContinuousClock.now + .seconds(3)
        while clicks.count < 4, ContinuousClock.now < clickDeadline {
            try? await Task.sleep(for: .milliseconds(25))
            clicks = await agent.snapshotLog().inputEvents.map(\.what).filter { $0 == .mouseDown || $0 == .mouseUp }
        }
        #expect(clicks == [.mouseDown, .mouseUp, .mouseDown, .mouseUp])

        // The end of the picture does not count while an earlier packet of its batch is missing.
        #expect(try await session.pictureComplete(afterPackets: [0, 2]) == false)
        #expect(try await session.pictureComplete(afterPackets: [0, 2, 1]) == true)

        try? await session.stopObserving()
    }
}

private extension ANASession {
    /// Whether the picture counts as whole after these packets of a three-packet `0x03 sub=2` batch,
    /// whose last one reaches the bottom of a 4×3 screen.
    func pictureComplete(afterPackets packets: [Int]) throws -> Bool {
        screenFramebuffer = try ANAFramebuffer(width: 4, height: 3)
        screenPictureComplete = false
        // Another batch first, so that every call starts without received packets.
        for (frame, index) in [(UInt32(900), 0)] + packets.map({ (UInt32(901), $0) }) {
            handleIncomingScreenData(ANAWireCodec.encodeScreenPacket(.legacyRect(
                subType: 2, sessionID: 1, chunkIndex: 0, isLargeMTU: false,
                frameSeq: frame, packetIndex: UInt16(index), lastPacketIndex: 2,
                rect: ANAQuickDrawRect(x: 0, y: index, width: 4, height: 1),
                rowBytes: 4, endOfFrame: index == 2, depthShift: 0, cursor: .hidden,
                pixelData: Data(count: 4)
            )))
        }
        return screenPictureComplete
    }
}
