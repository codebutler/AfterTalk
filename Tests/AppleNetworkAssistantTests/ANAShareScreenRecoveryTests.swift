// ANAShareScreenRecoveryTests.swift
// AppleNetworkAssistantTests
//
// Share Screen and Copy Items when packets are lost, the Mac stops answering, or the user cancels.

import Foundation
import Testing
@testable import AppleNetworkAssistant

/// A Mac with Network Assistant 4, which can lose, delay or keep back its answers.
private actor Mac: ANADatagramTransport {
    nonisolated var transportKind: ANATransportKind { .udpIPv4 }
    nonisolated var maxPayloadSize: Int { 1450 }
    nonisolated let localNetAddress: ANANetAddress = .ipv4(address: 0x7F00_0001, port: 3283)
    var sent: [ANADatagram] = []
    var inbound: [ANADatagram] = []
    var isClosed = false
    var started: ANAScreenShareControl?
    var screen = ANAQuickDrawRect(x: 0, y: 0, width: 320, height: 240)
    func set(screen: ANAQuickDrawRect) { self.screen = screen }
    var lostBatch: UInt32?
    var silent = false
    var copyPackets = 0
    var delay = Duration.zero
    func set(delay d: Duration) { delay = d }
    func probes() -> Int { sent.filter { $0.handlerID == ANAOpcodes.screenData && $0.payload[$0.payload.startIndex + 1] == 4 }.count }
    func set(lost: UInt32?, silent s: Bool) { lostBatch = lost; silent = s }
    func send(_ d: ANADatagram) async throws {
        sent.append(d)
        switch d.handlerID {
        case ANAOpcodes.screenControl:
            guard let c = try? ANAWireCodec.decodeScreenControl(d.payload) else { return }
            if c.subcommandRaw == 9 {
                let s = ANAScreenShareControl(sessionID: 0, subcommandRaw: 0, isBusy: false, bounds: screen, colorDepth: 16, isColor: true)
                inbound.append(ANAWireCodec.makeRPCReplyDatagram(echoedOpcode: ANAOpcodes.screenControl, body: ANAWireCodec.encodeScreenControl(s)))
            } else {
                ok(d)
                // The Mac's window is open (`0x04` with status `0x0010`).
                if c.subcommandRaw == ANAScreenShareSubcommand.startShareScreen.rawValue {
                    started = c
                    let ready = ANAARQPacket(sessionID: c.sessionID, sequence: 0, status: .ack)
                    inbound.append(ANADatagram(
                        handlerID: ANAOpcodes.screenError, payload: ANAWireCodec.encodeARQPacket(ready)
                    ))
                }
            }
        case ANAOpcodes.screenData:
            guard !silent, let p = try? ANAWireCodec.decodeScreenPacket(d.payload) else { return }
            switch p {
            case .legacyRect(_, let sid, _, _, let seq, let i, let last, _, _, _, _, _, _) where i == last: ack(sid, seq)
            case .clutUpdate(let sid, let seq, let i, let last, _, _, _, _) where i == last: ack(sid, seq)
            case .flush(let sid, let seq, _): ack(sid, seq)
            default: break
            }
        case ANAOpcodes.fileTransferData:
            copyPackets += 1
            if [2, 3].contains(d.payload[d.payload.startIndex + 1]) { inbound.append(ANADatagram(handlerID: 0, payload: Data([0, 0x0F, 0, 0, 1]))) }
        case ANAOpcodes.fileTransferStatus, ANAOpcodes.fileTransferStart:
            let probe = d.payload.count < 100
            var a = Data(count: 34)
            ANAWireCodec.writeBE16(&a, at: 0, probe ? 0x3D : 0x3E)
            ANAWireCodec.writeBE16(&a, at: 2, ANAWireCodec.readBE16(d.payload, at: 2))
            ANAWireCodec.writeBE32(&a, at: 12, probe ? ANAWireCodec.readBE32(d.payload, at: 12) : 0)
            ANAWireCodec.writeBE16(&a, at: 20, 0x10)
            inbound.append(ANADatagram(handlerID: ANAOpcodes.fileTransferAck, payload: a))
        default: break
        }
    }
    func ack(_ sid: UInt16, _ seq: UInt32) {
        if seq == lostBatch { return }
        if delay > .zero {
            let answer = ANADatagram(handlerID: ANAOpcodes.screenARQ, payload: ANAWireCodec.encodeARQPacket(ANAARQPacket(sessionID: sid, sequence: seq, status: .ack)))
            Task { try? await Task.sleep(for: delay); inbound.append(answer) }
            return
        }
        inbound.append(ANADatagram(handlerID: ANAOpcodes.screenARQ, payload: ANAWireCodec.encodeARQPacket(ANAARQPacket(sessionID: sid, sequence: seq, status: .ack))))
    }
    func ok(_ d: ANADatagram) {
        inbound.append(ANADatagram(handlerID: 0, payload: Data([UInt8(d.handlerID >> 8), UInt8(d.handlerID & 255), 0, 0])))
    }
    func receive() async throws -> ANADatagram? {
        while inbound.isEmpty, !isClosed, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return inbound.isEmpty ? nil : inbound.removeFirst()
    }
    func close() async { isClosed = true }
}
private func open(_ mac: Mac, tier: ANAAuthTier = .classicANA4) async -> ANASession {
    let session = ANASession(
        endpoint: ANAClientEndpoint(name: "Mac", host: "127.0.0.1"), transport: mac, authTier: tier,
        loginReply: ANALoginReply(), sessionCipher: nil, requestTimeout: .seconds(5)
    )
    await session.startReaderLoop()
    return session
}
private func picture(_ v: UInt8) throws -> ANARGBAImage {
    var px = [UInt8](repeating: 255, count: 320 * 240 * 4)
    for i in 0..<(320 * 240) { px[i * 4] = UInt8(truncatingIfNeeded: i &* 7) &+ v; px[i * 4 + 1] = UInt8(truncatingIfNeeded: i >> 8) &+ v }
    return try ANARGBAImage(width: 320, height: 240, rgba: px)
}

@Suite("Share Screen with a bad connection")
struct ANAShareScreenRecoveryTests {
    private func share(
        with mac: Mac, _ session: ANASession, mode: ANAShareScreenEncodingMode = .classic16Bit,
        timeout: Duration = .seconds(30), size: (width: Int, height: Int) = (320, 240)
    ) async throws -> ANAShareScreenSession {
        try await session.startShareScreen(
            options: ANAShareScreenOptions(mode: mode, acknowledgementTimeout: timeout), sourceSize: size
        )
    }

    @Test("A batch that the Mac never confirmed is sent again, even if it confirmed a later one")
    func lostBatch() async throws {
        let mac = Mac()
        let session = await open(mac)
        let share = try await share(with: mac, session)
        await mac.set(lost: 3, silent: false)
        _ = try await share.sendFrame(picture(1))
        await mac.set(lost: nil, silent: false)
        #expect(try await share.sendFrame(picture(1)) > 0)
        #expect(try await share.sendFrame(picture(1)) == 0)
        await share.stop()
        await session.disconnect()
    }

    @Test("A slow answer is waited for, without asking again or sending twice")
    func slowAnswers() async throws {
        let mac = Mac()
        let session = await open(mac)
        await mac.set(delay: .milliseconds(40))
        let share = try await share(with: mac, session)
        _ = try await share.sendFrame(picture(1))
        #expect(try await share.sendFrame(picture(1)) == 0)
        await share.stop()
        await session.disconnect()
    }

    @Test("A Mac that stops answering ends the session")
    func silentMac() async throws {
        let mac = Mac()
        let session = await open(mac)
        let share = try await share(with: mac, session, timeout: .seconds(1))
        await mac.set(lost: nil, silent: true)
        await #expect(throws: ANAClientError.self) {
            for shade in 0..<20 { _ = try await share.sendFrame(picture(UInt8(shade))) }
        }
        #expect(await !share.active)
        await session.disconnect()
    }

    @Test("One lost answer after a long pause does not end the session")
    func lostAnswerAfterPause() async throws {
        let mac = Mac()
        let session = await open(mac)
        let share = try await share(with: mac, session, timeout: .seconds(3))
        _ = try await share.sendFrame(picture(1))
        try await Task.sleep(for: .milliseconds(3200))
        await mac.set(lost: 3, silent: false)
        _ = try await share.sendFrame(picture(2))
        #expect(await share.active)
        await share.stop()
        await session.disconnect()
    }

    @Test("A closed connection ends the session", .timeLimit(.minutes(1)))
    func closedConnection() async throws {
        let mac = Mac()
        let session = await open(mac)
        let share = try await share(with: mac, session)
        _ = try await share.sendFrame(picture(1))
        await mac.close()
        while await share.active { try await Task.sleep(for: .milliseconds(10)) }
        await session.disconnect()
    }

    @Test("Apple's tile decoder counts only whole tiles in a row, so the picture's width is a multiple of 32")
    func tileWidth() async throws {
        let mac = Mac()
        await mac.set(screen: ANAQuickDrawRect(x: 0, y: 0, width: 1680, height: 1050))
        let session = await open(mac, tier: .ard12DHEX)
        let share = try await share(with: mac, session, mode: .tile16Bit, size: (1680, 1050))
        let bounds = try #require(await mac.started?.bounds)
        #expect(bounds.width == 1664)
        #expect(bounds.height == 1050)
        await share.stop()
        await session.disconnect()
    }

    @Test("A cancelled copy stops")
    func cancelledCopy() async throws {
        let mac = Mac()
        let session = await open(mac)
        let size = 20_000_000
        let copy = Task { try await session.copyItem(ANACopyItem(name: "Big", dataFork: Data(repeating: 7, count: size))) }
        while await mac.copyPackets < 100 { try await Task.sleep(for: .milliseconds(5)) }
        copy.cancel()
        await #expect(throws: (any Error).self) { try await copy.value }
        #expect(await mac.copyPackets < size / 1450 / 2)
        await session.disconnect()
    }

    #if os(Linux)
    /// Programs that only print their arguments, in place of PipeWire's.
    @Test("PipeWire gets --raw when it knows it", arguments: [("  -a, --raw   RAW mode", true), ("  -h, --help", false)])
    func pipeWireArguments(help: String, isRaw: Bool) async throws {
        let program = FileManager.default.temporaryDirectory.appending(path: "pw-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: program) }
        try "#!/bin/sh\nif [ \"$1\" = --help ]; then echo '\(help)'; else echo \"$@\"; fi\n"
            .write(toFile: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program)
        let command = ANAPipeWire.command(program: program, sampleRate: "22050")
        let output = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: command.path)
                process.arguments = command.args
                let pipe = Pipe()
                process.standardOutput = pipe
                try? process.run()
                continuation.resume(returning: String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            }
        }
        #expect(output == (isRaw ? "--raw " : "") + "--format s16 --rate 22050 --channels 1 -\n")
    }
    #endif
}
