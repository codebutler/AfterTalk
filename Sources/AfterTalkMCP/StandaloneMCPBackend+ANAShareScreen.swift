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
import Foundation
public import MCP
import AppleNetworkAssistant

extension StandaloneMCPBackend {

    /// Lists what can be shared (`listSources`), or shows a picture, a screen or a window of this computer on a Mac.
    ///
    /// It ends after `durationSeconds` (0.05 to 60), and returns the size of the Mac's screen and what was sent.
    public func anaShareScreen(_ request: ANAShareScreenRequest) async throws -> Value {
        if request.listSources {
            return Self.describe(try await ANAHostScreenCapture.listCaptureSources())
        }

        let source = try await sharedScreenSource(request)
        let encodingMode = try Self.encodingMode(named: request.mode)
        let effectiveFPS = max(0.5, min(30.0, request.fps ?? (source.isPicture ? 1.0 : 5.0)))
        let clampedDuration = max(0.05, min(60.0, request.durationSeconds))
        let durationLimit = Duration.milliseconds(Int((clampedDuration * 1000.0).rounded()))
        let options = ANAShareScreenOptions(
            mode: encodingMode,
            framesPerSecond: effectiveFPS,
            scaleToFit: request.scaleToFit,
            preserveAspectRatio: true,
            letterbox: true,
            dither8Bit: true
        )

        let shouldPersist = request.keepSession || request.anaSessionID?.isEmpty == false
        return try await withANASession(
            target: request.target,
            anaSessionID: request.anaSessionID,
            transport: request.transport,
            credentials: request.credentials,
            timeoutSeconds: request.timeoutSeconds,
            keepSession: shouldPersist
        ) { managed in
            let share = try await managed.session.startShareScreen(options: options, sourceSize: source.size)
            do {
                switch source.content {
                case .picture(let image):
                    try await Self.show(image, on: share, for: durationLimit)
                case .live(let target):
                    let captureStream = try await ANAHostScreenCapture.startStream(configuration: ANAHostCaptureConfiguration(
                        target: target,
                        maxWidth: request.scaleToFit ? share.targetWidth : nil,
                        maxHeight: request.scaleToFit ? share.targetHeight : nil,
                        framesPerSecond: effectiveFPS,
                        showsCursor: true,
                        queueDepth: 3
                    ))
                    try await share.stream(from: captureStream, duration: durationLimit)
                }
                await share.stop()
            } catch {
                await share.stop()
                throw error
            }
            let finalStats = await share.stats
            return .object([
                "ok": .bool(true),
                "target": .string(managed.target),
                "transport": .string(managed.transportType),
                "ana_session_id": shouldPersist ? .string(managed.id) : .null,
                "source": .string(source.label),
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
        }
    }

    /// Shows one picture until the time is up or the Mac leaves.
    private static func show(_ image: ANARGBAImage, on share: ANAShareScreenSession, for duration: Duration) async throws {
        _ = try await share.sendFrame(image, forceKeyFrame: true)
        let deadline = ContinuousClock.now + duration
        while await share.active && ContinuousClock.now < deadline {
            let step = min(deadline - ContinuousClock.now, .milliseconds(500))
            if step > .zero {
                try? await Task.sleep(for: step)
            }
            if await share.active && ContinuousClock.now < deadline {
                try? await share.sendKeepalive()
            }
        }
    }

    /// What the caller wants to share: the `source` they named, or the one that their other arguments belong to.
    private func sharedScreenSource(_ request: ANAShareScreenRequest) async throws -> SharedScreenSource {
        func given(_ text: String?) -> String? {
            let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }
        let imagePath = given(request.imagePath)
        let imageBase64 = given(request.imageBase64)
        let windowID = given(request.windowID)
        let windowTitle = given(request.windowTitle)

        let kind: String
        if let source = given(request.source)?.lowercased() {
            kind = source
        } else if imagePath != nil || imageBase64 != nil {
            kind = "image"
        } else if windowID != nil || windowTitle != nil {
            kind = "window"
        } else {
            kind = "display"
        }

        switch kind {
        case "image":
            if let imagePath {
                let image = try ANAHostScreenCapture.loadImageFile(at: try resolveLocalPath(imagePath))
                return SharedScreenSource(content: .picture(image), label: "image_file", size: (image.width, image.height))
            }
            guard let imageBase64 else {
                throw AfterTalkMCPError.invalidArgument("source='image' requires either image_path or image_base64")
            }
            guard let data = Data(base64Encoded: imageBase64) else {
                throw AfterTalkMCPError.invalidArgument("image_base64 is not valid base64")
            }
            let image = try ANAHostScreenCapture.decodePNG(data)
            return SharedScreenSource(content: .picture(image), label: "image_base64", size: (image.width, image.height))

        case "window":
            let target: ANAHostCaptureTarget
            if let windowID {
                target = .windowID(windowID)
            } else if let windowTitle {
                target = .windowTitle(windowTitle)
            } else {
                throw AfterTalkMCPError.invalidArgument("source='window' requires window_id or window_title")
            }
            return SharedScreenSource(content: .live(target), label: kind, size: try await Self.captureSize(of: target))

        case "display":
            let target: ANAHostCaptureTarget = given(request.displayName).map { .displayNamed($0) }
                ?? .display(index: max(1, request.displayIndex ?? 1))
            return SharedScreenSource(content: .live(target), label: kind, size: try await Self.captureSize(of: target))

        default:
            throw AfterTalkMCPError.invalidArgument(
                "Unsupported source '\(request.source ?? "")'. Expected 'display', 'window', or 'image'."
            )
        }
    }

    /// The size of a screen or window, or `nil` when the system doesn't say.
    private static func captureSize(of target: ANAHostCaptureTarget) async throws -> (width: Int, height: Int)? {
        let sources = try await ANAHostScreenCapture.listCaptureSources()
        if !sources.permissionGranted {
            throw ANAHostCaptureError.permissionDenied(
                "Grant Screen Recording permission in System Settings > Privacy & Security > Screen Recording."
            )
        }
        let info = try ANAHostScreenCapture.resolveTarget(target, in: sources)
        return (info.width > 0 && info.height > 0) ? (info.width, info.height) : nil
    }

    private static func encodingMode(named mode: String?) throws -> ANAShareScreenEncodingMode {
        switch (mode ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "auto": return .auto
        case "tile", "tile16", "tile16bit": return .tile16Bit
        case "8bit", "classic8", "classic8bit": return .classic8Bit
        case "16bit", "classic16", "classic16bit": return .classic16Bit
        case "32bit", "classic32", "classic32bit": return .classic32Bit
        default:
            throw AfterTalkMCPError.invalidArgument(
                "Unsupported mode '\(mode ?? "")'. Expected auto, tile, 8bit, 16bit, or 32bit."
            )
        }
    }

    private static func describe(_ sources: ANAHostCaptureSources) -> Value {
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
}

/// What `ana_share_screen` shows on a Mac.
private struct SharedScreenSource: Sendable {
    /// A still picture, or this computer's screen as it changes.
    enum Content {
        case picture(ANARGBAImage)
        case live(ANAHostCaptureTarget)
    }

    let content: Content
    /// How the tool's answer names it.
    let label: String
    let size: (width: Int, height: Int)?

    var isPicture: Bool {
        if case .picture = content { true } else { false }
    }
}
#endif
