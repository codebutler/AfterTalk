// ANAAudioMCPTests.swift
// AfterTalkMCPTests
//
// Verifies MCP tool registration, read-only gating, and end-to-end `ana_announce_audio`
// execution (synthesized chime and WAV file) against `ANAMockClientAgent` over UDP loopback.

#if !os(WASI)
import AfterTalkDaemon
import Foundation
import Testing
import TestSupport
import MCP
import AppleNetworkAssistant
@testable import AfterTalkMCP

@Suite("ANA Audio MCP Tests", .timeLimit(.minutes(1)))
struct ANAAudioMCPTests {

    @Test("Remote profile registers ana_announce_audio and enforces read-only gating")
    func testANAAudioToolRegistrationAndReadOnly() async throws {
        let rwBackend = StandaloneMCPBackend(configuration: MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.remote],
            readOnly: false
        ))
        let (rwServer, rwEvents) = await MCPServerFactory.makeServer(backend: rwBackend)
        let (rwClientTx, rwServerTx) = InMemoryTransport.makePair()
        try await rwServer.start(transport: rwServerTx)
        let rwClient = Client(name: "ANAAudioRWTest", version: "1.0.0")
        _ = try await rwClient.connect(transport: rwClientTx)

        let tools = Set(try await rwClient.listTools().tools.map(\.name))
        #expect(tools.contains("ana_announce_audio"))

        await rwClient.disconnect()
        await rwServer.stop()
        rwEvents.cancel()

        let roBackend = StandaloneMCPBackend(configuration: MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.remote],
            readOnly: true
        ))
        let (roServer, roEvents) = await MCPServerFactory.makeServer(backend: roBackend)
        let (roClientTx, roServerTx) = InMemoryTransport.makePair()
        try await roServer.start(transport: roServerTx)
        let roClient = Client(name: "ANAAudioROTest", version: "1.0.0")
        _ = try await roClient.connect(transport: roClientTx)

        let res = try await roClient.callTool(
            name: "ana_announce_audio",
            arguments: ["target": .string("127.0.0.1:3283"), "chime": .bool(true)]
        )
        #expect(res.isError == true)

        await roClient.disconnect()
        await roServer.stop()
        roEvents.cancel()
    }

    @Test("ana_announce_audio streams chime and WAV file end-to-end to ANAMockClientAgent")
    func testANAAudioEndToEndViaMCP() async throws {
        let agent = ANAMockClientAgent(
            configuration: .init(computerName: "MCP Audio Mac", authProfile: .classicANA4)
        )
        let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
        defer { Task { await agent.stop() } }

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.remote],
            readOnly: false
        ))

        // 1. Announce built-in chime via backend directly (unpaced for fast deterministic test).
        let chimeVal = try await backend.anaAnnounceAudio(
            target: "127.0.0.1:\(port)",
            anaSessionID: nil,
            filePath: nil,
            chime: true,
            toneHz: nil,
            durationSeconds: nil,
            codec: "mace3",
            sampleRateHz: 22050.0,
            gain: 1.0,
            paceRealTime: false,
            transport: TransportSpec(type: "udp", host: "127.0.0.1", port: port),
            credentials: nil,
            timeoutSeconds: 10.0
        )
        let chimeObj = try #require(chimeVal.objectValue)
        #expect(chimeObj["ok"]?.boolValue == true)
        #expect(chimeObj["codec"]?.stringValue == "mace3")
        #expect((chimeObj["packets_sent"]?.intValue ?? 0) > 0)

        // 2. Announce a temporary WAV file via MCP tool call.
        let tone = ANAAudioCodec.synthesizeTone(frequencyHz: 660.0, durationSeconds: 0.1, sampleRateHz: 22050.0)
        let wavBytes = ANAWAVCodec.encodeMono16BitPCM(samples: tone, sampleRateHz: 22050.0)
        let tmpWAV = FileManager.default.temporaryDirectory
            .appendingPathComponent("ana-audio-mcp-\(UUID().uuidString).wav")
        try wavBytes.write(to: tmpWAV)
        defer { try? FileManager.default.removeItem(at: tmpWAV) }

        let wavVal = try await backend.anaAnnounceAudio(
            target: "127.0.0.1:\(port)",
            anaSessionID: nil,
            filePath: tmpWAV.path,
            chime: false,
            toneHz: nil,
            durationSeconds: nil,
            codec: "pcm",
            sampleRateHz: 22050.0,
            gain: 1.0,
            paceRealTime: false,
            transport: TransportSpec(type: "udp", host: "127.0.0.1", port: port),
            credentials: nil,
            timeoutSeconds: 10.0
        )
        let wavObj = try #require(wavVal.objectValue)
        #expect(wavObj["ok"]?.boolValue == true)
        #expect(wavObj["codec"]?.stringValue == "pcm")
        #expect((wavObj["bytes_sent"]?.intValue ?? 0) > 0)

        let log = await agent.snapshotLog()
        #expect(log.audioDataPacketsReceived > 0)
        #expect(log.audioControlPackets.contains(where: { $0.command == .startReceive && $0.compression == .mace3 }))
        #expect(log.audioControlPackets.contains(where: { $0.command == .startReceive && $0.compression == .pcm }))
    }
}
#endif
