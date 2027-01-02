// TimbuktuScreenSession.swift
// TimbuktuProtocol
//
// An open Timbuktu session that shows or controls a screen.

import Foundation
import AppleTalkCore
import Logging
import ClassicMacFormats
public import Utilities

private let clientLogger = Logger(label: "com.codebutler.aftertalk.timbuktu.client")

// MARK: - Active Screen-Sharing Session (Observe / Control)

/// An active Timbuktu Pro Observe or Control screen-sharing session.
///
/// Continuously drains the host's QDP framebuffer stream on a background task, updates
/// the RGBA8888 framebuffer via ``TimbuktuQDPDecoder``, responds to host control opcodes
/// (`0x81` FontList → `0x03` clear-all bitmap fallback, `0x82` host capabilities, `0x80` keepalive,
/// `0xFE` disconnect), and transmits mouse & keyboard control events when opened in `.control` mode.
public actor TimbuktuScreenSession {
    /// Negotiated session parameters from `0x0023 / 0x07` or legacy `0x22`.
    public nonisolated let setupReply: TimbuktuSessionSetupReply
    /// Requested screen mode (`.observe` or `.control`).
    public nonisolated let mode: TimbuktuScreenMode
    /// Host info retrieved prior to opening the session.
    public nonisolated let hostInfo: TimbuktuHostInfo

    private let stream: any TimbuktuStreamTransport
    private let decoder: TimbuktuQDPDecoder
    private var readerTask: Task<Void, Never>?
    private var isClosed = false
    private var isTransportReleased = false
    private var useCompactKeys = false
    private var hostCapabilities: UInt32 = 0
    private var pendingFontClears: [(fontID: Int16, clearMask0: UInt16, clearMask1: UInt16, clearMask2: UInt16)] = []
    private var eventWhenTicks: UInt32 = 1
    private var frameWaiters: [(id: UUID, afterSeq: UInt64, cont: CheckedContinuation<TimbuktuFrame, any Error>)] = []
    private var pendingFrameWaiterIDs: Set<UUID> = []
    private var cancelledFrameWaiters: [UUID: any Error] = [:]
    private var streamContinuations: [UUID: AsyncStream<TimbuktuFrame>.Continuation] = [:]
    private var terminalError: (any Error)?

    internal init(
        stream: any TimbuktuStreamTransport,
        hostInfo: TimbuktuHostInfo,
        setupReply: TimbuktuSessionSetupReply,
        mode: TimbuktuScreenMode,
        initialDepth: Int = 8
    ) {
        self.stream = stream
        self.hostInfo = hostInfo
        self.setupReply = setupReply
        self.mode = mode
        let initW = setupReply.screenWidth > 0 ? setupReply.screenWidth : 640
        let initH = setupReply.screenHeight > 0 ? setupReply.screenHeight : 480
        self.decoder = TimbuktuQDPDecoder(
            initialWidth: initW,
            initialHeight: initH,
            initialDepth: initialDepth
        )
        // Hosts running ScreenShare v9+ typically accept compact 0x06 keys once advertised in 0x82.
        self.useCompactKeys = false
    }

    /// Starts the background QDP stream reader task.
    internal func startReading() {
        guard readerTask == nil else { return }
        readerTask = Task { [weak self] in
            guard let self else { return }
            await self.runReadLoop()
        }
    }

    /// Returns the latest decoded RGBA8888 framebuffer snapshot.
    public func latestFrame() -> TimbuktuFrame {
        decoder.snapshot()
    }

    /// Returns a live stream of decoded ``TimbuktuFrame`` updates as they arrive from the host.
    public func frames() -> AsyncStream<TimbuktuFrame> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(2)) { continuation in
            self.streamContinuations[id] = continuation
            let current = self.decoder.snapshot()
            if current.sequenceNumber > 0 {
                continuation.yield(current)
            }
            if self.isClosed {
                continuation.finish()
                self.streamContinuations.removeValue(forKey: id)
            }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeStreamContinuation(id: id) }
            }
        }
    }

    private func removeStreamContinuation(id: UUID) {
        streamContinuations.removeValue(forKey: id)
    }

    /// Waits until the decoder produces a frame with `sequenceNumber > afterSequence` or `timeout` elapses.
    public func waitForFrame(
        afterSequence: UInt64 = 0,
        timeout: Duration = .seconds(5)
    ) async throws -> TimbuktuFrame {
        let current = decoder.snapshot()
        if current.sequenceNumber > afterSequence {
            return current
        }
        if isClosed {
            throw terminalError ?? TimbuktuError.sessionClosed
        }
        try Task.checkCancellation()

        let waiterID = UUID()
        pendingFrameWaiterIDs.insert(waiterID)
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.failFrameWaiter(
                id: waiterID,
                error: TimbuktuError.timeout("Waiting for QDP framebuffer update")
            )
        }
        defer {
            timeoutTask.cancel()
            pendingFrameWaiterIDs.remove(waiterID)
            cancelledFrameWaiters.removeValue(forKey: waiterID)
        }

        // Register the continuation directly on this actor so there is zero
        // unstructured Task scheduling hop before waiting, and record early
        // timeouts/cancellations in `cancelledFrameWaiters` to prevent hangs.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                pendingFrameWaiterIDs.remove(waiterID)
                let latest = decoder.snapshot()
                if latest.sequenceNumber > afterSequence {
                    cancelledFrameWaiters.removeValue(forKey: waiterID)
                    cont.resume(returning: latest)
                    return
                }
                if isClosed {
                    cancelledFrameWaiters.removeValue(forKey: waiterID)
                    cont.resume(throwing: terminalError ?? TimbuktuError.sessionClosed)
                    return
                }
                if let earlyError = cancelledFrameWaiters.removeValue(forKey: waiterID) {
                    cont.resume(throwing: earlyError)
                    return
                }
                frameWaiters.append((id: waiterID, afterSeq: afterSequence, cont: cont))
            }
        } onCancel: {
            timeoutTask.cancel()
            Task { await self.failFrameWaiter(id: waiterID, error: CancellationError()) }
        }
    }

    /// Waits until the host has drawn its screen, and returns it.
    ///
    /// The picture comes in parts. It is done when every pixel was drawn and then nothing came for
    /// `settleDuration`. While parts are missing, a longer pause is allowed, because the host may be slow, or may
    /// have left out what is white anyway. After `timeout` the picture is returned as it is, see
    /// ``TimbuktuFrame/isFullyDrawn``. Throws `TimbuktuError.timeout` if nothing was drawn until then.
    public func waitForPicture(
        timeout: Duration = .seconds(10),
        settleDuration: Duration = .milliseconds(450)
    ) async throws -> TimbuktuFrame {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        // The first updates only set the screen's size and colors. A slow Mac needs a while to draw after them.
        var frame = try await waitForFrame(afterSequence: 0, timeout: timeout)
        while !frame.hasPicture {
            frame = try await waitForFrame(afterSequence: frame.sequenceNumber, timeout: max(.zero, deadline - .now))
        }
        // A screen that never rests, such as one with a clock, is returned 3 seconds after it was first complete.
        var settleEnd: ContinuousClock.Instant?
        while true {
            if frame.isFullyDrawn, settleEnd == nil { settleEnd = .now + .seconds(3) }
            let end = min(deadline, settleEnd ?? deadline)
            let pause = frame.isFullyDrawn ? settleDuration : max(settleDuration, .seconds(2))
            let remaining = min(pause, end - .now)
            guard remaining > .zero else { return frame }
            do {
                frame = try await waitForFrame(afterSequence: frame.sequenceNumber, timeout: remaining)
            } catch TimbuktuError.timeout {
                return frame
            }
        }
    }

    private func failFrameWaiter(id: UUID, error: any Error) {
        if let idx = frameWaiters.firstIndex(where: { $0.id == id }) {
            let entry = frameWaiters.remove(at: idx)
            entry.cont.resume(throwing: error)
        } else if pendingFrameWaiterIDs.contains(id) && !isClosed {
            cancelledFrameWaiters[id] = error
        }
    }

    // MARK: - Control Input Methods

    /// Sends a raw ``TimbuktuInputEvent`` to the host (requires `.control` mode).
    ///
    /// Citation: `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10002ed8..0x100033a4`.
    public func sendInput(_ event: TimbuktuInputEvent) async throws {
        guard !isClosed else { throw TimbuktuError.sessionClosed }
        eventWhenTicks &+= 1
        let wire = TimbuktuWire.encodeStreamInput(
            event,
            useCompactKeys: useCompactKeys,
            eventWhenTicks: eventWhenTicks
        )
        try await stream.send(wire)
    }

    /// Moves the remote cursor to `(x, y)` in remote screen coordinates.
    public func moveMouse(x: Int16, y: Int16) async throws {
        try await sendInput(.mouseMove(x: x, y: y))
    }

    /// Moves the cursor to `(x, y)` and performs a mouse down + mouse up click.
    public func click(
        x: Int16,
        y: Int16,
        modifiers: TimbuktuModifiers = [],
        holdDuration: Duration = .milliseconds(70)
    ) async throws {
        try await sendInput(.mouseMove(x: x, y: y))
        if holdDuration > .zero {
            try await Task.sleep(for: .milliseconds(35))
        }
        try await sendInput(.mouseButton(x: x, y: y, down: true, modifiers: modifiers))
        if holdDuration > .zero {
            try await Task.sleep(for: holdDuration)
        }
        try await sendInput(.mouseButton(x: x, y: y, down: false, modifiers: modifiers))
    }

    /// Performs a double-click at `(x, y)` with `when = 0` coalescing semantics
    /// (`ScreenSharingHost @ 0x10002f30`).
    public func doubleClick(
        x: Int16,
        y: Int16,
        modifiers: TimbuktuModifiers = []
    ) async throws {
        try await click(x: x, y: y, modifiers: modifiers, holdDuration: .milliseconds(25))
        try await Task.sleep(for: .milliseconds(60))
        try await click(x: x, y: y, modifiers: modifiers, holdDuration: .milliseconds(25))
    }

    /// Sends a single key press + release using Classic Mac ADB virtual keycode and MacRoman byte.
    public func pressKey(
        adbKeyCode: UInt8,
        character: UInt8,
        modifiers: TimbuktuModifiers = [],
        holdDuration: Duration = .milliseconds(25)
    ) async throws {
        try await sendInput(.key(adbKeyCode: adbKeyCode, character: character, isKeyUp: false, modifiers: modifiers))
        if holdDuration > .zero {
            try await Task.sleep(for: holdDuration)
        }
        try await sendInput(.key(adbKeyCode: adbKeyCode, character: character, isKeyUp: true, modifiers: modifiers))
    }

    /// Sends an ordered sequence of Classic Mac ADB key transitions (modifier-down →
    /// primary-key-down → primary-key-up → reverse modifier-up) over Timbuktu Control mode.
    ///
    /// Citation: `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10002ed8..0x100033a4`;
    /// *Inside Macintosh: Macintosh Toolbox Essentials*, Ch. 2 Fig. 2-10.
    public func sendKeySequence(
        _ steps: [ClassicMacKeyEventStep],
        stepDelay: Duration = .milliseconds(15)
    ) async throws {
        for (index, step) in steps.enumerated() {
            let mods = TimbuktuModifiers(rawValue: step.modifiers.rawValue)
            try await sendInput(.key(
                adbKeyCode: step.adbKeyCode,
                character: step.macRomanChar,
                isKeyUp: step.isKeyUp,
                modifiers: mods
            ))
            if stepDelay > .zero && index + 1 < steps.count {
                try await Task.sleep(for: stepDelay)
            }
        }
    }

    /// Sends a curated Classic Mac special key combination (e.g. `Cmd+Shift+3`,
    /// `Cmd+Opt+Esc`, `Cmd+Power`, `Cmd+Tab`, `F1`–`F15`, `Help`, `Clear`, `Del`)
    /// with proper modifier down/up ordering over Timbuktu Control mode.
    public func sendSpecialKeyCombo(_ combo: ClassicMacSpecialKeyCombo) async throws {
        try await sendKeySequence(combo.eventSteps)
    }

    /// Resolves a named key, curated combo (e.g. `"cmd+shift+3"`, `"cmd+opt+esc"`, `"f13"`,
    /// `"help"`, `"clear"`, `"del"`), or single character and sends it with optional
    /// modifiers in strict modifier down/up order.
    @discardableResult
    public func sendKeyCombo(
        key: String,
        modifiers: TimbuktuModifiers = []
    ) async throws -> (adbKeyCode: UInt8, character: UInt8, modifiers: TimbuktuModifiers) {
        let trimmed = String(key.drop(while: { $0.isWhitespace || $0.isNewline })
            .reversed().drop(while: { $0.isWhitespace || $0.isNewline }).reversed())
        let adbCode: UInt8
        let charByte: UInt8
        var effectiveMods = modifiers

        if let combo = ClassicMacSpecialKeyCombo.parse(trimmed) {
            adbCode = combo.adbKeyCode
            charByte = combo.macRomanChar
            effectiveMods.formUnion(TimbuktuModifiers(rawValue: combo.modifiers.rawValue))
        } else if let named = ClassicMacSpecialKeyCombo.resolveNamedKey(trimmed) {
            adbCode = named.adbKeyCode
            charByte = named.macRomanChar
        } else if key == " " {
            adbCode = ClassicMacADBKeyCode.space
            charByte = 0x20
        } else if let scalar = trimmed.unicodeScalars.first, trimmed.unicodeScalars.count == 1 {
            let mapped = TimbuktuADBKeyMap.lookup(scalar)
            adbCode = mapped.adbKeyCode
            charByte = mapped.character
            effectiveMods.formUnion(mapped.modifiers)
        } else {
            throw TimbuktuError.malformedPacket("Unsupported Classic Mac key '\(key)'")
        }

        let steps = ClassicMacKeySequence.build(
            adbKeyCode: adbCode,
            macRomanChar: charByte,
            modifiers: ClassicMacModifiers(rawValue: effectiveMods.rawValue)
        )
        try await sendKeySequence(steps)
        return (adbCode, charByte, effectiveMods)
    }

    /// True if the remote Timbuktu host advertised ``TimbuktuConstants/hostCapClipboard``
    /// (`0x04000000`) in its ScreenShare `0x82` capabilities message.
    public var supportsClipboard: Bool {
        (hostCapabilities & TimbuktuConstants.hostCapClipboard) != 0
    }

    /// Types an ASCII/MacRoman string into the remote Classic Mac using authentic US Mac ADB
    /// virtual keycodes (`Inside Macintosh: Toolbox Essentials` Fig. 2-10).
    public func typeText(_ text: String, interKeyDelay: Duration = .milliseconds(30)) async throws {
        for scalar in text.unicodeScalars {
            let (code, charByte, mods) = TimbuktuADBKeyMap.lookup(scalar)
            try await pressKey(adbKeyCode: code, character: charByte, modifiers: mods, holdDuration: .milliseconds(15))
            if interKeyDelay > .zero {
                try await Task.sleep(for: interKeyDelay)
            }
        }
    }

    /// Types host clipboard text as keystrokes into the remote Classic Mac (fallback for System 6
    /// or older Timbuktu hosts that do not advertise ``TimbuktuConstants/hostCapClipboard``).
    ///
    /// Normalizes `\r\n` and `\n` to Classic Mac Return (`0x0D`) before emitting ADB keystrokes.
    /// Returns the number of keystrokes transmitted. Cancelling stops it after a whole key.
    @discardableResult
    public func typeClipboardText(_ text: String, interKeyDelay: Duration = .milliseconds(25)) async throws -> Int {
        let normalized = MacClipboardCodec.normalizeLineEndingsToCR(text)
        var count = 0
        for scalar in normalized.unicodeScalars {
            let (code, charByte, mods) = TimbuktuADBKeyMap.lookup(scalar)
            try Task.checkCancellation()
            // Not cancelled between the two halves of a key, which would leave it pressed on the Mac.
            try await Task {
                try await pressKey(adbKeyCode: code, character: charByte, modifiers: mods, holdDuration: .milliseconds(15))
            }.value
            count += 1
            if interKeyDelay > .zero {
                try await Task.sleep(for: interKeyDelay)
            }
        }
        return count
    }

    /// Gracefully closes the screen-sharing session and stops the reader task.
    ///
    /// Safe to call at any time, including after the host ended the session.
    public func close() async {
        readerTask?.cancel()
        readerTask = nil
        await endSession(error: terminalError ?? TimbuktuError.sessionClosed)
    }

    /// Marks the session closed, fails pending waiters, and releases the transport exactly once,
    /// whether the client or the host ended the session.
    private func endSession(error: any Error) async {
        if !isClosed {
            isClosed = true
            finishWaiters(error: error)
        }
        guard !isTransportReleased else { return }
        isTransportReleased = true
        await stream.close()
    }

    // MARK: - Background QDP Read Loop

    private func runReadLoop() async {
        while !isClosed && !Task.isCancelled {
            do {
                guard let chunk = try await stream.receive(maxBytes: 16384) else {
                    await endSession(error: TimbuktuError.sessionClosed)
                    return
                }
                guard !chunk.isEmpty else { continue }
                let (controls, updated) = try decoder.feed(chunk)
                for ctrl in controls {
                    try await handleControlMessage(ctrl)
                }
                // Rendering copies the whole screen, so skip it while nobody is watching.
                if updated && !(frameWaiters.isEmpty && streamContinuations.isEmpty) {
                    notifyFrame(decoder.snapshot())
                }
            } catch {
                if !isClosed {
                    clientLogger.debug("Timbuktu screen stream ended: \(error)")
                    terminalError = error
                    await endSession(error: error)
                }
                return
            }
        }
    }

    /// Responds to ScreenShare host-to-client control messages (`0x80`..`0x83`, `0xFE`).
    private func handleControlMessage(_ message: TimbuktuStreamControlMessage) async throws {
        switch message {
        case .modeChanged(let isControl, let cursorX, let cursorY):
            clientLogger.debug("Host modeChanged isControl=\(isControl) cursor=(\(cursorX),\(cursorY))")
        case .hostFont(let fontID, _, _, _, _, let isSentinel):
            // Reply with opcode 0x03 clearing every advertised font bitmask so the host renders
            // all text as pure QuickDraw bitmaps (no local Mac `'FOND'` table required).
            // Citation: `ScreenSharingHost @ 0x10003034`, `ScreenShare_Client @ 0x1001e318`.
            if isSentinel {
                pendingFontClears.append((0, 0, 0, 0))
                let reply = TimbuktuWire.encodeFontIntersect(entries: pendingFontClears)
                pendingFontClears.removeAll()
                try await stream.send(reply)
            } else if pendingFontClears.count < Int(Int16.max) - 1 {
                // Cap pending font entries below Int16.max so malformed hosts cannot overflow the
                // 16-bit entry count header in `encodeFontIntersect`.
                pendingFontClears.append((fontID, 0xFFFF, 0xFFFF, 0xFFFF))
            }
        case .hostCapabilities(let flags):
            hostCapabilities = flags
            useCompactKeys = (flags & TimbuktuConstants.hostCapCompactKeys) != 0
            clientLogger.debug("Host caps=0x\(String(flags, radix: 16)) compactKeys=\(useCompactKeys)")
        case .cursorMoved:
            break
        case .hostDisconnect:
            await endSession(error: TimbuktuError.sessionClosed)
        }
    }

    private func notifyFrame(_ frame: TimbuktuFrame) {
        var remaining: [(id: UUID, afterSeq: UInt64, cont: CheckedContinuation<TimbuktuFrame, any Error>)] = []
        for waiter in frameWaiters {
            if frame.sequenceNumber > waiter.afterSeq {
                waiter.cont.resume(returning: frame)
            } else {
                remaining.append(waiter)
            }
        }
        frameWaiters = remaining
        for cont in streamContinuations.values {
            cont.yield(frame)
        }
    }

    private func finishWaiters(error: any Error) {
        let pending = frameWaiters
        frameWaiters.removeAll()
        pendingFrameWaiterIDs.removeAll()
        cancelledFrameWaiters.removeAll()
        for waiter in pending {
            waiter.cont.resume(throwing: error)
        }
        let streams = streamContinuations
        streamContinuations.removeAll()
        for cont in streams.values {
            cont.finish()
        }
    }
}
