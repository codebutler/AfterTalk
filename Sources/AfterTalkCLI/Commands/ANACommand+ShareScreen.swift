// ANACommand+ShareScreen.swift
// AfterTalkCLI
//
// `aft ana share-screen` subcommand implementing authentic Apple Network Assistant 4.0 /
// ARD 1.0–1.2 Share Screen (`0x23 sub=9` -> `0x23 sub=4` -> `0x03` tile/rect/CLUT streaming +
// `0x05` ARQ -> `0x03 sub=0x10` & `0x23 sub=6` stop) over AppleTalk DDP (`0x27`) or UDP `3283`.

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

    /// Broadcast a host display or PNG image onto a Classic Mac OS 8.1–9.2.2 or OS X workstation
    /// screen via authentic ANA 4.0 / ARD 1.x Share Screen (`0x23 sub=4` + `0x03` + `0x05` ARQ).
    struct ShareScreen: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "share-screen",
            abstract: "Share a host display or PNG image onto a Classic Mac screen (0x23 sub=4 + 0x03 tile/rect stream)"
        )

        @OptionGroup var parent: ANACommand
        @OptionGroup var transport: TransportOptions
        @OptionGroup var auth: AuthOptions

        @Option(name: .long, help: "Path to a PNG image file to project onto the Classic Mac (works headlessly everywhere)")
        var image: String?

        @Option(name: .long, help: "1-based host display index to capture when --image is not set (default: 1)")
        var display: Int = 1

        @Option(name: .long, help: "Target frame rate in frames per second (default: 2.0 for display, 1.0 for static image)")
        var fps: Double?

        @Option(name: .long, help: "Broadcast duration in seconds (default: 10.0; pass 0 to run until interrupted)")
        var duration: Double = 10.0

        @Option(name: .long, help: "Wire encoding: auto, tile (16-bit 32x32 tiles), 8bit (Classic CLUT), 16bit, or 32bit (default: auto)")
        var encoding: ShareScreenModeArg = .auto

        @Flag(name: .long, help: "Disable automatic scaling to fit the Classic Mac display bounds")
        var noScale: Bool = false

        @Argument(help: "Workstation IPv4 host, AppleTalk address, or NBP 'MLS 2.0' name")
        var host: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let staticImage: ANARGBAImage?
            if let imagePath = image?.trimmingCharacters(in: .whitespacesAndNewlines), !imagePath.isEmpty {
                staticImage = try ANAHostScreenCapture.loadImageFile(at: imagePath)
            } else {
                staticImage = nil
            }

            let effectiveFPS = max(0.5, min(30.0, fps ?? (staticImage != nil ? 1.0 : 2.0)))
            let frameInterval = Duration.milliseconds(max(33, Int((1000.0 / effectiveFPS).rounded())))
            let boundedDuration: Double? = duration > 0 ? duration : nil

            let firstImage: ANARGBAImage
            if let staticImage {
                firstImage = staticImage
            } else {
                firstImage = try await ANAHostScreenCapture.captureDisplay(displayIndex: display)
            }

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
                    sourceSize: (firstImage.width, firstImage.height)
                )
                print(
                    "Sharing screen to \(host): target=\(share.targetWidth)x\(share.targetHeight) "
                        + "(client=\(share.clientDisplayWidth)x\(share.clientDisplayHeight)@\(share.clientColorDepth)bpp, "
                        + "mode=\(share.encodingMode.rawValue), sid=0x\(String(share.sessionID, radix: 16)))"
                )

                // Transmit initial keyframe immediately so the Classic Mac displays right away.
                _ = try await share.sendFrame(firstImage, forceKeyFrame: true)

                let deadline: ContinuousClock.Instant? = boundedDuration.map {
                    ContinuousClock.now + .milliseconds(Int(($0 * 1000.0).rounded()))
                }
                var lastKeepalive = ContinuousClock.now

                do {
                    while await share.active {
                        if let deadline, ContinuousClock.now >= deadline {
                            break
                        }
                        try await Task.sleep(for: frameInterval)
                        if let deadline, ContinuousClock.now >= deadline {
                            break
                        }
                        guard await share.active else { break }

                        if staticImage != nil {
                            // Static image is already on screen; emit periodic keepalive (`0x03 sub=8` + `0x2C`).
                            if ContinuousClock.now - lastKeepalive >= .seconds(5) {
                                try? await share.sendKeepalive()
                                lastKeepalive = ContinuousClock.now
                            }
                        } else {
                            let nextFrame = try await ANAHostScreenCapture.captureDisplay(displayIndex: display)
                            let sent = try await share.sendFrame(nextFrame)
                            if sent == 0 && ContinuousClock.now - lastKeepalive >= .seconds(5) {
                                try? await share.sendKeepalive()
                                lastKeepalive = ContinuousClock.now
                            }
                        }
                    }
                } catch is CancellationError {
                    // Clean shutdown on Ctrl-C / task cancellation.
                }

                await share.stop()
                let finalStats = await share.stats
                print(
                    "Stopped Share Screen to \(host): frames=\(finalStats.framesSent), "
                        + "packets=\(finalStats.packetsSent), bytes=\(finalStats.bytesSent), "
                        + "acks=\(finalStats.acksReceived), nacks=\(finalStats.nacksReceived), "
                        + "retransmits=\(finalStats.retransmissions), clientLeft=\(finalStats.clientLeft)"
                )
            }
        }
    }
}
