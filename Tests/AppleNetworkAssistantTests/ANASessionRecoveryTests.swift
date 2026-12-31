// What a session does when the workstation refuses, answers late, or stops answering.

import Foundation
import Testing
import TestSupport
@testable import AppleNetworkAssistant

/// A workstation that answers screen requests as told and records every datagram.
private actor ScriptedWorkstation: ANADatagramTransport {
    nonisolated var transportKind: ANATransportKind { .udpIPv4 }
    nonisolated var maxPayloadSize: Int { 1450 }
    nonisolated let localNetAddress: ANANetAddress = .ipv4(address: 0x7F00_0001, port: 3283)

    private(set) var sent: [(datagram: ANADatagram, time: ContinuousClock.Instant)] = []
    private var inbound: [ANADatagram] = []
    private var isClosed = false
    private let startStatus: Int16
    private let stopDelay: Duration

    init(startStatus: Int16 = 0, stopDelay: Duration = .zero) {
        self.startStatus = startStatus
        self.stopDelay = stopDelay
    }

    /// The subcommands of the screen control requests so far.
    var screenCommands: [UInt16] {
        sent.compactMap {
            $0.datagram.handlerID == ANAOpcodes.screenControl
                ? try? ANAWireCodec.decodeScreenControl($0.datagram.payload).subcommandRaw : nil
        }
    }

    func send(_ datagram: ANADatagram) async throws {
        sent.append((datagram, .now))
        switch datagram.handlerID {
        case ANAOpcodes.screenControl:
            guard let control = try? ANAWireCodec.decodeScreenControl(datagram.payload) else { return }
            if control.subcommandRaw == ANAScreenShareSubcommand.queryDisplay.rawValue {
                let screen = ANAScreenShareControl(
                    sessionID: 0, subcommandRaw: 0, isBusy: false,
                    bounds: ANAQuickDrawRect(x: 0, y: 0, width: 64, height: 64), colorDepth: 16, isColor: true
                )
                inbound.append(ANAWireCodec.makeRPCReplyDatagram(
                    echoedOpcode: ANAOpcodes.screenControl, body: ANAWireCodec.encodeScreenControl(screen)
                ))
            } else if control.subcommandRaw == 1 {
                acknowledge(datagram, status: startStatus)
            } else if control.subcommandRaw == 3, stopDelay > .zero {
                Task {
                    try? await Task.sleep(for: stopDelay)
                    acknowledge(datagram)
                }
            } else {
                acknowledge(datagram)
            }
        case ANAOpcodes.textChatAdmin:
            if datagram.payload.first == 1 { acknowledge(datagram) }
        default:
            break
        }
    }

    private func acknowledge(_ datagram: ANADatagram, status: Int16 = 0) {
        let bytes = [datagram.handlerID, UInt16(bitPattern: status)].flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        inbound.append(ANADatagram(handlerID: 0, payload: Data(bytes)))
    }

    func receive() async throws -> ANADatagram? {
        while inbound.isEmpty, !isClosed, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return inbound.isEmpty ? nil : inbound.removeFirst()
    }

    func close() async { isClosed = true }
}

@Suite("Network Assistant sessions with a workstation that misbehaves", .timeLimit(.minutes(1)))
struct ANASessionRecoveryTests {
    private func session(_ workstation: ScriptedWorkstation) async -> ANASession {
        let session = ANASession(
            endpoint: ANAClientEndpoint(name: "Mac", host: "127.0.0.1"), transport: workstation, authTier: .classicANA4,
            loginReply: ANALoginReply(), sessionCipher: nil, requestTimeout: .seconds(2)
        )
        await session.startReaderLoop()
        return session
    }

    @Test("A refused screen session is not taken for an open one")
    func refusedStart() async throws {
        let session = await session(ScriptedWorkstation(startStatus: -1))
        await #expect(throws: ANAClientError.self) { _ = try await session.startObserving(controlMode: .controlShared) }
        #expect(await !session.isObserving)
        #expect(await session.screenControlMode == .observe)
        await session.disconnect()
    }

    @Test("A screen session opened during a stop stays open")
    func reopenDuringStop() async throws {
        let workstation = ScriptedWorkstation(stopDelay: .milliseconds(200))
        let session = await session(workstation)
        _ = try await session.startObserving(controlMode: .controlShared)
        async let firstStop: Void = session.stopObserving()
        try await Task.sleep(for: .milliseconds(50))
        async let secondStop: Void = session.stopObserving()
        let frames = try await session.startObserving()
        _ = try await (firstStop, secondStop)
        #expect(await session.isObserving)
        let commands = await workstation.screenCommands
        #expect(commands.filter { $0 != ANAScreenShareSubcommand.queryDisplay.rawValue } == [1, 3, 1])

        let ended = Task { for await _ in frames {} }
        try await session.stopObserving()
        await ended.value
        await session.disconnect()
    }

    @Test("Text with a character that has no key types nothing, and Windows line endings work")
    func typing() async throws {
        let workstation = ScriptedWorkstation()
        let session = await session(workstation)
        _ = try await session.startObserving(controlMode: .controlShared)
        let before = await workstation.sent.count
        await #expect(throws: ANAClientError.self) { try await session.typeText("ab\u{4E2D}", interKeyDelay: .zero) }
        #expect(await workstation.sent.count == before)
        #expect(try await session.typeText("ab\r\ncd", interKeyDelay: .zero) == 5)
        await session.disconnect()
    }

    @Test("Chat packets leave the workstation time to read each one")
    func chatPacing() async throws {
        let workstation = ScriptedWorkstation()
        let session = await session(workstation)
        let chat = try await session.startTextChat(keepaliveInterval: .seconds(60), peerTimeout: .seconds(60))
        try await chat.sendMessage("one\ntwo")
        try await chat.sendMessage("three")
        let times = await workstation.sent
            .filter { $0.datagram.handlerID == ANAOpcodes.textChatAdmin && $0.datagram.payload.first == 3 }
            .map(\.time)
        #expect(times.count == 5)
        #expect(zip(times, times.dropFirst()).allSatisfy { $1 - $0 >= .milliseconds(39) })
        await session.disconnect()
    }

    @Test("A Mac that refuses reports still has an inventory with its status")
    func inventoryWithoutReports() async throws {
        let agent = ANAMockClientAgent(configuration: .init(
            computerName: "Restricted Mac", password: "xyzzy", privileges: [.enabled, .observeControlLock]
        ))
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        let session = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, username: "admin", password: "xyzzy")
        let inventory = try await session.fetchInventory()
        #expect(inventory.computerName == "Restricted Mac")
        await session.disconnect()
        await agent.stop()
    }

    @Test("A screenshot obeys a limit for one side only")
    func oneSidedLimit() async throws {
        let agent = ANAMockClientAgent(configuration: .init(computerName: "Mac", password: "xyzzy", screenWidth: 320, screenHeight: 256))
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        let session = try await ANAClient.connectUDP(host: "127.0.0.1", port: port, username: "admin", password: "xyzzy")
        let shot = try await session.captureScreenshot(maxWidth: 160)
        #expect((shot.outputWidth, shot.outputHeight) == (160, 128))
        await session.disconnect()
        await agent.stop()
    }

    @Test("Sharing sends the whole picture again after a part of it was lost")
    func lostBatch() async throws {
        let workstation = ScriptedWorkstation()
        let session = await session(workstation)
        let share = try await session.startShareScreen(
            options: ANAShareScreenOptions(mode: .classic16Bit), sourceSize: (64, 64)
        )
        let image = try ANARGBAImage(width: 64, height: 64, rgba: [UInt8](repeating: 0x40, count: 64 * 64 * 4))
        let first = try await share.sendFrame(image)
        #expect(first > 0)
        // Nothing changed, but nobody confirmed the first picture.
        #expect(try await share.sendFrame(image) == first)
        await share.stop()
        await share.stop()
        #expect(await workstation.screenCommands.filter { $0 == ANAScreenShareSubcommand.remoteStop.rawValue }.count == 1)
        await session.disconnect()
    }

    @Test("Logging out ends a shared screen without waiting for an answer")
    func shareEndsOnDisconnect() async throws {
        let workstation = ScriptedWorkstation()
        let session = await session(workstation)
        _ = try await session.startShareScreen(options: ANAShareScreenOptions(mode: .classic16Bit), sourceSize: (64, 64))
        await session.disconnect()
        #expect(await workstation.screenCommands.last == ANAScreenShareSubcommand.remoteStop.rawValue)
    }

    @Test("Dates are the Mac's local time")
    func localTime() throws {
        let zone = try #require(TimeZone(secondsFromGMT: -5 * 3600))
        let date = Date(timeIntervalSince1970: 0)
        let greenwich = ANACopyItem.macTimestamp(from: date, timeZone: .gmt)
        #expect(greenwich == 2_082_844_800)
        #expect(ANACopyItem.macTimestamp(from: date, timeZone: zone) == greenwich - 5 * 3600)
    }

    // MARK: Screen capture on Linux

    @Test("Pictures of scaled displays respect the size limit")
    func grimScale() {
        // A 3840 x 2160 display with everything doubled is 1920 x 1080 to the compositor.
        let display = ANAHostDisplay(index: 1, name: "DP-1", width: 3840, height: 2160, scale: 2)
        let whole = ANAResolvedCaptureTarget(display: display, width: 3840, height: 2160, label: "DP-1")
        #expect(ANALinuxCaptureParser.grimScale(for: whole, maxWidth: 960, maxHeight: 540) == 0.5)
        #expect(ANALinuxCaptureParser.grimScale(for: whole, maxWidth: 3840, maxHeight: 2160) == 2)
        #expect(ANALinuxCaptureParser.grimScale(for: whole, maxWidth: nil, maxHeight: nil) == nil)
        let window = ANAHostWindow(id: "1", title: "Notes", appName: "Notes", width: 800, height: 600)
        let small = ANAResolvedCaptureTarget(display: display, window: window, width: 800, height: 600, label: "Notes")
        #expect(ANALinuxCaptureParser.grimScale(for: small, maxWidth: 1024, maxHeight: 768) == 1)
    }

    @Test("Only the part of a window that is on the screen is captured")
    func windowOffScreen() {
        let displays = [ANAHostDisplay(index: 1, name: "HDMI-1", width: 1000, height: 800)]
        func visible(x: Int, y: Int) -> ANAHostWindow? {
            let window = ANAHostWindow(id: "1", title: "Notes", appName: "Notes", x: x, y: y, width: 400, height: 300)
            return ANALinuxCaptureParser.visiblePart(
                of: ANAResolvedCaptureTarget(window: window, width: 400, height: 300, label: "Notes"), displays: displays
            )?.window
        }
        #expect(visible(x: 10, y: 20).map { [$0.x, $0.y, $0.width, $0.height] } == [10, 20, 400, 300])
        #expect(visible(x: -100, y: 700).map { [$0.x, $0.y, $0.width, $0.height] } == [0, 700, 300, 100])
        #expect(visible(x: 1000, y: 0) == nil)
    }
}
