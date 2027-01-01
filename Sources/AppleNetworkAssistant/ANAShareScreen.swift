// ANAShareScreen.swift
// AppleNetworkAssistant
//
// Pure-Swift, WASI-safe, strict-memory-safe authentic Apple Network Assistant 4.0 / ARD 1.0–1.2
// Share Screen session (`0x23 sub=9` query -> `0x23 sub=4` start -> `0x03` tile/rect/CLUT
// streaming + `0x05` ARQ retransmission -> `0x03 sub=8` keepalive -> `0x03 sub=0x10` &
// `0x23 sub=6` stop, plus handling client-initiated `0x23 sub=7` observer leave).
//
// Authoritative reverse-engineered specifications (`docs/reverse-engineering/01-ana-ard.md`):
// - Admin Share Screen orchestrator:
//   - `Remote Desktop.app` (ARD 1.2 GM) `FUN_00066ec4 @ 0x00066ec4` (`0x23 sub=9` query,
//     `0x23 sub=4` start with `peerAddress = .empty` when sharing own screen, `0x23 sub=5`
//     abort rollback) & `FUN_000636e8 @ 0x000636e8` (stop).
// - Client Share Screen receiver:
//   - `ARD Agent` `Handler_0x23 @ 0x00012550` (`case 4`: enter Share Screen receiver mode,
//     copy `bounds` `+0x1C..+0x23`, `colorDepth` `+0x24..+0x25`, `isColor` `+0x26..+0x27`,
//     `observerCount` `+0x28..+0x29`, `sessionID` `+0x0A..+0x0B`, `clientIndex` `+0x0C..+0x0D`;
//     `case 6`: remoteStop from sharer sets teardown flag; `case 7`: observerLeave).
//   - Classic `Network Assistant Startup` `INIT_26.bin` (`0x5c28`/`0x5ca0`: state `4`/`10`
//     sends `0x23 sub=7` on exit/leave).
//   - `ARD Agent` `Handler_0x03 @ 0x00020b20` (receives `0x03 sub=0x0D/0x0E` tiles,
//     `sub=2/3` legacy rects, `sub=4` flush, `sub=5` planar CLUT, `sub=8` keepalive,
//     `sub=0x0B/0x0C` cursor, `sub=0x0F` ARQ probe; replies via `0x05` ARQ).

import Foundation
import Logging

// MARK: - Authentic `0x23` Share Screen Control Factories

extension ANAScreenShareControl {
    /// Build an authentic `0x23 sub = 4` (Start Share Screen) 542-byte control packet
    /// (`Remote Desktop` `FUN_00066ec4 @ 0x00066ec4`, `ARD Agent` `Handler_0x23 @ 0x00012550 case 4`).
    ///
    /// Wire semantics verified directly in `Handler_0x23 case 4` and `FUN_00066ec4`:
    /// - `+0..+9` (`peerAddress`): `.empty` (`type = 0`) when the Administrator shares its own
    ///   screen (`Handler_0x23` then expects `0x03` datagrams from the sender's address `param_2`),
    ///   or a third-party Mac's `ANANetAddress` when relaying another workstation's screen.
    /// - `+10..+11` (`sessionID`): non-zero session identifier echoed in all `0x03` & `0x05` packets.
    /// - `+12..+13` (`clientIndex`): zero-based viewer index (`0` for single workstation).
    /// - `+14..+15` (`subcommandRaw`): `4` (`ANAScreenShareSubcommand.startShareScreen`).
    /// - `+23` (`useTileProtocol`): `1` (sets receiver init-bounds flag).
    /// - `+24` (`fastNetwork`): `true` on UDP/Ethernet, `false` on slower DDP links.
    /// - `+25` (`compressionFlag`): stored at `iVar6 + 0x8e8`.
    /// - `+26` (`hideLocalCursor` / `scaleToFit`): stored at `iVar6 + 0x8e9`.
    /// - `+28..+35` (`bounds`): QuickDraw `Rect(0, 0, height, width)` of the shared framebuffer.
    /// - `+36..+37` (`colorDepth`): `16` for RGB555 tiles/16-bit rects, `8` for Classic CLUT, `32` for direct color.
    /// - `+38..+39` (`isColor`): `1` (`true`) for color displays.
    /// - `+40..+41` (`observerCount`): total viewer count (`1` for single client; stored at `iVar6 + 6`).
    public static func startShareScreen(
        sessionID: UInt16 = 0x0032,
        clientIndex: UInt16 = 0,
        bounds: ANAQuickDrawRect,
        colorDepth: UInt16 = 16,
        isColor: Bool = true,
        fastNetwork: Bool = true,
        compressionFlag: Bool = false,
        scaleToFit: Bool = false,
        observerCount: Int = 1,
        sharerAddress: ANANetAddress = .empty
    ) -> ANAScreenShareControl {
        var ctrl = ANAScreenShareControl(
            peerAddress: sharerAddress,
            sessionID: sessionID,
            clientIndex: clientIndex,
            subcommandRaw: ANAScreenShareSubcommand.startShareScreen.rawValue,
            controlMode: .observe,
            isBusy: false,
            cursorPoint: ANAQuickDrawPoint(v: 0, h: 0),
            scaleToThumbnail: false,
            useTileProtocol: true,
            fastNetwork: fastNetwork,
            compressionFlag: compressionFlag,
            hideLocalCursor: scaleToFit,
            bounds: bounds,
            colorDepth: colorDepth,
            isColor: isColor,
            observers: []
        )
        // `Handler_0x23 case 4` reads `*(short *)(param_3 + 0x28)` (`observerCount`), which
        // `encodeScreenControl` populates from `observers.count`. Populate dummy entries up to
        // `observerCount` only when > 0 (using `.empty` or `sharerAddress`).
        if observerCount > 0 {
            ctrl.observers = Array(repeating: sharerAddress, count: min(50, observerCount))
        }
        return ctrl
    }

    /// Build an authentic `0x23 sub = 6` (Remote Stop Share Screen) packet sent from Sharer
    /// to Receiver (`ARD Agent` `Handler_0x23 @ 0x00012550 case 6`: matches sharer address and
    /// sets receiver teardown flag `*(iVar6 + 0x6f) = 1`).
    public static func stopShareScreen(
        sessionID: UInt16,
        clientIndex: UInt16 = 0,
        peerAddress: ANANetAddress = .empty
    ) -> ANAScreenShareControl {
        ANAScreenShareControl(
            peerAddress: peerAddress,
            sessionID: sessionID,
            clientIndex: clientIndex,
            subcommandRaw: ANAScreenShareSubcommand.remoteStop.rawValue,
            useTileProtocol: false,
            fastNetwork: false,
            compressionFlag: false,
            colorDepth: 0,
            isColor: false
        )
    }

    /// Build an authentic `0x23 sub = 7` (Observer / Receiver Leave) packet sent from Receiver
    /// to Sharer when exiting Share Screen (`INIT_26.bin` `0x5ca0`, `Handler_0x23 case 7`).
    public static func leaveShareScreen(
        sessionID: UInt16,
        clientIndex: UInt16 = 0,
        peerAddress: ANANetAddress = .empty
    ) -> ANAScreenShareControl {
        ANAScreenShareControl(
            peerAddress: peerAddress,
            sessionID: sessionID,
            clientIndex: clientIndex,
            subcommandRaw: ANAScreenShareSubcommand.observerLeave.rawValue,
            useTileProtocol: false,
            fastNetwork: false,
            compressionFlag: false,
            colorDepth: 0,
            isColor: false
        )
    }
}

// MARK: - Share Screen Options & Telemetry

/// Configuration options for an `ANAShareScreenSession`.
public struct ANAShareScreenOptions: Sendable, Equatable {
    /// Wire encoding mode (`.auto`, `.tile16Bit`, `.classic8Bit`, `.classic16Bit`, `.classic32Bit`).
    public var mode: ANAShareScreenEncodingMode
    /// Target frames per second for continuous capture loops (`0.5...30.0`).
    public var framesPerSecond: Double
    /// Scale source images to fit the negotiated Classic Mac display bounds.
    public var scaleToFit: Bool
    /// Preserve source aspect ratio when scaling (with black letterboxing if needed).
    public var preserveAspectRatio: Bool
    /// Pad scaled image inside the full target display rectangle (recommended for Classic Mac full-screen).
    public var letterbox: Bool
    /// Apply Floyd-Steinberg dithering when encoding 8-bit Mac System CLUT frames.
    public var dither8Bit: Bool
    /// Optional explicit target width override (otherwise derived from the client's `0x23 sub=9` query).
    public var targetWidth: Int?
    /// Optional explicit target height override (otherwise derived from the client's `0x23 sub=9` query).
    public var targetHeight: Int?
    /// Session identifier (`0` picks a non-zero random session ID matching `FUN_00066ec4`).
    public var sessionID: UInt16
    /// Zero-based viewer index (`0` for single target workstation).
    public var clientIndex: UInt16
    /// Keepalive cadence when no frames change (`0x03 sub=8` + `0x2C`).
    public var keepaliveInterval: Duration
    /// How long to wait for the workstation to acknowledge a full window before ending the session.
    public var acknowledgementTimeout: Duration

    public init(
        mode: ANAShareScreenEncodingMode = .auto,
        framesPerSecond: Double = 4.0,
        scaleToFit: Bool = true,
        preserveAspectRatio: Bool = true,
        letterbox: Bool = true,
        dither8Bit: Bool = true,
        targetWidth: Int? = nil,
        targetHeight: Int? = nil,
        sessionID: UInt16 = 0,
        clientIndex: UInt16 = 0,
        keepaliveInterval: Duration = .seconds(15),
        acknowledgementTimeout: Duration = .seconds(30)
    ) {
        self.acknowledgementTimeout = acknowledgementTimeout
        self.mode = mode
        self.framesPerSecond = max(0.5, min(30.0, framesPerSecond))
        self.scaleToFit = scaleToFit
        self.preserveAspectRatio = preserveAspectRatio
        self.letterbox = letterbox
        self.dither8Bit = dither8Bit
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.sessionID = sessionID
        self.clientIndex = clientIndex
        self.keepaliveInterval = keepaliveInterval
    }
}

/// Live telemetry snapshot for an active or completed `ANAShareScreenSession`.
public struct ANAShareScreenStats: Sendable, Equatable, Codable {
    public let sessionID: UInt16
    public let targetWidth: Int
    public let targetHeight: Int
    public let clientDisplayWidth: Int
    public let clientDisplayHeight: Int
    public let clientColorDepth: UInt16
    public let encodingMode: String
    public let framesSent: Int
    public let packetsSent: Int
    public let bytesSent: Int
    public let dirtyRegionsEncoded: Int
    public let cacheHits: Int
    public let acksReceived: Int
    public let nacksReceived: Int
    public let retransmissions: Int
    public let clientLeft: Bool
    public let isActive: Bool

    public init(
        sessionID: UInt16,
        targetWidth: Int,
        targetHeight: Int,
        clientDisplayWidth: Int,
        clientDisplayHeight: Int,
        clientColorDepth: UInt16,
        encodingMode: String,
        framesSent: Int,
        packetsSent: Int,
        bytesSent: Int,
        dirtyRegionsEncoded: Int,
        cacheHits: Int,
        acksReceived: Int,
        nacksReceived: Int,
        retransmissions: Int,
        clientLeft: Bool,
        isActive: Bool
    ) {
        self.sessionID = sessionID
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.clientDisplayWidth = clientDisplayWidth
        self.clientDisplayHeight = clientDisplayHeight
        self.clientColorDepth = clientColorDepth
        self.encodingMode = encodingMode
        self.framesSent = framesSent
        self.packetsSent = packetsSent
        self.bytesSent = bytesSent
        self.dirtyRegionsEncoded = dirtyRegionsEncoded
        self.cacheHits = cacheHits
        self.acksReceived = acksReceived
        self.nacksReceived = nacksReceived
        self.retransmissions = retransmissions
        self.clientLeft = clientLeft
        self.isActive = isActive
    }
}

// MARK: - Share Screen Session Actor

/// Active authentic Apple Network Assistant 4.0 / ARD 1.0–1.2 Share Screen broadcasting session.
///
/// Manages:
/// 1. Handshake (`0x23 sub=9` display/CLUT query → `0x23 sub=4` Start Share Screen).
/// 2. Frame scaling, dirty-region / 32×32 RGB555 tile or Classic CLUT/scanline-rect encoding (`0x03`).
/// 3. Sender-side 32-packet selective-repeat ARQ (`0x05` ACK/NACK handling, `0x03 sub=0x0F` / `sub=4` probes).
/// 4. Keepalive (`0x03 sub=8` + `0x2C`), client-leave detection (`0x23 sub=7` / `0x04`), and clean stop
///    (`0x03 sub=0x10` + `0x23 sub=6` + `0x23 sub=3` fallback).
public actor ANAShareScreenSession {
    private static let logger = Logger(label: "com.codebutler.aftertalk.ana.sharescreen")

    /// Underlying authenticated `ANASession`.
    public nonisolated let session: ANASession
    /// Negotiated Share Screen session ID (`+10..+11` of `0x23` and `+2..+3` of `0x03`/`0x05`).
    public nonisolated let sessionID: UInt16
    /// Negotiated target framebuffer width in pixels.
    public nonisolated let targetWidth: Int
    /// Negotiated target framebuffer height in pixels.
    public nonisolated let targetHeight: Int
    /// Client's reported display width from `0x23 sub=9`.
    public nonisolated let clientDisplayWidth: Int
    /// Client's reported display height from `0x23 sub=9`.
    public nonisolated let clientDisplayHeight: Int
    /// Client's reported color depth from `0x23 sub=9`.
    public nonisolated let clientColorDepth: UInt16
    /// Concrete wire encoding mode selected for this session.
    public nonisolated let encodingMode: ANAShareScreenEncodingMode
    /// Configuration options used to create this session.
    public nonisolated let options: ANAShareScreenOptions

    private var encoder: ANATileFrameEncoder
    private var arqWindow: ANASenderARQWindow
    private var isActive: Bool = true
    private var isStopped: Bool = false
    private var receiverReady: Bool = false
    private var clientLeft: Bool = false
    private var fatalClientError: Bool = false
    private var needsResyncKeyFrame: Bool = false
    /// Classic batches that the workstation has not confirmed although the sender moved on.
    ///
    /// A later answer says nothing about them: in classic mode `0x05` confirms one batch, by its `frameSeq`
    /// (`PROC_501.bin` `FUN_10002448`), and not everything before it.
    private var lostClassicBatches: Set<UInt32> = []
    /// When the workstation first owed an answer (`0x05`) in classic mode, `nil` when it owes none.
    private var classicAnswerOwedSince: ContinuousClock.Instant?
    /// Whether the connection to the workstation ended while the screen was being shared.
    private var connectionLost: Bool = false
    private var throttleRequested: Bool = false

    /// The last picture, to send it again when a part was lost and the screen doesn't change any more.
    private var lastPicture: (image: ANARGBAImage, cursor: ANAQuickDrawPoint)?
    /// Whether `sendFrame` is at work. Batches of two pictures must not mix.
    private var isSendingFrame: Bool = false
    private var frameTurnWaiters: [CheckedContinuation<Void, Never>] = []

    private var framesSent: Int = 0
    private var packetsSent: Int = 0
    private var bytesSent: Int = 0
    private var dirtyRegionsEncoded: Int = 0
    private var cacheHits: Int = 0
    /// Waits for an answer, by number, so that a timer can end only its own.
    private var arqWaiters: [UInt64: CheckedContinuation<Void, Never>] = [:]
    private var nextARQWaiterID: UInt64 = 0
    private var readyWaiters: [CheckedContinuation<Void, Never>] = []

    internal init(
        session: ANASession,
        sessionID: UInt16,
        targetWidth: Int,
        targetHeight: Int,
        clientDisplayWidth: Int,
        clientDisplayHeight: Int,
        clientColorDepth: UInt16,
        encodingMode: ANAShareScreenEncodingMode,
        maxDatagramPayload: Int,
        options: ANAShareScreenOptions
    ) {
        self.session = session
        self.sessionID = sessionID
        self.targetWidth = targetWidth
        self.targetHeight = targetHeight
        self.clientDisplayWidth = clientDisplayWidth
        self.clientDisplayHeight = clientDisplayHeight
        self.clientColorDepth = clientColorDepth
        self.encodingMode = encodingMode
        self.options = options
        self.encoder = ANATileFrameEncoder(
            sessionID: sessionID,
            width: targetWidth,
            height: targetHeight,
            mode: encodingMode,
            maxDatagramPayload: maxDatagramPayload,
            dither8Bit: options.dither8Bit
        )
        self.arqWindow = ANASenderARQWindow(
            sessionID: sessionID,
            clientIndex: options.clientIndex,
            usesTileProtocol: encodingMode.usesTileProtocol
        )
    }

    /// Whether the Share Screen session is still actively broadcasting.
    public var active: Bool { isActive && !clientLeft && !fatalClientError }

    /// Snapshot current session statistics.
    public var stats: ANAShareScreenStats {
        ANAShareScreenStats(
            sessionID: sessionID,
            targetWidth: targetWidth,
            targetHeight: targetHeight,
            clientDisplayWidth: clientDisplayWidth,
            clientDisplayHeight: clientDisplayHeight,
            clientColorDepth: clientColorDepth,
            encodingMode: encodingMode.rawValue,
            framesSent: framesSent,
            packetsSent: packetsSent,
            bytesSent: bytesSent,
            dirtyRegionsEncoded: dirtyRegionsEncoded,
            cacheHits: cacheHits,
            acksReceived: arqWindow.ackCount,
            nacksReceived: arqWindow.nackCount,
            retransmissions: arqWindow.retransmitCount,
            clientLeft: clientLeft,
            isActive: active
        )
    }

    /// Encode and transmit a single RGBA framebuffer frame to the Classic Mac workstation.
    ///
    /// Automatically scales the image to `(targetWidth, targetHeight)` when `options.scaleToFit`
    /// is enabled, paces against the 32-packet `0x05` ARQ window (emitting `0x03 sub=0x0F` / `sub=4`
    /// sync probes when waiting for receiver ACKs), and returns the number of `0x03` packets sent.
    @discardableResult
    public func sendFrame(
        _ image: ANARGBAImage,
        cursor: ANAQuickDrawPoint = .hidden,
        forceKeyFrame: Bool = false
    ) async throws -> Int {
        while isSendingFrame {
            await withCheckedContinuation { frameTurnWaiters.append($0) }
        }
        isSendingFrame = true
        defer {
            isSendingFrame = false
            let waiters = frameTurnWaiters
            frameTurnWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        }
        guard active else {
            throw ANAClientError.sessionClosed
        }

        let prepared: ANARGBAImage
        if image.width != targetWidth || image.height != targetHeight {
            prepared = try image.scaledToFit(
                maxWidth: targetWidth,
                maxHeight: targetHeight,
                preserveAspectRatio: options.preserveAspectRatio,
                letterbox: options.letterbox,
                alignWidthEven: true
            )
        } else {
            prepared = image
        }

        // The encoder sends only what changed since the last frame. If part of that was lost, send everything.
        let doKeyFrame = forceKeyFrame || needsResyncKeyFrame || !lostClassicBatches.isEmpty
        needsResyncKeyFrame = false
        // The whole picture replaces whatever is missing. Its own batches are added again when they get lost.
        lostClassicBatches.removeAll()

        lastPicture = (prepared, cursor)
        let encoded = try encoder.encodeFrame(prepared, cursor: cursor, forceKeyFrame: doKeyFrame)
        if encoded.packets.isEmpty {
            return 0
        }

        let isDDP = (encoder.maxDatagramPayload <= ANAConstants.maxDDPPayloadSize)
        var sentThisFrame = 0
        for packet in encoded.packets {
            guard active else { break }

            // Tile mode flow control: if 32 packets are in flight, send an ARQ sync probe
            // (`0x03 sub=0x0F`) and wait briefly for an ACK/NACK before advancing (`PROC_501.bin` `FUN_10007858`).
            if arqWindow.isWindowFull {
                try await waitForARQWindowSpace()
            }

            let payload = ANAWireCodec.encodeScreenPacket(packet)
            arqWindow.recordSent(packet)
            try await session.sendRawDatagram(ANADatagram(handlerID: ANAOpcodes.screenData, payload: payload))
            packetsSent += 1
            bytesSent += payload.count
            sentThisFrame += 1

            // Gentle micro-pacing on AppleTalk DDP keeps Classic 68k/PPC Open Transport and
            // QEMU `sungem` RX rings from dropping packets mid-batch.
            if isDDP && (sentThisFrame % 4 == 0) {
                try? await Task.sleep(for: .milliseconds(2))
            }

            // For Classic batch mode (`sub=2` / `sub=5`), wait for the workstation's `0x05` ACK
            // (and service any NACK retransmits) at every batch boundary before advancing `frameSeq`.
            if !encodingMode.usesTileProtocol {
                switch packet {
                case .legacyRect(_, _, _, _, _, let pktIdx, let lastPktIdx, _, _, _, _, _, _)
                    where pktIdx == lastPktIdx:
                    try await waitForClassicBatchAck()
                case .clutUpdate(_, _, let chunkIdx, let lastChunkIdx, _, _, _, _)
                    where chunkIdx == lastChunkIdx:
                    try await waitForClassicBatchAck()
                default:
                    break
                }
            } else if throttleRequested {
                throttleRequested = false
                try? await Task.sleep(for: .milliseconds(15))
            }
        }

        // Send a trailing ARQ sync probe after tile frames so receivers with < 8 packets in a
        // small frame still emit an immediate `0x05` ACK/NACK (`Handler_0x03 case 0xf`).
        if encodingMode.usesTileProtocol && sentThisFrame > 0 && active {
            let probePayload = ANAWireCodec.encodeScreenPacket(arqWindow.makeSyncProbe())
            try? await session.sendRawDatagram(ANADatagram(handlerID: ANAOpcodes.screenData, payload: probePayload))
        }

        framesSent += 1
        dirtyRegionsEncoded += encoded.dirtyRegionCount
        cacheHits += encoded.cacheHitCount
        return sentThisFrame
    }

    /// Send a Share Screen keepalive (`0x03 sub=8`) and session keepalive (`0x2C`) to prevent
    /// the Classic Mac receiver's idle timeout from expiring while the shared screen is static.
    ///
    /// Also sends the last picture again if the workstation did not confirm all of it.
    public func sendKeepalive() async throws {
        guard active else { throw ANAClientError.sessionClosed }
        let ka = ANAWireCodec.encodeScreenPacket(.keepalive(sessionID: sessionID))
        try await session.sendRawDatagram(ANADatagram(handlerID: ANAOpcodes.screenData, payload: ka))
        try await session.sendKeepalive()
        // No new picture comes while the screen stays as it is, so a part that got lost would stay wrong.
        if encodingMode.usesTileProtocol, arqWindow.inFlightCount > 0 {
            // The one probe behind the last picture, or the answer to it, got lost too. Ask again.
            let probe = ANAWireCodec.encodeScreenPacket(arqWindow.makeSyncProbe())
            try await session.sendRawDatagram(ANADatagram(handlerID: ANAOpcodes.screenData, payload: probe))
        }
        if !lostClassicBatches.isEmpty, !isSendingFrame, let lastPicture {
            try await sendFrame(lastPicture.image, cursor: lastPicture.cursor)
        }
    }

    /// Consume live `ANARGBAImage` frames from an `ANAHostCaptureStream` (macOS `ScreenCaptureKit`,
    /// Linux `grim` PPM / `ffmpeg` X11, or a synthetic test stream) and broadcast only changed
    /// dirty tiles / scanline rects onto the Classic Mac workstation.
    ///
    /// Throws `ANAClientError.sessionClosed` when the connection to the workstation ends meanwhile.
    ///
    /// Automatically enforces optional `duration`, transmits periodic `0x03 sub=8` + `0x2C`
    /// keepalives while the shared screen is static, reacts promptly to client leave (`0x23 sub=7`),
    /// and stops `captureStream` cleanly on completion, error, or cancellation.
    public nonisolated func stream(
        from captureStream: ANAHostCaptureStream,
        duration: Duration? = nil,
        onStatsUpdate: (@Sendable (ANAShareScreenStats) async -> Void)? = nil
    ) async throws {
        let deadlineTask: Task<Void, Never>? = duration.map { limit in
            Task {
                try? await Task.sleep(for: limit)
                captureStream.stop()
            }
        }
        let keepalivePoll = Duration.seconds(2)
        let keepaliveCadence = Duration.seconds(5)
        let watchdogTask = Task { [weak self] in
            var lastKeepalive = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: keepalivePoll)
                guard !Task.isCancelled else { break }
                guard let self else {
                    captureStream.stop()
                    break
                }
                let stillActive = await self.active
                if !stillActive {
                    captureStream.stop()
                    break
                }
                if ContinuousClock.now - lastKeepalive >= keepaliveCadence {
                    try? await self.sendKeepalive()
                    lastKeepalive = ContinuousClock.now
                }
            }
        }
        defer {
            deadlineTask?.cancel()
            watchdogTask.cancel()
            captureStream.stop()
        }

        // Pace to `options.framesPerSecond` by sleeping any remaining frame gap rather than
        // discarding frames, so the final resting frame after an animation is never lost while
        // `.bufferingNewest(1)` on `captureStream` coalesces any excess frames cleanly.
        let minGapMs = max(16, Int(((1000.0 / max(0.5, options.framesPerSecond)) * 0.85).rounded()))
        let minFrameGap = Duration.milliseconds(minGapMs)
        var isFirstFrame = true
        var lastSentAt: ContinuousClock.Instant? = nil

        for try await frame in captureStream {
            guard !Task.isCancelled, await self.active else { break }
            if !isFirstFrame, let last = lastSentAt {
                let elapsed = ContinuousClock.now - last
                if elapsed < minFrameGap {
                    try? await Task.sleep(for: minFrameGap - elapsed)
                    guard !Task.isCancelled, await self.active else { break }
                }
            }
            _ = try await self.sendFrame(frame, forceKeyFrame: isFirstFrame)
            isFirstFrame = false
            lastSentAt = ContinuousClock.now
            if let onStatsUpdate {
                await onStatsUpdate(await self.stats)
            }
        }
        if await connectionLost { throw ANAClientError.sessionClosed }
    }

    /// Stop Share Screen cleanly, sending `0x03 sub=0x10` (stream stop) and `0x23 sub=6`
    /// (`remoteStop`, `ARD Agent` `Handler_0x23 case 6`) followed by unregistering callbacks.
    ///
    /// Also needed after an error, such as a workstation that stopped answering: it may come back with the shared
    /// screen still showing. A workstation that left by itself is not told again.
    public func stop() async {
        guard !isStopped else { return }
        isStopped = true
        isActive = false
        wakeARQWaiters()
        guard !clientLeft else {
            await session.clearActiveShareScreen(sessionID: sessionID)
            return
        }

        // 1. Send `0x03 sub=0x10` stream stop notification.
        let stopStream = ANAWireCodec.encodeScreenPacket(.stop(sessionID: sessionID))
        try? await session.sendRawDatagram(ANADatagram(handlerID: ANAOpcodes.screenData, payload: stopStream))

        // 2. Send authentic `0x23 sub=6` (`remoteStop` from sharer -> receiver).
        // Classic `Network Assistant Startup` v4.0.3 (`PROC_1002.bin @ 0x000012be`) compares
        // `param_3[0..9]` (`peerAddress`) against `sharerAddress` (`0x66(a0)`), while OS X
        // `ARD Agent` (`Handler_0x23 case 6`) compares the packet sender (`param_2`) against
        // `sharerAddress`. Populating `peerAddress = session.localNetAddress` satisfies both!
        let stopCtrl = ANAScreenShareControl.stopShareScreen(
            sessionID: sessionID,
            clientIndex: options.clientIndex,
            peerAddress: session.localNetAddress
        )
        let stopPayload = ANAWireCodec.encodeScreenControl(stopCtrl)
        if await session.isDisconnecting {
            // The logout follows at once, so don't wait for the answer.
            try? await session.sendRawDatagram(ANADatagram(handlerID: ANAOpcodes.screenControl, payload: stopPayload))
        } else {
            _ = try? await session.sendStatusRPC(handlerID: ANAOpcodes.screenControl, payload: stopPayload)
        }

        await session.clearActiveShareScreen(sessionID: sessionID)
    }

    /// Ends the sharing when the connection to the workstation is gone. `stream` then ends with an error.
    internal func handleSessionDisconnected() {
        guard !isStopped else { return }
        connectionLost = true
        isActive = false
        wakeReadyWaiters()
        wakeARQWaiters()
    }

    // MARK: - Incoming Receiver ARQ (`0x05`), Leave (`0x23 sub=7`), Error (`0x04`)

    /// Handle an incoming `0x05` ARQ ACK/NACK packet from the receiving workstation.
    internal func handleIncomingARQ(_ packet: ANAARQPacket) async {
        Self.logger.debug("Share Screen RX 0x05 ARQ status=\(packet.status) seq=\(packet.sequence) mask=0x\(String(packet.missingBitmask, radix: 16))")
        classicAnswerOwedSince = nil
        if packet.status == .ack, packet.sessionID == sessionID || packet.sessionID == 0 {
            lostClassicBatches.remove(packet.sequence)
        }
        let action = arqWindow.handleARQ(packet)
        if action.shouldThrottle {
            throttleRequested = true
        }
        if action.shouldResync {
            needsResyncKeyFrame = true
        }
        if action.isFatalError {
            fatalClientError = true
            isActive = false
        }
        for payload in action.retransmitPayloads {
            try? await session.sendRawDatagram(ANADatagram(handlerID: ANAOpcodes.screenData, payload: payload))
            packetsSent += 1
            bytesSent += payload.count
        }
        wakeARQWaiters()
    }

    /// Handle an unsolicited `0x23` control packet from the receiving workstation (e.g., `sub=7`
    /// `observerLeave` when the Classic Mac user stops or quits Share Screen).
    internal func handleIncomingControl(_ control: ANAScreenShareControl) {
        switch control.subcommandRaw {
        case ANAScreenShareSubcommand.observerLeave.rawValue,
             ANAScreenShareSubcommand.remoteStop.rawValue,
             ANAScreenShareSubcommand.stopSession.rawValue:
            Self.logger.info("Share Screen client left (0x23 sub=\(control.subcommandRaw), sid=\(control.sessionID))")
            clientLeft = true
            isActive = false
            wakeARQWaiters()
        default:
            break
        }
    }

    /// Wait for the receiver's authentic 22-byte opcode `0x04` Ready (`status == 0x0010`)
    /// handshake (`ARD Agent` `FUN_00033ec0(0x10)` / `Remote Desktop` `FUN_0007350c`) before
    /// streaming the initial `0x03` frame so the Classic Mac finishes allocating its offscreen
    /// `PixMap` and registering `Handler_0x03`.
    internal func waitForReceiverReady(timeout: Duration = .seconds(3)) async throws {
        if receiverReady {
            try? await Task.sleep(for: .milliseconds(100))
            return
        }
        if fatalClientError {
            throw ANAClientError.remoteError(.busy, "Workstation rejected Share Screen setup (0x04 status=0x20)")
        }
        let timer = Task { [weak self] in
            // `sleep` throws when the wait is over and the timer was cancelled.
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            await self?.wakeReadyWaiters()
        }
        defer { timer.cancel() }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if receiverReady || fatalClientError || !isActive {
                cont.resume()
            } else {
                readyWaiters.append(cont)
            }
        }
        if fatalClientError {
            throw ANAClientError.remoteError(.busy, "Workstation rejected Share Screen setup (0x04 status=0x20)")
        }
        if receiverReady {
            // Brief settle for `_ShowWindow()` matching `Remote Desktop` `FUN_0007350c` `_Delay`.
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    /// Handle an incoming `0x04` Share Screen Ready (`status == 0x0010`) or Error (`status == 0x0020`)
    /// 22-byte status packet (`ARD Agent` `FUN_00033ec0` lines 4602 & 4872, `Remote Desktop` `FUN_0007350c`).
    ///
    /// Classic `Network Assistant Startup` & OS X `ARD Agent` transmit `0x04` with reliable RPC
    /// retransmission (`wantAck = 1`), so we immediately reply `0x0000` echoing opcode `0x0004`.
    internal func handleIncomingScreenError(_ payload: Data) async {
        // Acknowledge `0x04` on `handlerID == 0x0000` so the workstation stops retransmitting it.
        let ack = ANAWireCodec.makeStatusReplyDatagram(echoedOpcode: ANAOpcodes.screenError, status: .ok)
        try? await session.sendRawDatagram(ack)

        if let pkt = try? ANAWireCodec.decodeARQPacket(payload) {
            if pkt.status == .ack {
                Self.logger.debug("Share Screen receiver READY (0x04 status=0x0010, sid=0x\(String(pkt.sessionID, radix: 16)))")
                receiverReady = true
                wakeReadyWaiters()
                return
            }
            if pkt.status == .error {
                Self.logger.warning("Share Screen receiver ERROR (0x04 status=0x0020, sid=0x\(String(pkt.sessionID, radix: 16)))")
                fatalClientError = true
                isActive = false
                wakeReadyWaiters()
                wakeARQWaiters()
                return
            }
            Self.logger.debug("Share Screen 0x04 status=\(pkt.status) (len=\(payload.count))")
            receiverReady = true
            wakeReadyWaiters()
            return
        }
        if payload.count >= 18 {
            let statusRaw = ANAWireCodec.readBE16(payload, at: 16)
            if statusRaw == 0x0010 || statusRaw == 0x0000 {
                receiverReady = true
                wakeReadyWaiters()
                return
            }
        }
        Self.logger.warning("Share Screen received 0x04 error packet (len=\(payload.count))")
        fatalClientError = true
        isActive = false
        wakeReadyWaiters()
        wakeARQWaiters()
    }

    private func wakeReadyWaiters() {
        guard !readyWaiters.isEmpty else { return }
        let waiters = readyWaiters
        readyWaiters.removeAll(keepingCapacity: true)
        for cont in waiters {
            cont.resume()
        }
    }

    // MARK: - Flow-Control Wait Helpers

    /// Pauses until the workstation has acknowledged enough packets for the 32-packet window.
    ///
    /// The original sender never goes past the window (`PROC_501.bin` `FUN_10007164`), and neither may this one:
    /// a packet that is no longer in the retransmission history can't be sent again, so the workstation could
    /// never catch up after a network gap. A workstation that stays silent ends the session.
    private func waitForARQWindowSpace() async throws {
        let deadline = ContinuousClock.now.advanced(by: options.acknowledgementTimeout)
        var attempt = 0
        while active && arqWindow.isWindowFull {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                isActive = false
                throw ANAClientError.timeout("Share Screen acknowledgement from the workstation")
            }
            let probe = ANAWireCodec.encodeScreenPacket(arqWindow.makeSyncProbe())
            try await session.sendRawDatagram(ANADatagram(handlerID: ANAOpcodes.screenData, payload: probe))
            // The answer can come while the probe is still being sent.
            guard active && arqWindow.isWindowFull else { return }
            await waitForARQSignal(timeout: .milliseconds(min(1000, 80 + attempt * 40)))
            attempt += 1
        }
    }

    /// Waits until the workstation confirms the classic batch that was just sent, for about one second.
    ///
    /// Asks again with `0x03 sub=4` when there is no answer in time, and at once after a NACK, whose missing
    /// packets were sent again. A batch that stays unconfirmed is noted, so that the next frame sends the whole
    /// picture. A workstation that says nothing at all for `acknowledgementTimeout` ends the session.
    private func waitForClassicBatchAck() async throws {
        let batch = arqWindow.lastSentSeq
        // The answer can come while the batch is still being sent. Then nothing is owed, however long the screen
        // stays unchanged from now on.
        guard active, arqWindow.lastAckedSeq < batch else { return }
        if classicAnswerOwedSince == nil { classicAnswerOwedSince = .now }
        for attempt in 0..<8 {
            let nacksBefore = arqWindow.nackCount
            if attempt > 0 {
                let probe = ANAWireCodec.encodeScreenPacket(arqWindow.makeSyncProbe())
                try? await session.sendRawDatagram(ANADatagram(handlerID: ANAOpcodes.screenData, payload: probe))
            }
            let end = ContinuousClock.now.advanced(by: .milliseconds(attempt == 0 ? 150 : 120))
            while active, arqWindow.lastAckedSeq < batch, arqWindow.nackCount == nacksBefore {
                let remaining = end - ContinuousClock.now
                guard remaining > .zero else { break }
                await waitForARQSignal(timeout: remaining)
            }
            guard active, arqWindow.lastAckedSeq < batch else { return }
            if let since = classicAnswerOwedSince, ContinuousClock.now - since >= options.acknowledgementTimeout {
                isActive = false
                throw ANAClientError.timeout("Share Screen acknowledgement from the workstation")
            }
        }
        lostClassicBatches.insert(batch)
    }

    /// Waits for the next `0x05` from the workstation, or anything that ends the sharing, but at most `timeout`.
    private func waitForARQSignal(timeout: Duration) async {
        let id = nextARQWaiterID
        nextARQWaiterID += 1
        // Wakes this wait only. Waking all would end a later wait when this timer is late.
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            await self?.wakeARQWaiter(id)
        }
        defer { timer.cancel() }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            arqWaiters[id] = cont
        }
    }

    private func wakeARQWaiter(_ id: UInt64) {
        arqWaiters.removeValue(forKey: id)?.resume()
    }

    private func wakeARQWaiters() {
        let waiters = arqWaiters.values
        arqWaiters.removeAll()
        for cont in waiters {
            cont.resume()
        }
    }
}

// MARK: - `ANASession` Share Screen Entrypoint & Dispatch Hooks

extension ANASession {
    /// Negotiate and start an authentic `NetCommander` Share Screen broadcast session
    /// (`0x23 sub=9` display query → `0x23 sub=4` Start Share Screen) to this authenticated workstation.
    ///
    /// - Parameters:
    ///   - options: Encoding mode, frame rate, scaling, and session options.
    ///   - sourceSize: Optional dimensions of the image/display being shared so target bounds
    ///     can be fitted cleanly inside the workstation's screen geometry.
    public func startShareScreen(
        options: ANAShareScreenOptions = ANAShareScreenOptions(),
        sourceSize: (width: Int, height: Int)? = nil
    ) async throws -> ANAShareScreenSession {
        guard !isClosed else { throw ANAClientError.sessionClosed }

        // Step 1: Query remote display geometry & busy state (`0x23 sub = 9`).
        var info = try await queryScreenInfo()
        // If an orphaned Share Screen session (`sub=4`) is lingering from a prior run, stop it first.
        // Note: `0x23 sub=9` reports the active sharer address in `observers[0]` (`Handler_0x23 case 9`).
        if info.subcommandRaw == ANAScreenShareSubcommand.startShareScreen.rawValue {
            let activeSharer = info.observers.first ?? transport.localNetAddress
            let stopOld = ANAWireCodec.encodeScreenControl(
                .stopShareScreen(
                    sessionID: info.sessionID,
                    clientIndex: options.clientIndex,
                    peerAddress: activeSharer
                )
            )
            _ = try? await sendStatusRPC(handlerID: ANAOpcodes.screenControl, payload: stopOld)
            try? await Task.sleep(for: .milliseconds(350))
            info = try await queryScreenInfo()
        }
        guard !info.isBusy else {
            throw ANAClientError.remoteError(.busy, "Workstation screen is busy")
        }

        // The workstation reports its own screen size, up to 65535x65535, and frames are scaled to it.
        let maxDimension = ANAConstants.maxScreenDimension
        let clientW = min(maxDimension, max(64, info.bounds.width > 0 ? info.bounds.width : 640))
        let clientH = min(maxDimension, max(64, info.bounds.height > 0 ? info.bounds.height : 480))
        let clientDepth = info.colorDepth > 0 ? info.colorDepth : 16

        let resolvedMode = options.mode.resolved(for: authTier, clientDepth: clientDepth)
        let desiredW = options.targetWidth ?? (options.scaleToFit ? clientW : (sourceSize?.width ?? clientW))
        let desiredH = options.targetHeight ?? (options.scaleToFit ? clientH : (sourceSize?.height ?? clientH))

        // Ensure even width (QuickDraw `rowBytes` invariant) and cap within client bounds if scaling.
        let clampedW = options.scaleToFit ? min(clientW, desiredW) : desiredW
        let clampedH = options.scaleToFit ? min(clientH, desiredH) : desiredH
        // Apple's tile decoder counts only the whole tiles of a row (width >> 5, `Remote Desktop` `FUN_00003bb0`), so
        // with any other width every row after the first would land in the wrong place. It cuts off the last row of
        // tiles by itself, so the height may be anything.
        let widthStep = resolvedMode == .tile16Bit ? 32 : 2
        let finalW = min(maxDimension, max(32, clampedW / widthStep * widthStep))
        let finalH = min(maxDimension, max(32, clampedH))

        let sid: UInt16 = options.sessionID != 0 ? options.sessionID : UInt16.random(in: 1...0x7FFF)
        let isFastNetwork = transport.maxPayloadSize > ANAConstants.maxDDPPayloadSize

        let shareSession = ANAShareScreenSession(
            session: self,
            sessionID: sid,
            targetWidth: finalW,
            targetHeight: finalH,
            clientDisplayWidth: clientW,
            clientDisplayHeight: clientH,
            clientColorDepth: clientDepth,
            encodingMode: resolvedMode,
            maxDatagramPayload: transport.maxPayloadSize,
            options: options
        )
        registerActiveShareScreen(shareSession)

        // Step 2: Send authentic `0x23 sub = 4` (Start Share Screen) control packet and await ACK.
        //
        // CRITICAL Classic Mac OS 9 compatibility (`Network Assistant Startup` v4.0.3
        // `PROC_1002.bin @ 0x0000103c`): unlike OS X `ARD Agent` (which falls back to `param_2`
        // when `peerAddress.type == 0`), Classic `PROC_1002.bin` unconditionally copies bytes
        // `+0..+9` (`peerAddress`) into `sharerAddress` (`0x66(a0)`). Passing `.empty` causes
        // Classic `Handler_0x03` (`FUN_00002484 @ 0x000024aa`) to reject every `0x03` datagram
        // and drops every `0x05` ARQ reply! Passing `transport.localNetAddress` satisfies BOTH
        // Classic `PROC_1002.bin` and OS X `ARD Agent` (`Handler_0x23 @ 0x00012550 case 4`).
        let startBounds = ANAQuickDrawRect(x: 0, y: 0, width: finalW, height: finalH)
        let startCtrl = ANAScreenShareControl.startShareScreen(
            sessionID: sid,
            clientIndex: options.clientIndex,
            bounds: startBounds,
            colorDepth: resolvedMode.wireColorDepth,
            isColor: info.isColor || resolvedMode.wireColorDepth > 1,
            fastNetwork: isFastNetwork,
            compressionFlag: false,
            scaleToFit: options.scaleToFit,
            observerCount: 1,
            sharerAddress: transport.localNetAddress
        )
        do {
            let startPayload = ANAWireCodec.encodeScreenControl(startCtrl)
            _ = try await sendStatusRPC(handlerID: ANAOpcodes.screenControl, payload: startPayload)
            try await shareSession.waitForReceiverReady(timeout: .seconds(10))
        } catch {
            clearActiveShareScreen(sessionID: sid)
            throw error
        }

        return shareSession
    }

    /// Local transport address (`ANANetAddress`) used as `sharerAddress` in `0x23 sub=4` / `sub=6`.
    internal nonisolated var localNetAddress: ANANetAddress {
        transport.localNetAddress
    }

    /// Low-level helper used by `ANAShareScreenSession` to transmit `0x03` / `0x23` datagrams.
    internal func sendRawDatagram(_ datagram: ANADatagram) async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        try await transport.send(datagram)
    }

    /// Register an active Share Screen session so incoming `0x05` ARQ, `0x23` leave, and `0x04`
    /// error datagrams are routed to it.
    internal func registerActiveShareScreen(_ shareSession: ANAShareScreenSession) {
        activeShareScreenSession = shareSession
    }

    /// Clear the active Share Screen session if its `sessionID` matches.
    internal func clearActiveShareScreen(sessionID: UInt16) {
        if activeShareScreenSession?.sessionID == sessionID {
            activeShareScreenSession = nil
        }
    }

    /// Route an incoming `0x05` ARQ datagram to the active Share Screen session, if any.
    internal func handleIncomingShareScreenARQ(_ payload: Data) {
        guard let shareSession = activeShareScreenSession,
              let arq = try? ANAWireCodec.decodeARQPacket(payload) else { return }
        Task { await shareSession.handleIncomingARQ(arq) }
    }

    /// Route an unsolicited `0x23` control datagram (e.g., `sub=7` client leave) to the active Share Screen session.
    internal func handleIncomingShareScreenControl(_ payload: Data) {
        guard let shareSession = activeShareScreenSession,
              let ctrl = try? ANAWireCodec.decodeScreenControl(payload) else { return }
        Task { await shareSession.handleIncomingControl(ctrl) }
    }

    /// Route an incoming `0x04` screen error datagram to the active Share Screen session.
    internal func handleIncomingShareScreenError(_ payload: Data) {
        guard let shareSession = activeShareScreenSession else { return }
        Task { await shareSession.handleIncomingScreenError(payload) }
    }
}
