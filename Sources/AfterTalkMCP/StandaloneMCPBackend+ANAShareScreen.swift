// StandaloneMCPBackend+ANAShareScreen.swift
// AfterTalkMCP
//
// MCP `ana_share_screen` implementation allowing AI agents and automation clients to:
// 1. Discover available host displays & visible windows (`list_sources: true`).
// 2. Project a PNG/PPM image (`image_path` or `image_base64`), live host display (`source: "display"`),
//    or specific host window (`source: "window"` with `window_id` / `window_title`) onto a Classic Mac
//    OS 8.1–9.2.2 or OS X workstation via authentic ANA 4.0 / ARD 1.x Share Screen
//    (`0x23 sub=4` + `0x03` + `0x05` ARQ) using native real-time streaming capture.

#if !os(WASI)
public import AfterTalkDaemon
import Foundation
public import MCP
import AppleNetworkAssistant

extension StandaloneMCPBackend {

    /// Enumerate capture sources (`listSources == true`) or project a PNG/PPM image, live host
    /// display, or specific host window onto a target Classic Mac via authentic ANA Share Screen
    /// (`0x23 sub=4` + `0x03` + `0x05` ARQ).
    ///
    /// Runs for a bounded `durationSeconds` (default `3.0`s, clamped `0.05...60.0`s) and stops cleanly
    /// via `0x03 sub=0x10` + `0x23 sub=6`, returning negotiated display geometry and transfer stats.
    public func anaShareScreen(
        target: String?,
        anaSessionID: String?,
        source: String?,
        listSources: Bool,
        imagePath: String?,
        imageBase64: String?,
        displayIndex: Int?,
        displayName: String?,
        windowID: String?,
        windowTitle: String?,
        mode: String?,
        fps: Double?,
        durationSeconds: Double,
        scaleToFit: Bool,
        keepSession: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        // Optional source discovery mode — enumerate displays & windows without connecting.
        if listSources {
            let sources = try await ANAHostScreenCapture.listCaptureSources()
            let displayValues: [Value] = sources.displays.map { d in
                .object([
                    "index": .int(d.index),
                    "name": .string(d.name),
                    "native_id": .string(d.nativeID),
                    "width": .int(d.width),
                    "height": .int(d.height),
                    "x": .int(d.x),
                    "y": .int(d.y),
                    "is_primary": .bool(d.isPrimary),
                ])
            }
            let windowValues: [Value] = sources.windows.map { w in
                .object([
                    "id": .string(w.id),
                    "window_id": .int(Int(w.windowID)),
                    "title": .string(w.title),
                    "app_name": .string(w.appName),
                    "display_name": .string(w.displayName),
                    "width": .int(w.width),
                    "height": .int(w.height),
                    "x": .int(w.x),
                    "y": .int(w.y),
                    "display_index": w.displayIndex.map(Value.int) ?? .null,
                ])
            }
            return .object([
                "ok": .bool(true),
                "backend": .string(sources.backend),
                "permission_granted": .bool(sources.permissionGranted),
                "displays": .array(displayValues),
                "windows": .array(windowValues),
            ])
        }

        // Resolve source mode: explicit `source` parameter or inferred from arguments.
        let trimmedImagePath = imagePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedImageB64 = imageBase64?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWindowID = windowID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWindowTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDisplayName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSource = (source ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let effectiveSource: String
        if !normalizedSource.isEmpty {
            guard normalizedSource == "display" || normalizedSource == "window" || normalizedSource == "image" else {
                throw AfterTalkMCPError.invalidArgument(
                    "Unsupported source '\(source ?? "")'. Expected 'display', 'window', or 'image'."
                )
            }
            effectiveSource = normalizedSource
        } else if (trimmedImagePath != nil && !(trimmedImagePath?.isEmpty ?? true))
                    || (trimmedImageB64 != nil && !(trimmedImageB64?.isEmpty ?? true)) {
            effectiveSource = "image"
        } else if (trimmedWindowID != nil && !(trimmedWindowID?.isEmpty ?? true))
                    || (trimmedWindowTitle != nil && !(trimmedWindowTitle?.isEmpty ?? true)) {
            effectiveSource = "window"
        } else {
            effectiveSource = "display"
        }

        let staticImage: ANARGBAImage?
        let captureTarget: ANAHostCaptureTarget?
        let sourceKindLabel: String
        let initialSourceSize: (width: Int, height: Int)?

        switch effectiveSource {
        case "image":
            if let rawPath = trimmedImagePath, !rawPath.isEmpty {
                let loaded = try ANAHostScreenCapture.loadImageFile(at: rawPath)
                staticImage = loaded
                captureTarget = nil
                sourceKindLabel = "image_file"
                initialSourceSize = (loaded.width, loaded.height)
            } else if let b64 = trimmedImageB64, !b64.isEmpty {
                guard let pngData = Data(base64Encoded: b64) else {
                    throw AfterTalkMCPError.invalidArgument("image_base64 is not valid base64")
                }
                let loaded = try ANAHostScreenCapture.decodePNG(pngData)
                staticImage = loaded
                captureTarget = nil
                sourceKindLabel = "image_base64"
                initialSourceSize = (loaded.width, loaded.height)
            } else {
                throw AfterTalkMCPError.invalidArgument("source='image' requires either image_path or image_base64")
            }

        case "window":
            staticImage = nil
            sourceKindLabel = "window"
            let resolvedTarget: ANAHostCaptureTarget
            if let wid = trimmedWindowID, !wid.isEmpty {
                resolvedTarget = .windowID(wid)
            } else if let wtitle = trimmedWindowTitle, !wtitle.isEmpty {
                resolvedTarget = .windowTitle(wtitle)
            } else {
                throw AfterTalkMCPError.invalidArgument("source='window' requires window_id or window_title")
            }
            captureTarget = resolvedTarget
            let sources = try await ANAHostScreenCapture.listCaptureSources()
            if !sources.permissionGranted {
                throw ANAHostCaptureError.permissionDenied(
                    "Grant Screen Recording permission in System Settings > Privacy & Security > Screen Recording."
                )
            }
            let info = try ANAHostScreenCapture.resolveTarget(resolvedTarget, in: sources)
            initialSourceSize = (info.width > 0 && info.height > 0) ? (info.width, info.height) : nil

        default: // "display"
            staticImage = nil
            sourceKindLabel = "display"
            let resolvedTarget: ANAHostCaptureTarget
            if let dname = trimmedDisplayName, !dname.isEmpty {
                resolvedTarget = .displayNamed(dname)
            } else {
                resolvedTarget = .display(index: max(1, displayIndex ?? 1))
            }
            captureTarget = resolvedTarget
            let sources = try await ANAHostScreenCapture.listCaptureSources()
            if !sources.permissionGranted {
                throw ANAHostCaptureError.permissionDenied(
                    "Grant Screen Recording permission in System Settings > Privacy & Security > Screen Recording."
                )
            }
            let info = try ANAHostScreenCapture.resolveTarget(resolvedTarget, in: sources)
            initialSourceSize = (info.width > 0 && info.height > 0) ? (info.width, info.height) : nil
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

        let effectiveFPS = max(0.5, min(30.0, fps ?? (staticImage != nil ? 1.0 : 5.0)))
        let clampedDuration = max(0.05, min(60.0, durationSeconds))
        let durationLimit = Duration.milliseconds(Int((clampedDuration * 1000.0).rounded()))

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
                    sourceSize: initialSourceSize
                )
                do {
                    if let staticImage {
                        _ = try await share.sendFrame(staticImage, forceKeyFrame: true)
                        let deadline = ContinuousClock.now + durationLimit
                        while await share.active && ContinuousClock.now < deadline {
                            let remaining = deadline - ContinuousClock.now
                            let step = remaining < .milliseconds(500) ? remaining : .milliseconds(500)
                            if step > .zero {
                                try? await Task.sleep(for: step)
                            }
                            if await share.active && ContinuousClock.now < deadline {
                                try? await share.sendKeepalive()
                            }
                        }
                    } else if let captureTarget {
                        let captureConfig = ANAHostCaptureConfiguration(
                            target: captureTarget,
                            maxWidth: scaleToFit ? share.targetWidth : nil,
                            maxHeight: scaleToFit ? share.targetHeight : nil,
                            framesPerSecond: effectiveFPS,
                            showsCursor: true,
                            queueDepth: 3
                        )
                        let captureStream = try await ANAHostScreenCapture.startStream(configuration: captureConfig)
                        try await share.stream(from: captureStream, duration: durationLimit)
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
                "source": .string(sourceKindLabel),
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
