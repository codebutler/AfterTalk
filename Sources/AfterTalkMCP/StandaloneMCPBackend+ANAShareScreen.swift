// StandaloneMCPBackend+ANAShareScreen.swift
// AfterTalkMCP
//
// MCP `ana_share_screen` implementation allowing AI agents and automation clients to project
// a PNG image (file path or base64) or host display onto a Classic Mac OS 8.1–9.2.2 or OS X
// workstation via authentic ANA 4.0 / ARD 1.x Share Screen (`0x23 sub=4` + `0x03` + `0x05` ARQ).

#if !os(WASI)
import Foundation
public import MCP
import AppleNetworkAssistant

extension StandaloneMCPBackend {

    /// Project a PNG image (`imagePath` or `imageBase64`) or live host display (`displayIndex`)
    /// onto a target Classic Mac via authentic ANA Share Screen (`0x23 sub=4` + `0x03`).
    ///
    /// Runs for a bounded `durationSeconds` (default `3.0`s, clamped `0.1...60.0`s) and stops cleanly
    /// via `0x03 sub=0x10` + `0x23 sub=6`, returning negotiated display geometry and transfer stats.
    public func anaShareScreen(
        target: String?,
        anaSessionID: String?,
        imagePath: String?,
        imageBase64: String?,
        displayIndex: Int?,
        mode: String?,
        fps: Double?,
        durationSeconds: Double,
        scaleToFit: Bool,
        keepSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        // Resolve source frame (PNG file, base64 PNG, or host display capture).
        let staticImage: ANARGBAImage?
        let sourceKind: String
        if let rawPath = imagePath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty {
            staticImage = try ANAHostScreenCapture.loadImageFile(at: rawPath)
            sourceKind = "image_file"
        } else if let b64 = imageBase64?.trimmingCharacters(in: .whitespacesAndNewlines), !b64.isEmpty {
            guard let pngData = Data(base64Encoded: b64) else {
                throw AfterTalkMCPError.invalidArgument("image_base64 is not valid base64")
            }
            staticImage = try ANAHostScreenCapture.decodePNG(pngData)
            sourceKind = "image_base64"
        } else {
            staticImage = nil
            sourceKind = "display"
        }

        let encodingMode: ANAShareScreenEncodingMode
        switch (mode ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "auto": encodingMode = .auto
        case "tile", "tile16", "tile16bit": encodingMode = .tile16Bit
        case "8bit", "classic8", "classic8bit": encodingMode = .classic8Bit
        case "16bit", "classic16", "classic16bit": encodingMode = .classic16Bit
        case "32bit", "classic32", "classic32bit": encodingMode = .classic32Bit
        default:
            throw AfterTalkMCPError.invalidArgument(
                "Unsupported mode '\(mode ?? "")'. Expected auto, tile, 8bit, 16bit, or 32bit."
            )
        }

        let effectiveFPS = max(0.5, min(30.0, fps ?? (staticImage != nil ? 1.0 : 2.0)))
        let clampedDuration = max(0.05, min(60.0, durationSeconds))
        let effectiveDisplay = max(1, displayIndex ?? 1)

        let firstImage: ANARGBAImage
        if let staticImage {
            firstImage = staticImage
        } else {
            firstImage = try await ANAHostScreenCapture.captureDisplay(displayIndex: effectiveDisplay)
        }

        let shouldPersist = keepSession || (anaSessionID != nil && !(anaSessionID?.isEmpty ?? true))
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
            let options = ANAShareScreenOptions(
                mode: encodingMode,
                framesPerSecond: effectiveFPS,
                scaleToFit: scaleToFit,
                preserveAspectRatio: true,
                letterbox: true,
                dither8Bit: true
            )

            let finalStats: ANAShareScreenStats = try await coordinator.withExclusiveAccess(for: machineKey) {
                let share = try await managed.session.startShareScreen(
                    options: options,
                    sourceSize: (firstImage.width, firstImage.height)
                )
                do {
                    _ = try await share.sendFrame(firstImage, forceKeyFrame: true)
                    let deadline = ContinuousClock.now + .milliseconds(Int((clampedDuration * 1000.0).rounded()))
                    let frameStep = Duration.milliseconds(max(33, Int((1000.0 / effectiveFPS).rounded())))

                    while await share.active && ContinuousClock.now < deadline {
                        let remaining = deadline - ContinuousClock.now
                        let sleepStep = remaining < frameStep ? remaining : frameStep
                        if sleepStep > .zero {
                            try? await Task.sleep(for: sleepStep)
                        }
                        guard await share.active, ContinuousClock.now < deadline else { break }
                        if staticImage == nil {
                            let nextFrame = try await ANAHostScreenCapture.captureDisplay(displayIndex: effectiveDisplay)
                            _ = try await share.sendFrame(nextFrame)
                        } else {
                            try? await share.sendKeepalive()
                        }
                    }
                    await share.stop()
                    return await share.stats
                } catch {
                    await share.stop()
                    throw error
                }
            }

            if createdTemporary {
                await managed.session.disconnect()
            }

            return .object([
                "ok": .bool(true),
                "target": .string(managed.target),
                "transport": .string(managed.transportType),
                "ana_session_id": shouldPersist ? .string(managed.id) : .null,
                "source": .string(sourceKind),
                "session_id": .int(Int(finalStats.sessionID)),
                "encoding_mode": .string(finalStats.encodingMode),
                "target_width": .int(finalStats.targetWidth),
                "target_height": .int(finalStats.targetHeight),
                "client_display_width": .int(finalStats.clientDisplayWidth),
                "client_display_height": .int(finalStats.clientDisplayHeight),
                "client_color_depth": .int(Int(finalStats.clientColorDepth)),
                "frames_sent": .int(finalStats.framesSent),
                "packets_sent": .int(finalStats.packetsSent),
                "bytes_sent": .int(finalStats.bytesSent),
                "dirty_regions_encoded": .int(finalStats.dirtyRegionsEncoded),
                "cache_hits": .int(finalStats.cacheHits),
                "acks_received": .int(finalStats.acksReceived),
                "nacks_received": .int(finalStats.nacksReceived),
                "retransmissions": .int(finalStats.retransmissions),
                "client_left": .bool(finalStats.clientLeft),
                "duration_seconds": .double(clampedDuration),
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
