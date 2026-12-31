// LiveAudioTests.swift
// AfterTalkGUITests

import AppleTalkCore
@testable import AppleNetworkAssistant
import Foundation
import Testing
@testable import AfterTalkGUI

/// A workstation that accepts every audio request, but answers "stop" only once told to.
private actor FakeWorkstation: ANADatagramTransport {
    nonisolated let transportKind = ANATransportKind.udpIPv4
    nonisolated let maxPayloadSize = 1450
    nonisolated let localNetAddress = ANANetAddress.empty

    private let incoming = AsyncStream<ANADatagram>.makeStream()
    private var heldReplies: [ANADatagram] = []
    private var answersStop = false

    var isAskedToStop: Bool { !heldReplies.isEmpty }

    func answerStop() {
        answersStop = true
        for reply in heldReplies { incoming.continuation.yield(reply) }
        heldReplies = []
    }

    func send(_ datagram: ANADatagram) async throws {
        guard datagram.handlerID == ANAOpcodes.audioControl else { return }
        let opcode = datagram.handlerID
        let reply = ANADatagram(
            handlerID: ANAOpcodes.rpcReply, payload: Data([UInt8(opcode >> 8), UInt8(opcode & 0xFF), 0, 0])
        )
        if try ANAAudioControlPacket.decode(datagram.payload).command == .stop && !answersStop {
            heldReplies.append(reply)
        } else {
            incoming.continuation.yield(reply)
        }
    }

    func receive() async throws -> ANADatagram? {
        for await datagram in incoming.stream { return datagram }
        return nil
    }

    func close() async { incoming.continuation.finish() }
}

@MainActor
private final class FakeDevices: LiveAudioDevices {
    private var microphone: AsyncStream<[Float]>.Continuation?
    private(set) var isPlaying = false
    var isCapturing: Bool { microphone != nil }
    var captureRequestStatus: String? { nil }
    var captureError: String? { nil }

    func startCapture(sampleRateHz: Double) async throws -> AsyncStream<[Float]> {
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        microphone = continuation
        return stream
    }
    func stopCapture() {
        microphone?.finish()
        microphone = nil
    }
    func startPlayback(sampleRateHz: Double) -> Bool {
        isPlaying = true
        return true
    }
    func play(_ samples: [Float], sampleRateHz: Double) {}
    func stopPlayback() { isPlaying = false }
}

@MainActor
@Suite("Live audio")
struct LiveAudioTests {
    @Test("A stream that is still ending leaves the next stream's devices on", arguments: [Int32(0), 1])
    func restartWhileStopping(mode: Int32) async throws {
        let isTalk = mode == 1
        let ana = ANAService()
        let (first, second) = (FakeWorkstation(), FakeWorkstation())
        ana.machines = [await machine("First", first), await machine("Second", second)]
        let devices = FakeDevices()
        let audio = ANAAudioController(devices: devices)
        audio.modeIndex = mode
        audio.sourceIndex = 2

        audio.targetMachineID = ana.machines[0].id
        audio.start(using: ana, useHelper: false)
        try await wait { devices.isCapturing && devices.isPlaying == isTalk && audio.statusLine.contains("First") }
        // An announcement tells the workstation to stop only after its first 40 ms.
        try await wait { !audio.statusLine.hasSuffix("(mace3)...") }
        let ending = try #require(audio.streamTask)
        audio.stop()
        #expect(!devices.isCapturing && !devices.isPlaying)
        try await wait { await first.isAskedToStop }

        audio.targetMachineID = ana.machines[1].id
        audio.start(using: ana, useHelper: false)
        try await wait { devices.isCapturing && devices.isPlaying == isTalk }
        await first.answerStop()
        await ending.value

        #expect(devices.isCapturing)
        #expect(devices.isPlaying == isTalk)
        #expect(audio.isStreaming)

        await second.answerStop()
        let last = try #require(audio.streamTask)
        audio.stop()
        await last.value
        #expect(!devices.isCapturing && !devices.isPlaying)
    }

    private func machine(_ name: String, _ transport: FakeWorkstation) async -> ANALabMachine {
        let endpoint = ANAClientEndpoint(name: name, host: "192.0.2.1")
        let session = ANASession(
            endpoint: endpoint, transport: transport, authTier: .classicANA4, loginReply: ANALoginReply(),
            sessionCipher: nil, requestTimeout: .seconds(60)
        )
        await session.startReaderLoop()
        let machine = ANALabMachine(endpoint: endpoint)
        machine.activeSession = session
        return machine
    }

    private func wait(until condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await condition()) {
            try #require(ContinuousClock.now < deadline, "Nothing happened for 20 seconds")
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
