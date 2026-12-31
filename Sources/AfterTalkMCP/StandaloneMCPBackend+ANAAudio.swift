// StandaloneMCPBackend+ANAAudio.swift
// AfterTalkMCP
//
// MCP backend implementation for `ana_announce_audio`: authentic Apple Network Assistant 4.0
// one-way Audio Announce (`0x0032 cmd=1` / `0x0033`) and optional status query (`0x0032 cmd=8`)
// over AppleTalk DDP (`0x27`/`0xAF`) and IPv4 UDP (`3283`).

#if !os(WASI)
public import AfterTalkDaemon
import Foundation
public import MCP
import AppleNetworkAssistant

extension StandaloneMCPBackend {

    /// Announce a `.wav` audio file, synthesized sine tone, or two-note Classic Mac attention
    /// chime to a remote Classic Mac's speaker over ANA 4.0 (`0x0032` / `0x0033`).
    public func anaAnnounceAudio(
        target: String?,
        anaSessionID: String?,
        filePath: String?,
        chime: Bool,
        toneHz: Double?,
        durationSeconds: Double?,
        codec: String?,
        sampleRateHz: Double?,
        gain: Double?,
        paceRealTime: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        let compression: ANAAudioCompression
        if let rawCodec = codec, !rawCodec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsed = ANAAudioCompression.parse(rawCodec) else {
                throw AfterTalkMCPError.invalidArgument(
                    "Invalid 'codec' '\(rawCodec)'. Expected 'pcm', 'mace3', or 'mace6'."
                )
            }
            compression = parsed
        } else {
            compression = .mace3
        }

        let rate = max(8000.0, min(44100.0, sampleRateHz ?? 22050.0))
        let config = ANAAudioConfiguration(
            compression: compression,
            sampleRateFixed: ANAAudioConstants.fixedSampleRate(fromHz: rate),
            gain: Float(max(0.0, min(2.0, gain ?? 1.0))),
            paceRealTime: paceRealTime
        )

        // Load WAV file up front before acquiring the remote session so invalid paths fail fast.
        let wavData: Data?
        let sourceKind: String
        if let filePath, !filePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = try resolveLocalPath(filePath)
            let url = URL(fileURLWithPath: expanded)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw AfterTalkMCPError.invalidArgument("Audio WAV file not found at '\(expanded)'.")
            }
            wavData = try Data(contentsOf: url)
            sourceKind = "wav:\(url.lastPathComponent)"
        } else if let toneHz {
            guard toneHz.isFinite, (1.0...22_050.0).contains(toneHz) else {
                throw AfterTalkMCPError.invalidArgument("'tone_hz' must be between 1 and 22050.")
            }
            wavData = nil
            sourceKind = "tone:\(Int(toneHz.rounded()))Hz"
        } else {
            wavData = nil
            sourceKind = chime ? "chime" : "chime"
        }

        let shouldPersist = (anaSessionID != nil && !anaSessionID!.isEmpty)
        let (managed, createdTemporary) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds,
            keepSession: shouldPersist
        )

        do {
            let machineKey = "ana:\(managed.target)"
            let stats: ANAAudioSessionStats = try await coordinator.withExclusiveAccess(for: machineKey) {
                if let wavData {
                    return try await managed.session.announceWAVData(wavData, config: config)
                } else if let toneHz {
                    return try await managed.session.announceTone(
                        frequencyHz: max(80.0, min(8000.0, toneHz)),
                        durationSeconds: max(0.05, min(30.0, durationSeconds ?? 0.75)),
                        chime: false,
                        config: config
                    )
                } else {
                    return try await managed.session.announceTone(
                        chime: true,
                        config: config
                    )
                }
            }
            if createdTemporary {
                await managed.session.disconnect()
            }

            return .object([
                "ok": .bool(true),
                "target": .string(managed.target),
                "transport": .string(managed.transportType),
                "source": .string(sourceKind),
                "mode": .string(stats.mode),
                "codec": .string(stats.codec),
                "sample_rate_hz": .double(stats.sampleRateHz),
                "packets_sent": .int(stats.packetsSent),
                "bytes_sent": .int(stats.bytesSent),
                "duration_seconds": .double((stats.durationSeconds * 1000.0).rounded() / 1000.0),
            ])
        } catch {
            if createdTemporary {
                await managed.session.disconnect()
            }
            throw error
        }
    }
}
#endif
