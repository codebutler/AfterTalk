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
    private let queryDelay: Duration
    /// What it says about the login (`0x12`): privileges, an error, or nothing.
    private let login: Login
    /// Whether the "OK" to an older command arrives just before the answer about the display.
    private let hasLateReply: Bool

    enum Login { case known, forgotten, silent }

    init(startStatus: Int16 = 0, stopDelay: Duration = .zero, queryDelay: Duration = .zero, login: Login = .known,
         hasLateReply: Bool = false) {
        self.startStatus = startStatus
        self.stopDelay = stopDelay
        self.queryDelay = queryDelay
        self.login = login
        self.hasLateReply = hasLateReply
    }

    /// Sends something without being asked.
    func say(_ datagram: ANADatagram) { inbound.append(datagram) }

    func count(of handlerID: UInt16) -> Int { sent.count { $0.datagram.handlerID == handlerID } }

    /// The subcommands of the screen control requests so far.
    var screenCommands: [UInt16] {
        sent.compactMap {
            $0.datagram.handlerID == ANAOpcodes.screenControl
                ? try? ANAWireCodec.decodeScreenControl($0.datagram.payload).subcommandRaw : nil
        }
    }

    func send(_ datagram: ANADatagram) async throws {
        // Replies take a moment to leave, so a session that doesn't wait for them closes first.
        if datagram.handlerID == ANAOpcodes.rpcReply { try? await Task.sleep(for: .milliseconds(100)) }
        guard !isClosed else { return }
        sent.append((datagram, .now))
        switch datagram.handlerID {
        case ANAOpcodes.statusPoll:
            inbound.append(ANADatagram(handlerID: ANAOpcodes.statusReply, payload: Data(count: ANAConstants.statusReplySize)))
        case ANAOpcodes.systemInfoReport:
            acknowledge(datagram)
            inbound.append(ANADatagram(handlerID: ANAOpcodes.systemInfoReportReply, payload: Data(count: ANAConstants.systemInfoReplySize)))
        case ANAOpcodes.hardDiskReport:
            acknowledge(datagram)
            inbound.append(ANADatagram(handlerID: ANAOpcodes.hardDiskReportReply, payload: Data(count: 6)))
        case ANAOpcodes.screenControl:
            guard let control = try? ANAWireCodec.decodeScreenControl(datagram.payload) else { return }
            if control.subcommandRaw == ANAScreenShareSubcommand.queryDisplay.rawValue {
                try? await Task.sleep(for: queryDelay)
                if hasLateReply { acknowledge(datagram) }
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
        case ANAOpcodes.getPrivileges:
            switch login {
            case .known:
                inbound.append(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: datagram.handlerID, body: Data([0xFF, 0xFF, 0xFF, 0xFF])))
            case .forgotten: acknowledge(datagram, status: ANAStatusCode.unauthenticated.rawValue)
            case .silent: break
            }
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

extension ANASession {
    fileprivate func setCopyWaitLimit(_ limit: Duration) { copyWaitLimit = limit }
    fileprivate func setUnansweredProbes(_ count: Int) { unansweredProbes = count }
}

/// A workstation that takes files, but needs `diskTime` to write what it got before its fourth window.
private actor SlowDiskWorkstation: ANADatagramTransport {
    nonisolated var transportKind: ANATransportKind { .udpIPv4 }
    nonisolated var maxPayloadSize: Int { 1450 }
    nonisolated let localNetAddress: ANANetAddress = .ipv4(address: 0x7F00_0001, port: 3283)

    private var inbound: [ANADatagram] = []
    private var isClosed = false
    private let diskTime: Duration
    private var isReadyAt: ContinuousClock.Instant?

    init(diskTime: Duration) { self.diskTime = diskTime }

    func send(_ datagram: ANADatagram) {
        let payload = datagram.payload
        if datagram.handlerID == ANAOpcodes.fileTransferData {
            // End or abort of the copy
            if [2, 3].contains(payload[payload.startIndex + 1]) {
                inbound.append(ANADatagram(handlerID: 0, payload: Data([0, 0x0F, 0, 0, 1])))
            }
            return
        }
        guard [ANAOpcodes.fileTransferStatus, ANAOpcodes.fileTransferStart].contains(datagram.handlerID) else { return }
        // A short status request asks about one window, a long one about the start of the copy.
        let isProbe = payload.count < 100
        let window = isProbe ? ANAWireCodec.readBE32(payload, at: 12) : 0
        var status: UInt16 = 0x10
        if window == 3 {
            let readyAt = isReadyAt ?? .now + diskTime
            isReadyAt = readyAt
            if .now < readyAt { status = 0x11 }
        }
        var answer = Data(count: 34)
        ANAWireCodec.writeBE16(&answer, at: 0, isProbe ? 0x3D : 0x3E)
        ANAWireCodec.writeBE16(&answer, at: 2, ANAWireCodec.readBE16(payload, at: 2))
        ANAWireCodec.writeBE32(&answer, at: 12, window)
        ANAWireCodec.writeBE16(&answer, at: 20, status)
        inbound.append(ANADatagram(handlerID: ANAOpcodes.fileTransferAck, payload: answer))
    }

    func receive() async throws -> ANADatagram? {
        while inbound.isEmpty, !isClosed, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return inbound.isEmpty ? nil : inbound.removeFirst()
    }

    func close() { isClosed = true }
}

@Suite("Network Assistant sessions with a workstation that misbehaves", .timeLimit(.minutes(1)))
struct ANASessionRecoveryTests {
    private func session(
        _ workstation: ScriptedWorkstation, timeout: Duration = .seconds(2), upkeep: ANASession.Upkeep = .init()
    ) async -> ANASession {
        let session = ANASession(
            endpoint: ANAClientEndpoint(name: "Mac", host: "127.0.0.1"), transport: workstation, authTier: .classicANA4,
            loginReply: ANALoginReply(), sessionCipher: nil, requestTimeout: timeout,
            upkeep: upkeep
        )
        await session.startReaderLoop()
        return session
    }

    private func wait(_ condition: () async -> Bool) async throws {
        while !(await condition()) { try await Task.sleep(for: .milliseconds(5)) }
    }

    private static func legacyPacket(_ index: UInt16, of count: UInt16, frame: UInt32) -> ANADatagram {
        ANADatagram(handlerID: ANAOpcodes.screenData, payload: ANAWireCodec.encodeScreenPacket(.legacyRect(
            subType: 2, sessionID: 0x32, chunkIndex: 0, isLargeMTU: false, frameSeq: frame, packetIndex: index,
            lastPacketIndex: count - 1, rect: ANAQuickDrawRect(x: 0, y: Int(index), width: 4, height: 1),
            rowBytes: 4, endOfFrame: index == count - 1, depthShift: 0, cursor: .hidden, pixelData: Data(count: 4)
        )))
    }

    // MARK: Staying logged in

    @Test("A session without commands tells the workstation that it is still there")
    func keepalive() async throws {
        let workstation = ScriptedWorkstation()
        let session = await session(workstation, upkeep: .init(interval: .milliseconds(10), keepaliveInterval: .milliseconds(20)))
        try await wait { await workstation.count(of: ANAOpcodes.keepalive) >= 3 }
        await session.disconnect()
    }

    @Test("A workstation that no longer knows the login closes the session")
    func forgottenLogin() async throws {
        let session = await session(ScriptedWorkstation(login: .forgotten))
        await #expect(throws: ANAClientError.self) { try await session.getPrivileges() }
        #expect(await session.isClosed)
        let lost = await self.session(ScriptedWorkstation(login: .silent), timeout: .milliseconds(50))
        #expect(await !lost.checkLogin())
        #expect(await lost.isClosed)
        let known = await self.session(ScriptedWorkstation())
        #expect(await known.checkLogin())
        #expect(await !known.isClosed)
        await known.disconnect()
    }

    @Test("An observed screen ends when the workstation is gone, but not because nothing changes")
    func silentScreen() async throws {
        let upkeep = ANASession.Upkeep(interval: .milliseconds(10), screenSilence: .milliseconds(20))
        let gone = await session(ScriptedWorkstation(login: .silent), timeout: .milliseconds(300), upkeep: upkeep)
        for await _ in try await gone.startObserving() {}
        #expect(await gone.isClosed)

        let workstation = ScriptedWorkstation()
        let quiet = await session(workstation, upkeep: upkeep)
        _ = try await quiet.startObserving()
        try await wait { await workstation.count(of: ANAOpcodes.getPrivileges) >= 4 }
        #expect(await quiet.isObserving)
        await quiet.disconnect()
    }

    @Test("New parts of the screen prove that the workstation is there")
    func screenProvesLife() async throws {
        let workstation = ScriptedWorkstation()
        let session = await session(workstation)
        _ = try await session.startObserving()
        await session.setUnansweredProbes(2)
        await workstation.say(Self.legacyPacket(0, of: 1, frame: 1))
        try await wait { await session.unansweredProbes == 0 }
        await session.disconnect()
    }

    @Test("The stream ends when the workstation says that it stops")
    func stoppedByWorkstation() async throws {
        for command in [ANAScreenShareSubcommand.remoteStop, .stopSession] {
            let workstation = ScriptedWorkstation()
            let session = await session(workstation)
            let stream = try await session.startObserving()
            var stop = ANAScreenShareControl.stop(sessionID: 0x32)
            stop.subcommandRaw = command.rawValue
            await workstation.say(ANADatagram(
                handlerID: ANAOpcodes.screenControl, payload: ANAWireCodec.encodeScreenControl(stop)
            ))
            for await _ in stream {}
            #expect(await !session.isObserving)
            #expect(await !session.isClosed)
            await session.disconnect()
        }
    }

    @Test("Lost parts of a palette and of a whole batch are asked for again")
    func lostClassicPackets() async throws {
        let workstation = ScriptedWorkstation()
        let session = await session(workstation)
        _ = try await session.startObserving()
        func answer(to packet: ANAScreenPacket) async throws -> ANAARQPacket {
            let before = await workstation.count(of: ANAOpcodes.screenARQ)
            await workstation.say(ANADatagram(handlerID: ANAOpcodes.screenData, payload: ANAWireCodec.encodeScreenPacket(packet)))
            try await wait { await workstation.count(of: ANAOpcodes.screenARQ) > before }
            let last = await workstation.sent.last { $0.datagram.handlerID == ANAOpcodes.screenARQ }
            return try ANAWireCodec.decodeARQPacket(try #require(last).datagram.payload)
        }
        func palette(_ chunk: UInt16) -> ANAScreenPacket {
            .clutUpdate(
                sessionID: 0x32, frameSeq: 0, chunkIndex: chunk, lastChunkIndex: 1, depth: 8, isColor: true, ctSeed: 0,
                rgbBytes: Data(count: chunk == 0 ? 512 : 256)
            )
        }
        // The first half of the palette is missing, and then arrives.
        #expect(try await answer(to: palette(1)).missingBitmask == 1)
        let complete = try await answer(to: palette(0))
        #expect(complete.missingBitmask == 0 && complete.sequence == 0)
        // Nothing of the next batch arrived but the question whether it did.
        let lost = try await answer(to: .flush(sessionID: 0x32, frameSeq: 1, lastPacketIndex: 2))
        #expect(lost.missingBitmask == 0b111 && lost.sequence == 1)
        // A question about the old batch doesn't bring it back.
        #expect(try await answer(to: .flush(sessionID: 0x32, frameSeq: 0, lastPacketIndex: 1)).missingBitmask == 0)
        await session.disconnect()
    }

    @Test("What a workstation is doing has its right name", arguments: [
        (22, "Installing"), (23, "Installing"), (25, "Verifying Disk"),
    ])
    func activityNames(number: UInt16, name: String) {
        #expect(ANAMachineActivity(rawValue: number).description.hasPrefix(name))
    }

    @Test("A refused screen session is not taken for an open one")
    func refusedStart() async throws {
        let session = await session(ScriptedWorkstation(startStatus: -1))
        await #expect(throws: ANAClientError.self) { _ = try await session.startObserving(controlMode: .controlShared) }
        #expect(await !session.isObserving)
        #expect(await session.screenControlMode == .observe)
        await session.disconnect()
    }

    @Test("A late reply to an older screen command is not taken for the display")
    func lateScreenReply() async throws {
        let session = await session(ScriptedWorkstation(hasLateReply: true))
        #expect(try await session.queryScreenInfo().bounds.width == 64)
        _ = try await session.startObserving()
        #expect(await session.isObserving)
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
        // A request whose answer is late is sent again, which happens when the machine stands still.
        let steps = commands.filter { $0 != ANAScreenShareSubcommand.queryDisplay.rawValue }.reduce(into: [UInt16]()) {
            if $0.last != $1 { $0.append($1) }
        }
        #expect(steps == [1, 3, 1])

        let ended = Task { for await _ in frames {} }
        try await session.stopObserving()
        await ended.value
        await session.disconnect()
    }

    @Test("A screen session stopped while it starts stays stopped", arguments: [false, true])
    func stopDuringStart(isCancelled: Bool) async throws {
        let workstation = ScriptedWorkstation(queryDelay: .milliseconds(200))
        let session = await session(workstation)
        let start = Task { _ = try await session.startObserving() }
        try await wait { await !workstation.screenCommands.isEmpty }
        if isCancelled { start.cancel() } else { try await session.stopObserving() }
        await #expect(throws: (any Error).self) { try await start.value }
        #expect(await !session.isObserving)
        #expect(await !workstation.screenCommands.contains(ANAScreenShareSubcommand.startObserveControl.rawValue))
        await session.disconnect()
    }

    @Test("A screenshot survives that another caller starts the screen again")
    func screenshotDuringRestart() async throws {
        func picture(_ frame: UInt32) -> ANADatagram {
            ANADatagram(handlerID: ANAOpcodes.screenData, payload: ANAWireCodec.encodeScreenPacket(.legacyRect(
                subType: 2, sessionID: 0x32, chunkIndex: 0, isLargeMTU: false, frameSeq: frame, packetIndex: 0,
                lastPacketIndex: 0, rect: ANAQuickDrawRect(x: 0, y: 0, width: 64, height: 64),
                rowBytes: 8, endOfFrame: true, depthShift: 0, cursor: .hidden, pixelData: Data(count: 512)
            )))
        }
        let workstation = ScriptedWorkstation()
        let session = await session(workstation)
        _ = try await session.startObserving()
        for frame in 1...3 { await workstation.say(picture(UInt32(frame))) }
        try await wait { await (session.currentFramebuffer?.generation ?? 0) >= 3 }
        // The picture only settles after the restart, however long the machine takes for it.
        async let capture = session.captureScreenshot(
            timeout: .seconds(20), settleDuration: .seconds(2), keepObserving: true, requestRefresh: true
        )
        try await Task.sleep(for: .milliseconds(100))
        _ = try await session.startObserving(controlMode: .controlShared)
        try await Task.sleep(for: .milliseconds(100))
        await workstation.say(picture(1))
        let screenshot = try await capture
        #expect(screenshot.isComplete)
        #expect(screenshot.framesApplied >= 1)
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

    /// A Mac whose report nobody acknowledged keeps sending it and refuses to share its screen (issue 680).
    @Test("Every report is acknowledged before the session ends")
    func reportsAreAcknowledged() async throws {
        let workstation = ScriptedWorkstation()
        let session = await session(workstation)
        _ = try await session.fetchInventory()
        await session.disconnect()
        let replies = await workstation.sent.map(\.datagram).filter { $0.handlerID == ANAOpcodes.rpcReply }.map(\.payload)
        #expect(replies == [ANAOpcodes.systemInfoReportReply, ANAOpcodes.hardDiskReportReply].map {
            ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: $0, body: Data([0])).payload
        })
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

    private func copy(diskTime: Duration, waitLimit: Duration) async throws -> UInt64 {
        let session = ANASession(
            endpoint: ANAClientEndpoint(name: "Mac", host: "127.0.0.1"),
            transport: SlowDiskWorkstation(diskTime: diskTime), authTier: .classicANA4,
            loginReply: ANALoginReply(), sessionCipher: nil, requestTimeout: .seconds(2)
        )
        await session.startReaderLoop()
        await session.setCopyWaitLimit(waitLimit)
        do {
            let result = try await session.copyItem(ANACopyItem(name: "Big", dataFork: Data(repeating: 7, count: 300_000)))
            await session.disconnect()
            return UInt64(result.totalDataForkBytes)
        } catch {
            await session.disconnect()
            throw error
        }
    }

    @Test("A copy waits for a Mac with a slow disk, but not for ever")
    func slowDisk() async throws {
        #expect(try await copy(diskTime: .seconds(4), waitLimit: .seconds(50)) == 300_000)
        await #expect(throws: ANAClientError.self) { try await copy(diskTime: .seconds(50), waitLimit: .milliseconds(500)) }
    }

    @Test("A very large screen is made smaller without changing its shape", arguments: [
        (5120, 2880, 4096, 2304), (2880, 5120, 2304, 4096), (4096, 4096, 4096, 4096), (1024, 768, 1024, 768),
    ])
    func largeScreen(width: Int, height: Int, expectedWidth: Int, expectedHeight: Int) {
        let size = ANAPixelConverter.computeCaptureSize(sourceWidth: width, sourceHeight: height, maxWidth: nil, maxHeight: nil)
        #expect(size == (expectedWidth, expectedHeight))
    }

    @Test("Impossible sizes and short data are refused or read as nothing")
    func brokenNumbers() throws {
        #expect(ANAWireCodec.readBE16(Data(), at: 0) == 0)
        #expect(ANAWireCodec.readBE32(Data([1, 2, 3]), at: 0) == 0)
        for size in [1e300, .infinity, .nan] as [Double] {
            var payload = Data(count: ANACopyConstants.classicStartPayloadSize)
            withUnsafeBytes(of: size.bitPattern.bigEndian) { payload.replaceSubrange(0x16..<0x1E, with: $0) }
            #expect(throws: ANAWireError.self) { try ANACopyWireCodec.decodeSessionStart(payload) }
        }
    }
}
