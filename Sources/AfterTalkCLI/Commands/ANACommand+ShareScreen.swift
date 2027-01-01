// ANACommand+ShareScreen.swift
// AfterTalkCLI
//
// `aft ana share-screen` subcommand implementing authentic Apple Network Assistant 4.0 /
// ARD 1.0–1.2 Share Screen (`0x23 sub=9` -> `0x23 sub=4` -> `0x03` tile/rect/CLUT streaming +
// `0x05` ARQ -> `0x03 sub=0x10` & `0x23 sub=6` stop) over AppleTalk DDP (`0x27`) or UDP `3283`.
//
// Uses fast native real-time streaming capture (`ScreenCaptureKit` on macOS, Wayland `grim`
// PPM / X11 persistent `ffmpeg x11grab` on Linux) with real display & window selection.

import ArgumentParser
import Foundation
import AppleNetworkAssistant

extension ANACommand {
    /// Wire encoding mode option for `aft ana share-screen`.
    enum ShareScreenModeArg: String, ExpressibleByArgument, CaseIterable {
        case auto
        case tile
        case bit8 = "8bit"
        case bit16 = "16bit"
        case bit32 = "32bit"

        var encodingMode: ANAShareScreenEncodingMode {
            switch self {
            case .auto: return .auto
            case .tile: return .tile16Bit
            case .bit8: return .classic8Bit
            case .bit16: return .classic16Bit
            case .bit32: return .classic32Bit
            }
        }
    }

    /// Broadcast a host display, specific host window, or PNG/PPM image onto a Classic Mac OS
    /// 8.1–9.2.2 or OS X workstation screen via authentic ANA 4.0 / ARD 1.x Share Screen
    /// (`0x23 sub=4` + `0x03` + `0x05` ARQ).
    struct ShareScreen: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "share-screen",
            abstract: "Share a host display, window, or PNG/PPM image onto a Classic Mac screen (0x23 sub=4 + 0x03 tile/rect stream)"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Flag(name: .long, help: "List available host displays and visible windows for sharing, then exit")
        var listSources: Bool = false

        @Option(name: .long, help: "Path to a PNG or binary P6 PPM image file to project onto the Classic Mac (works headlessly everywhere)")
        var image: String?

        @Option(name: .long, help: "Host display to capture: 1-based index (e.g. 1, 2) or output name (e.g. HDMI-A-1)")
        var display: String?

        @Option(name: .long, help: "Specific host window to capture by window ID or title/app substring (run --list-sources to inspect)")
        var window: String?

        @Option(name: .long, help: "Target frame rate in frames per second (default: 5.0 for live display/window, 1.0 for static image)")
        var fps: Double?

        @Option(name: .long, help: "Broadcast duration in seconds (default: 10.0; pass 0 to run until interrupted)")
        var duration: Double = 10.0

        @Option(name: .long, help: "Wire encoding: auto, tile (16-bit 32x32 tiles), 8bit (Classic CLUT), 16bit, or 32bit (default: auto)")
        var encoding: ShareScreenModeArg = .auto

        @Flag(name: .long, help: "Disable automatic scaling to fit the Classic Mac display bounds")
        var noScale: Bool = false

        @Argument(help: "Workstation IPv4 host, AppleTalk address, or NBP 'MLS 2.0' name (omit with --list-sources)")
        var host: String?

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            if listSources {
                try await printCaptureSources()
                return
            }

            guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
                throw ValidationError("Missing expected argument '<host>' (or pass --list-sources to list displays and windows).")
            }

            let trimmedImage = image?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedWindow = window?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedDisplay = display?.trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmedImage != nil && !(trimmedImage?.isEmpty ?? true) && (trimmedWindow != nil || trimmedDisplay != nil) {
                throw ValidationError("Specify only one source: --image, --window, or --display.")
            }
            if trimmedWindow != nil && trimmedDisplay != nil {
                throw ValidationError("Specify either --window or --display, not both.")
            }

            let staticImage: ANARGBAImage?
            let captureTarget: ANAHostCaptureTarget?
            let initialSourceSize: (width: Int, height: Int)?

            if let imagePath = trimmedImage, !imagePath.isEmpty {
                let loaded = try ANAHostScreenCapture.loadImageFile(at: imagePath)
                staticImage = loaded
                captureTarget = nil
                initialSourceSize = (loaded.width, loaded.height)
            } else {
                staticImage = nil
                let target: ANAHostCaptureTarget
                if let winQuery = trimmedWindow, !winQuery.isEmpty {
                    target = .windowTitle(winQuery)
                } else if let dispQuery = trimmedDisplay, !dispQuery.isEmpty {
                    if let idx = Int(dispQuery) {
                        target = .display(index: max(1, idx))
                    } else {
                        target = .displayNamed(dispQuery)
                    }
                } else {
                    target = .display(index: 1)
                }
                captureTarget = target

                // Validate OS permissions & target availability before starting Share Screen on the Classic Mac.
                let sources = try await ANAHostScreenCapture.listCaptureSources()
                if !sources.permissionGranted {
                    throw ANAHostCaptureError.permissionDenied(
                        "Grant Screen Recording access to your terminal or AfterTalk in System Settings > Privacy & Security > Screen Recording, or pass --image <png>."
                    )
                }
                let resolved = try ANAHostScreenCapture.resolveTarget(target, in: sources)
                initialSourceSize = (resolved.width > 0 && resolved.height > 0)
                    ? (resolved.width, resolved.height)
                    : nil
            }

            let effectiveFPS = max(0.5, min(30.0, fps ?? (staticImage != nil ? 1.0 : 5.0)))
            let boundedDuration: Duration? = duration > 0
                ? .milliseconds(Int((duration * 1000.0).rounded()))
                : nil

            let options = ANAShareScreenOptions(
                mode: encoding.encodingMode,
                framesPerSecond: effectiveFPS,
                scaleToFit: !noScale,
                preserveAspectRatio: true,
                letterbox: true,
                dither8Bit: true
            )

            try await ANACommand.withConnectedSession(
                host: host,
                transport: transport,
                auth: auth,
                globalOptions: parent.root.globalOptions
            ) { session in
                let share = try await session.startShareScreen(
                    options: options,
                    sourceSize: initialSourceSize
                )
                print(
                    "Sharing screen to \(host): target=\(share.targetWidth)x\(share.targetHeight) "
                        + "(client=\(share.clientDisplayWidth)x\(share.clientDisplayHeight)@\(share.clientColorDepth)bpp, "
                        + "mode=\(share.encodingMode.rawValue), fps=\(String(format: "%.1f", effectiveFPS)), "
                        + "sid=0x\(String(share.sessionID, radix: 16)))"
                )

                // Ctrl+C ends the picture, and the rest tells the Mac so and closes the session.
                let shutdown = ShutdownSignal()
                let sharing = Task {
                    if let staticImage {
                        _ = try await share.sendFrame(staticImage, forceKeyFrame: true)
                        let deadline: ContinuousClock.Instant? = boundedDuration.map { ContinuousClock.now + $0 }
                        var lastKeepalive = ContinuousClock.now
                        while await share.active {
                            if let deadline, ContinuousClock.now >= deadline { break }
                            try await Task.sleep(for: .milliseconds(250))
                            if let deadline, ContinuousClock.now >= deadline { break }
                            guard await share.active else { break }
                            if ContinuousClock.now - lastKeepalive >= .seconds(5) {
                                try? await share.sendKeepalive()
                                lastKeepalive = ContinuousClock.now
                            }
                        }
                    } else if let captureTarget {
                        let captureConfig = ANAHostCaptureConfiguration(
                            target: captureTarget,
                            maxWidth: noScale ? nil : share.targetWidth,
                            maxHeight: noScale ? nil : share.targetHeight,
                            framesPerSecond: effectiveFPS,
                            showsCursor: true,
                            queueDepth: 3
                        )
                        let captureStream = try await ANAHostScreenCapture.startStream(configuration: captureConfig)
                        printLine("Capture backend: \(captureStream.backend)")
                        try await share.stream(from: captureStream, duration: boundedDuration)
                    }
                }
                let stopOnSignal = Task {
                    await shutdown.wait()
                    sharing.cancel()
                }
                let result = await withTaskCancellationHandler {
                    await sharing.result
                } onCancel: {
                    sharing.cancel()
                }
                stopOnSignal.cancel()

                await share.stop()
                if case .failure(let error) = result, !(error is CancellationError) { throw error }
                let finalStats = await share.stats
                print(
                    "Stopped Share Screen to \(host): frames=\(finalStats.framesSent), "
                        + "packets=\(finalStats.packetsSent), bytes=\(finalStats.bytesSent), "
                        + "dirty=\(finalStats.dirtyRegionsEncoded), cacheHits=\(finalStats.cacheHits), "
                        + "acks=\(finalStats.acksReceived), nacks=\(finalStats.nacksReceived), "
                        + "retransmits=\(finalStats.retransmissions), clientLeft=\(finalStats.clientLeft)"
                )
            }
        }

        private func printCaptureSources() async throws {
            let sources = try await ANAHostScreenCapture.listCaptureSources()
            printLine("Capture backend: \(sources.backend)")
            printLine("Permission granted: \(sources.permissionGranted ? "yes" : "no")")
            if !sources.permissionGranted {
                print("Note: Grant Screen Recording permission in System Settings > Privacy & Security > Screen Recording to list windows and stream live displays.")
            }

            print("")
            printLine("Displays (\(sources.displays.count)):")
            if sources.displays.isEmpty {
                print("  (none detected)")
            } else {
                for d in sources.displays {
                    let dims = (d.width > 0 && d.height > 0) ? "\(d.width)x\(d.height) @(\(d.x),\(d.y))" : "dimensions unknown"
                    let native = d.nativeID.isEmpty ? "" : " [id=\(d.nativeID)]"
                    let primary = d.isPrimary ? " *" : ""
                    printLine("  [\(d.index)] \(d.name) — \(dims)\(native)\(primary)")
                }
            }

            print("")
            printLine("Windows (\(sources.windows.count)):")
            if sources.windows.isEmpty {
                print("  (none detected)")
            } else {
                for w in sources.windows {
                    printLine("  [\(w.id)] \(w.displayName) (\(w.width)x\(w.height) @\(w.x),\(w.y))")
                }
            }
        }
    }
}
