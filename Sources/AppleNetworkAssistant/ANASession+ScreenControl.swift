// ANASession+ScreenControl.swift
// AppleNetworkAssistant
//
// Screen observe/control streaming (`0x23`), framebuffer/tile/rect/CLUT packet decoding (`0x03`),
// 32-packet selective-repeat ARQ acknowledgements (`0x05`), and unified mouse/keyboard input
// injection (`0x20`) for `ANASession`.
//
// Authoritative reverse-engineered specifications (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`):
// - Screen Sharing & ARQ: `0x23` (`ARD Agent` `Handler_0x23 @ 0x00012550`), `0x03` (`Remote Desktop`
//   `FUN_00003244`, `ARD Agent` `Handler_0x03`), `0x05` (`ARD Agent` `FUN_00035ea0`, `PROC_501.bin` `FUN_10002448`).
// - Unified Mouse/Keyboard Input: `0x20` (`Remote Desktop` `FUN_00062de8`, `ARD Agent` `FUN_0001b568`).

import Foundation
import Logging

extension ANASession {

    // MARK: - Screen Sharing (`0x23`, `0x03`, `0x05`) & Unified Input (`0x20`)

    /// Query the workstation's display QuickDraw `Rect`, color depth, busy state, and active
    /// viewers using `0x23 sub = 9` (`542` B; `ARD Agent` `Handler_0x23 @ 0x00012550`).
    public func queryScreenInfo() async throws -> ANAScreenShareControl {
        let payload = ANAWireCodec.encodeScreenControl(.queryDisplay())
        // Starting and stopping use the same opcode and are answered with a 2-byte status. An "OK" that arrives late is
        // not the answer to this question, but an error can be.
        let body = try await sendRPC(handlerID: ANAOpcodes.screenControl, payload: payload) { reply in
            reply.count >= ANAConstants.screenControlPacketSize || reply.contains { $0 != 0 }
        }
        if body.count < ANAConstants.screenControlPacketSize, let status = statusFromBody(body), status != .ok {
            throw ANAClientError.remoteError(status, "Screen query rejected")
        }
        do {
            return try ANAWireCodec.decodeScreenControl(body)
        } catch let wire as ANAWireError {
            throw ANAClientError.wireError(wire)
        }
    }

    /// Negotiate and start an authentic `NetCommander` screen-sharing stream (`0x23 sub=9` → `sub=1`),
    /// returning an `AsyncStream<ANAScreenFrame>` fed by `0x03` tile/rect/CLUT packets with automatic
    /// 32-packet `0x05` selective-repeat ARQ ACK/NACK replies!
    ///
    /// Throws `CancellationError` when ``stopObserving()`` is called, or the task is cancelled, before the start is sent.
    public func startObserving(
        controlMode: ANAScreenControlMode = .observe,
        useTileProtocol: Bool? = nil,
        scaleToThumbnail: Bool = false,
        sessionID: UInt16 = 0x0032
    ) async throws -> AsyncStream<ANAScreenFrame> {
        // Both use the same session ID, so a stop that is still under way would end the new session too.
        while let stop = screenStopTask { await stop.value }
        let stopCount = screenStopCount
        guard !isClosed else { throw ANAClientError.sessionClosed }
        // Classic ANA 3.x / 4.0 agents (`PROC_500.bin` / `PROC_501.bin`) stream legacy
        // scanline rect (`0x03 sub=2/3`) + planar CLUT (`sub=5`) frames, whereas ARD 1.0+
        // (`ARD Agent`) supports 32×32 RGB555 tile streams (`sub=0/1`). Auto-select based on
        // the negotiated `authTier` unless explicitly overridden.
        let effectiveTileProtocol = useTileProtocol ?? (authTier != .classicANA4 && authTier != .classicANA3)

        // Step 1: Query remote display geometry (`0x23 sub = 9`).
        var info = try await queryScreenInfo()
        // If an orphaned observe session is still open (subcommandRaw == 1), stop it first.
        if info.subcommandRaw == ANAScreenShareSubcommand.startObserveControl.rawValue && info.sessionID != 0 {
            let stopPayload = ANAWireCodec.encodeScreenControl(.stop(sessionID: info.sessionID))
            _ = try? await sendStatusRPC(handlerID: ANAOpcodes.screenControl, payload: stopPayload)
            try? await Task.sleep(for: .milliseconds(300))
            info = try await queryScreenInfo()
        }
        guard !info.isBusy else {
            throw ANAClientError.remoteError(.busy, "Workstation screen is busy")
        }
        let width = max(1, info.bounds.width > 0 ? info.bounds.width : 640)
        let height = max(1, info.bounds.height > 0 ? info.bounds.height : 480)
        let fb = try ANAFramebuffer(width: width, height: height)
        // While this waited for the answers, there was no session yet that a stop could have ended.
        try Task.checkCancellation()
        guard screenStopCount == stopCount else { throw CancellationError() }

        screenStreamContinuation?.finish()
        let (stream, continuation) = AsyncStream.makeStream(
            of: ANAScreenFrame.self,
            bufferingPolicy: .bufferingNewest(8)
        )
        screenFramebuffer = fb
        screenARQ = ANAScreenARQReceiver(sessionID: sessionID)
        activeScreenSessionID = sessionID
        lastSignOfLife = .now
        classicBatchFrameSeq = nil
        classicBatchReceivedMask = 0
        classicBatchEndsPicture = false
        activeScreenControlMode = controlMode
        screenTilesApplied = 0
        screenPictureComplete = false
        screenStreamContinuation = continuation

        // Step 2: Send `0x23 sub = 1` (Start Observe / Control).
        let startCtrl = ANAScreenShareControl.start(
            sessionID: sessionID,
            controlMode: controlMode,
            bounds: ANAQuickDrawRect(x: 0, y: 0, width: width, height: height),
            useTileProtocol: effectiveTileProtocol,
            scaleToThumbnail: scaleToThumbnail,
            observerAddress: transport.localNetAddress
        )
        let startPayload = ANAWireCodec.encodeScreenControl(startCtrl)
        do {
            _ = try await sendStatusRPC(handlerID: ANAOpcodes.screenControl, payload: startPayload)
        } catch {
            // Refused or no answer: nothing is shared, so `isObserving` must not say so.
            activeScreenSessionID = 0
            activeScreenControlMode = .observe
            screenFramebuffer = nil
            endScreenStream()
            throw error
        }
        return stream
    }

    /// Wait until a session opened by ``startObserving(controlMode:useTileProtocol:scaleToThumbnail:sessionID:)``
    /// accepts `0x20` input.
    ///
    /// A classic client answers `0x23 sub=1` at interrupt level and opens the session afterwards
    /// (it first measures the link with `0x2D` probes). It drops any `0x20` event that arrives
    /// before then: with clients 3.6.1 and 4.0.3 on Mac OS 8.1, typing right after the reply lost
    /// the first character. Input sent while the first picture is still arriving moves the pointer
    /// but its clicks are lost, so this waits for the whole picture: the `endOfFrame` that
    /// reaches the bottom of the screen in a classic stream, or as many 32×32 tiles as the screen has.
    ///
    /// - Parameter timeout: Longest wait. Input is still allowed afterwards, because a workstation
    ///   with an unchanged screen may have nothing to send.
    public func waitUntilControllable(timeout: Duration = .seconds(8)) async throws {
        let deadline = ContinuousClock.now + timeout
        while activeScreenSessionID != 0, !screenPictureComplete, ContinuousClock.now < deadline {
            guard !isClosed else { throw ANAClientError.sessionClosed }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Stop the active screen-sharing session (`0x23 sub = 3`) and finish the frame stream.
    ///
    /// ``startObserving(controlMode:useTileProtocol:scaleToThumbnail:sessionID:)`` waits until this is done.
    public func stopObserving() async throws {
        screenStopCount += 1
        if let stop = screenStopTask { return await stop.value }
        // A task of its own, so that it also finishes if the caller is cancelled.
        let stop = Task {
            await finishObserving()
            screenStopTask = nil
        }
        screenStopTask = stop
        await stop.value
    }

    private func finishObserving() async {
        let sid = activeScreenSessionID
        activeScreenSessionID = 0
        if !isClosed, sid != 0 {
            await waitForInputToArrive()
            // Wait for the `0x0000` reply to `0x23 sub=3` BEFORE closing the stream so the
            // workstation cleanly ends the session and removes the observe indicator.
            let payload = ANAWireCodec.encodeScreenControl(.stop(sessionID: sid))
            _ = try? await sendStatusRPC(handlerID: ANAOpcodes.screenControl, payload: payload)
        }
        endScreenStream()
    }

    /// Waits until the workstation has had time for the input sent last.
    ///
    /// A classic client replays queued `0x20` events later and drops those still waiting when `0x23 sub=3`
    /// arrives, so a click or key sent just before would be lost.
    internal func waitForInputToArrive() async {
        guard let sent = lastInputSent else { return }
        // A task of its own, so that it also waits if the caller is cancelled.
        await Task { try? await Task.sleep(until: sent + .milliseconds(500), clock: .continuous) }.value
    }

    /// Ends the stream when the observed workstation says that it stops (`0x23 sub=6`, or `sub=3`), as it does when its
    /// client quits (`docs/reverse-engineering/01-ana-ard.md` §5.1, `INIT_26.bin @ 0x5c28`).
    ///
    /// - Returns: Whether the packet was about the observed screen.
    internal func handleIncomingObserveControl(_ payload: Data) -> Bool {
        guard activeScreenSessionID != 0, let control = try? ANAWireCodec.decodeScreenControl(payload),
              control.sessionID == activeScreenSessionID, activeShareScreenSession?.sessionID != control.sessionID,
              control.subcommandRaw == ANAScreenShareSubcommand.remoteStop.rawValue
                || control.subcommandRaw == ANAScreenShareSubcommand.stopSession.rawValue else { return false }
        activeScreenSessionID = 0
        endScreenStream()
        return true
    }

    private func endScreenStream() {
        screenStreamContinuation?.finish()
        screenStreamContinuation = nil
        screenARQ = nil
    }

    /// Request an immediate full-screen or dirty-rectangle refresh (`0x23 sub = 0x0C`).
    public func requestDirtyRect(_ rect: ANAQuickDrawRect? = nil) async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let targetRect: ANAQuickDrawRect
        if let rect {
            targetRect = rect
        } else if let fb = screenFramebuffer {
            targetRect = ANAQuickDrawRect(x: 0, y: 0, width: fb.width, height: fb.height)
        } else {
            targetRect = ANAQuickDrawRect(x: 0, y: 0, width: 640, height: 480)
        }
        let sid = activeScreenSessionID != 0 ? activeScreenSessionID : 0x0032
        let payload = ANAWireCodec.encodeScreenControl(.requestDirtyRect(sessionID: sid, rect: targetRect))
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.screenControl, payload: payload))
    }

    /// Send an authentic opcode `0x20` unified mouse/keyboard input event (automatically
    /// cleartext 40 B on Classic tiers or AES-128-ECB 48 B on ARD 1.2 DHEX sessions!).
    public func sendInputEvent(_ event: ANAInputEvent) async throws {
        guard !isClosed else { throw ANAClientError.sessionClosed }
        let payload = try ANAWireCodec.encodeInputEvent(event, cipher: sessionCipher)
        try await transport.send(ANADatagram(handlerID: ANAOpcodes.inputEvent, payload: payload))
        lastInputSent = .now
    }

    /// Convenience helper translating a high-level `ANAMouseEvent` into an authentic `0x20` input datagram.
    public func sendMouseEvent(_ event: ANAMouseEvent) async throws {
        let sequence = inputSequence
        inputSequence &+= 1
        try await sendInputEvent(event.toInputEvent(sequence: sequence))
    }

    /// Convenience helper translating a high-level `ANAKeyEvent` into an authentic `0x20` input datagram.
    public func sendKeyEvent(_ event: ANAKeyEvent, at location: ANAQuickDrawPoint = ANAQuickDrawPoint(v: 0, h: 0)) async throws {
        let seq = inputSequence
        inputSequence &+= 1
        try await sendInputEvent(event.toInputEvent(location: location, sequence: seq))
    }

    // MARK: - Screen Data Decoding & Selective-Repeat ARQ

    /// Decode an incoming `0x03` screen-sharing datagram, update `screenFramebuffer`, yield
    /// updated frames to `screenStreamContinuation`, and emit `0x05` selective-repeat ARQ replies.
    internal func handleIncomingScreenData(_ payload: Data) {
        let pkt: ANAScreenPacket
        do {
            pkt = try ANAWireCodec.decodeScreenPacket(payload)
        } catch {
            Self.logger.warning("Failed to decode 0x03 screen packet (len=\(payload.count)): \(error)")
            return
        }
        guard var fb = screenFramebuffer else { return }
        lastSignOfLife = .now
        unansweredProbes = 0
        // Hold the only reference while drawing, so a packet changes the pixels in place instead of copying them all.
        screenFramebuffer = nil
        defer { screenFramebuffer = fb }

        switch pkt {
        case .tileStream(let sub, let sid, let seq, let cursor, let tileData, let splitCont, let splitTail):
            if var arq = screenARQ {
                let (ordered, arqReply) = arq.receiveTilePacket(
                    sequence: seq,
                    tileData: tileData,
                    splitContinueBytes: splitCont,
                    splitTailOffset: splitTail,
                    cursor: cursor
                )
                screenARQ = arq
                var totalTiles = 0
                for item in ordered {
                    let orderedPkt = ANAScreenPacket.tileStream(
                        subType: sub,
                        sessionID: sid,
                        packetSeq: item.sequence,
                        cursor: item.cursor,
                        tileData: item.data,
                        splitContinueBytes: item.splitContinueBytes,
                        splitTailOffset: item.splitTailOffset
                    )
                    do {
                        totalTiles += try fb.apply(orderedPkt)
                    } catch {
                        Self.logger.warning("Failed to apply tile packet seq=\(item.sequence) len=\(item.data.count) cont=\(item.splitContinueBytes) tail=\(item.splitTailOffset): \(error)")
                    }
                }
                screenTilesApplied += totalTiles
                if screenTilesApplied >= ((fb.width + 31) / 32) * ((fb.height + 31) / 32) {
                    screenPictureComplete = true
                }
                if !ordered.isEmpty {
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: arq.lastInOrderSeq, framebuffer: fb, appliedTileCount: totalTiles)
                    )
                }
                if let reply = arqReply {
                    let replyDgram = ANADatagram(
                        handlerID: ANAOpcodes.screenARQ,
                        payload: ANAWireCodec.encodeARQPacket(reply)
                    )
                    let xport = self.transport
                    Task { try? await xport.send(replyDgram) }
                }
            } else {
                do {
                    let applied = try fb.apply(pkt)
                    screenTilesApplied += applied
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: seq, framebuffer: fb, appliedTileCount: applied)
                    )
                } catch {
                    Self.logger.warning("Failed to apply tile packet seq=\(seq): \(error)")
                }
            }

        case .arqProbe(_, _, let latestSeq):
            if var arq = screenARQ {
                let reply = arq.handleProbe(latestSeq: latestSeq)
                screenARQ = arq
                let replyDgram = ANADatagram(
                    handlerID: ANAOpcodes.screenARQ,
                    payload: ANAWireCodec.encodeARQPacket(reply)
                )
                let xport = self.transport
                Task { try? await xport.send(replyDgram) }
            }

        case .legacyRect(let subType, let sid, _, _, let frameSeq, let pktIdx, let lastPktIdx, let rect, _, let endOfFrame, _, _, _):
            if frameSeq != classicBatchFrameSeq { beginClassicBatch(frameSeq) }
            if pktIdx < 32 {
                classicBatchReceivedMask |= (UInt32(1) << UInt32(pktIdx))
            }
            if let applied = try? fb.apply(pkt) {
                if applied > 0 {
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: fb.lastSequence, framebuffer: fb, appliedTileCount: applied)
                    )
                }
            }
            let batchComplete = missingClassicPackets(lastPacketIndex: lastPktIdx) == 0
            // Every band ends with `endOfFrame`, so only the band at the bottom of the screen ends the
            // picture, and only once a retransmission has filled any gap in its batch.
            if endOfFrame, Int(rect.bottom) >= fb.height { classicBatchEndsPicture = true }
            if classicBatchEndsPicture, batchComplete { screenPictureComplete = true }
            // Acknowledge immediately at batch boundary (`pktIdx == lastPktIdx || endOfFrame`),
            // or as soon as a `sub=3` retransmission fills the final missing packet (`ARD Agent`
            // `Handler_0x03` line 220: `bVar12 = (*param_3 == 3)`).
            if pktIdx == lastPktIdx || endOfFrame || (subType == 3 && batchComplete) {
                sendClassicBatchARQ(sessionID: sid, frameSeq: frameSeq, lastPacketIndex: lastPktIdx)
            }

        case .clutUpdate(let sid, let frameSeq, let chunkIdx, let lastChunkIdx, _, _, _, _):
            // A palette is a batch too: 256 colors take two packets, and either can get lost.
            if frameSeq != classicBatchFrameSeq { beginClassicBatch(frameSeq) }
            if chunkIdx < 32 { classicBatchReceivedMask |= UInt32(1) << UInt32(chunkIdx) }
            if let applied = try? fb.apply(pkt) {
                if applied > 0 {
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: fb.lastSequence, framebuffer: fb, appliedTileCount: applied)
                    )
                }
            }
            if chunkIdx == lastChunkIdx || missingClassicPackets(lastPacketIndex: lastChunkIdx) == 0 {
                sendClassicBatchARQ(sessionID: sid, frameSeq: frameSeq, lastPacketIndex: lastChunkIdx)
            }

        case .monoCursor, .colorCursor:
            // Per `ARD Agent` `Handler_0x03 case 0xb / 0xc`, cursor packets update cursor state
            // without sending an opcode `0x05` ARQ ACK.
            if let applied = try? fb.apply(pkt) {
                screenTilesApplied += applied
                if applied > 0 {
                    screenStreamContinuation?.yield(
                        ANAScreenFrame(sequence: fb.lastSequence, framebuffer: fb, appliedTileCount: applied)
                    )
                }
            }

        case .flush(let sid, let frameSeq, let lastPktIdx):
            // Classic ANA 4.0 `PROC_501.bin` (`FUN_10002448`) sends a `sub=4` probe if our
            // batch ACK/NACK or the batch's last packet was lost. Reply with selective NACK
            // (`0x0012`) for any missing packets in the active `frameSeq`, or ACK (`0x0010`)
            // once the batch is complete (`ARD Agent` `Handler_0x03 case 4` -> `FUN_00035c24`).
            // A batch that is newer than the last one was lost completely.
            let isNewer = classicBatchFrameSeq.map { Int32(bitPattern: frameSeq &- $0) > 0 } ?? true
            if isNewer { beginClassicBatch(frameSeq) }
            if frameSeq == classicBatchFrameSeq {
                sendClassicBatchARQ(sessionID: sid, frameSeq: frameSeq, lastPacketIndex: lastPktIdx)
            } else {
                sendClassicFrameAck(sessionID: sid, frameSeq: frameSeq, lastPacketIndex: lastPktIdx)
            }

        case .stop:
            screenStreamContinuation?.finish()
            screenStreamContinuation = nil

        case .keepalive:
            break
        }
    }

    private func beginClassicBatch(_ frameSeq: UInt32) {
        classicBatchFrameSeq = frameSeq
        classicBatchReceivedMask = 0
        classicBatchEndsPicture = false
    }

    /// The packets of the current batch that have not arrived, as bits `1 << pktIdx`.
    private func missingClassicPackets(lastPacketIndex: UInt16) -> UInt32 {
        let count = min(32, Int(lastPacketIndex) + 1)
        let expected: UInt32 = count >= 32 ? 0xFFFF_FFFF : ((UInt32(1) << UInt32(count)) - 1)
        return expected & ~classicBatchReceivedMask
    }

    /// Send an authentic 22-byte opcode `0x05` ACK (`0x0010`) or selective NACK (`0x0012`)
    /// for a Classic ANA 3.x/4.0 `sub=2/3` packet batch (`PROC_501.bin` `FUN_10002448`:
    /// `local_2c[0]` uses LSB-first `1 << pktIdx` for `pktIdx = 0...min(31, lastPacketIndex)`).
    private func sendClassicBatchARQ(sessionID: UInt16, frameSeq: UInt32, lastPacketIndex: UInt16) {
        let missingMask = missingClassicPackets(lastPacketIndex: lastPacketIndex)
        let pkt = ANAARQPacket(
            sessionID: sessionID,
            sequence: frameSeq,
            lastPacketIndex: lastPacketIndex,
            status: missingMask == 0 ? .ack : .nack,
            missingBitmask: missingMask
        )
        let replyDgram = ANADatagram(
            handlerID: ANAOpcodes.screenARQ,
            payload: ANAWireCodec.encodeARQPacket(pkt)
        )
        let xport = self.transport
        Task { try? await xport.send(replyDgram) }
    }

    /// Send an authentic 22-byte opcode `0x05` cumulative ACK (`status = 0x0010`) for
    /// Classic ANA 3.x/4.0 frame-based updates (`sub=2/3/4/5`; `PROC_501.bin @ 0x10002448`).
    private func sendClassicFrameAck(sessionID: UInt16, frameSeq: UInt32, lastPacketIndex: UInt16) {
        let ack = ANAARQPacket(
            sessionID: sessionID,
            sequence: frameSeq,
            lastPacketIndex: lastPacketIndex,
            status: .ack
        )
        let replyDgram = ANADatagram(
            handlerID: ANAOpcodes.screenARQ,
            payload: ANAWireCodec.encodeARQPacket(ack)
        )
        let xport = self.transport
        Task { try? await xport.send(replyDgram) }
    }
}
