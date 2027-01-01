// TimbuktuClient.swift
// TimbuktuProtocol
//
// High-level async/await Farallon / Netopia Timbuktu Pro client implementing:
// - AppleTalk NBP host discovery (`"Timbuktu Host"`, `"Timbuktu Host Windows"`, `"Timbuktu"`)
// - Host Info Query (`0x0023 / 0x00` with automatic legacy `0x0020 / 0x00` fallback)
// - Authenticated 2-step (`0x0023 / 0x07` + 16-byte stream bind) and legacy 1-step (`0x22`)
//   session setup supporting Guest, Registered User (double-pass FIPS 46-3 DES), Old Guest
//   password, and Ask Permission modes
// - Live Observe & Control screen-sharing sessions (`TimbuktuScreenSession`) with real-time
//   QDP framebuffer decoding, cursor tracking, and mouse/keyboard injection
// - FlashNotes & Send File delivery (`Service ID 2`, `0xFF`..`0xFE`, mandatory 46+8 B header)
//
// Authoritative reverse-engineered specification:
// `docs/reverse-engineering/11-timbuktu.md` §§2–6.

import Foundation
public import AppleTalkCore
import Logging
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

// MARK: - High-Level Timbuktu Client

/// High-level client for Farallon / Netopia Timbuktu Pro over AppleTalk and TCP/IP.
public enum TimbuktuClient {

    // MARK: - AppleTalk NBP Discovery

    /// Discovers Timbuktu hosts on `node` by querying `"Timbuktu Host"`, `"Timbuktu Host Windows"`,
    /// and legacy `"Timbuktu"` via NBP (*Inside AppleTalk*, Ch. 7;
    /// `AppleTalk_Transport_DropIn.pef @ 0x1000f159`).
    public static func discoverHosts(
        on node: AppleTalkNode,
        zone: String = "*",
        nbpTypes: [String] = TimbuktuConstants.discoveryNBPTypes,
        interface: String = "",
        timeout: Duration = .seconds(2),
        interval: Duration = .milliseconds(250)
    ) async throws -> [TimbuktuEndpoint] {
        var byAddress: [AppleTalkAddress: TimbuktuEndpoint] = [:]
        for nbpType in nbpTypes {
            let tuples = try await node.lookup(
                object: "=",
                type: nbpType,
                zone: zone,
                timeout: timeout,
                interval: interval
            )
            for tuple in tuples {
                let addr = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                let resolvedZone = (tuple.zone.isEmpty || tuple.zone == "*") ? zone : tuple.zone
                byAddress[addr] = TimbuktuEndpoint(
                    name: tuple.object,
                    nbpType: tuple.type.isEmpty ? nbpType : tuple.type,
                    zone: resolvedZone,
                    address: .appleTalk(addr),
                    interface: interface
                )
            }
        }
        return byAddress.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Discovers Timbuktu hosts across AppleTalk zones over any ``AppleTalkDatagramIO``.
    public static func discoverHosts(
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?,
        zones: [String] = [],
        targetZone: String? = nil,
        nbpTypes: [String] = TimbuktuConstants.discoveryNBPTypes,
        interface: String = "",
        timeout: Duration = .seconds(2)
    ) async throws -> [TimbuktuEndpoint] {
        var byAddress: [AppleTalkAddress: TimbuktuEndpoint] = [:]
        for nbpType in nbpTypes {
            let entities = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
                io: io,
                localAddress: localAddress,
                replySocket: replySocket,
                router: router,
                zones: zones,
                object: "=",
                type: nbpType,
                targetZone: targetZone,
                interface: interface,
                timeout: timeout
            )
            for entity in entities {
                byAddress[entity.address] = TimbuktuEndpoint(
                    name: entity.object,
                    nbpType: entity.type,
                    zone: entity.zone,
                    address: .appleTalk(entity.address),
                    interface: interface
                )
            }
        }
        return byAddress.values.sorted { lhs, rhs in
            if lhs.zone != rhs.zone { return lhs.zone.localizedCaseInsensitiveCompare(rhs.zone) == .orderedAscending }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    // MARK: - Host Info Query (`0x0023 / 0x00` with Legacy `0x0020 / 0x00` Fallback)

    /// Queries host identity, capabilities, auth method, and 8-byte challenge nonce.
    ///
    /// Sends `0x0023 / 0x00` first; if the host rejects version `0x0023` with `-12001`,
    /// automatically retries with legacy `0x0020 / 0x00` (`pef_2_TimbuktuHost.ppc.pef @ 0x1000fe94`).
    public static func queryHostInfo(
        provider: any TimbuktuTransportProvider,
        service: TimbuktuServiceID = .observe,
        timeout: Duration = .seconds(5)
    ) async throws -> TimbuktuHostInfo {
        let modernReq = TimbuktuWire.encodeInfoQuery(service: service)
        let modernReply = try await provider.sendTransaction(modernReq, timeout: timeout)
        do {
            return try TimbuktuWire.decodeInfoReply(modernReply, requestedService: service)
        } catch TimbuktuError.hostError(code: -12001, _) {
            // Host only understands legacy 0x0020 info queries (Timbuktu Pro 1.x–2.x).
            let legacyReq = TimbuktuWire.encodeLegacyInfoQuery()
            let legacyReply = try await provider.sendTransaction(legacyReq, timeout: timeout)
            return try TimbuktuWire.decodeInfoReply(legacyReply, requestedService: service)
        }
    }

    /// Queries host info over AppleTalk ATP on `node`.
    public static func queryHostInfo(
        address: AppleTalkAddress,
        using node: AppleTalkNode,
        service: TimbuktuServiceID = .observe,
        timeout: Duration = .seconds(5)
    ) async throws -> TimbuktuHostInfo {
        let provider = TimbuktuAppleTalkTransportProvider(node: node, hostAddress: address)
        return try await queryHostInfo(provider: provider, service: service, timeout: timeout)
    }

    #if !os(WASI)
    /// Queries host info over TCP/IP UDP port 407 (default).
    public static func queryHostInfoTCP(
        host: String,
        udpPort: UInt16 = TimbuktuConstants.defaultUDPPort,
        service: TimbuktuServiceID = .observe,
        timeout: Duration = .seconds(5)
    ) async throws -> TimbuktuHostInfo {
        let provider = TimbuktuTCPIPTransportProvider(host: host, udpPort: udpPort)
        return try await queryHostInfo(provider: provider, service: service, timeout: timeout)
    }
    #endif

    /// Refuses to send a password in a form anyone on the network, or a machine posing as the host, can read.
    ///
    /// The host's info reply chooses the password method. Method 3 answers a DES challenge and doesn't reveal the
    /// password. Method 1 sends a Registered User's password XORed with a fixed sequence and an Old Guest
    /// password as plain text. Hosts that speak `0x0023` always use method 3, so method 1 is refused there.
    /// Older `0x0020` hosts (Timbuktu Pro 1.x-2.x) may only know method 1, so it needs `allowReversible`
    /// (`docs/reverse-engineering/11-timbuktu.md` §4.1).
    static func checkPasswordMethod(info: TimbuktuHostInfo, credentials: TimbuktuCredentials) throws {
        let allowReversible: Bool
        switch credentials {
        case .guest, .askPermission: return
        case .registeredUser(_, _, let allowed), .oldGuestPassword(_, let allowed): allowReversible = allowed
        }
        guard info.authMethod != .desChallengeResponse else { return }
        guard info.protocolVersion == TimbuktuConstants.legacyInfoProtocolVersion else {
            throw TimbuktuError.unsupportedPasswordMethod
        }
        guard allowReversible else { throw TimbuktuError.reversiblePasswordRequired }
    }

    // MARK: - Authenticated Service Stream Setup (`0x0023 / 0x07` + 16 B Bind or Legacy `0x22`)

    /// Executes the full info query + session setup + stream bind handshake for any service.
    internal static func establishServiceStream(
        provider: any TimbuktuTransportProvider,
        service: TimbuktuServiceID,
        maxServiceVersion: UInt16,
        credentials: TimbuktuCredentials,
        clientDisplayName: String,
        clientPlatform: TimbuktuPlatform,
        timeout: Duration
    ) async throws -> (hostInfo: TimbuktuHostInfo, setupReply: TimbuktuSessionSetupReply, stream: any TimbuktuStreamTransport) {
        let info = try await queryHostInfo(provider: provider, service: service, timeout: timeout)
        try checkPasswordMethod(info: info, credentials: credentials)

        if info.protocolVersion == TimbuktuConstants.legacyInfoProtocolVersion {
            // Legacy 1-step 0x22 connect directly over the service's advertised stream socket/port.
            guard let legacyPort = info.legacyServicePorts[service.rawValue], legacyPort != 0 else {
                throw TimbuktuError.serviceUnavailable(service)
            }
            let stream = try await provider.openStream(port: legacyPort, timeout: timeout)
            do {
                let connectReq = TimbuktuWire.encodeLegacyStreamConnectRequest(
                    service: service,
                    maxServiceVersion: maxServiceVersion,
                    credentials: credentials,
                    authMethod: info.authMethod,
                    challenge: info.challenge,
                    clientDisplayName: clientDisplayName,
                    clientPlatform: clientPlatform
                )
                try await stream.send(connectReq)
                let replyData = try await readExact(from: stream, count: 0x1A, timeout: timeout)
                let setup = try TimbuktuWire.decodeLegacyStreamConnectReply(replyData, requestedService: service)
                if setup.askPending {
                    await stream.close()
                    throw TimbuktuError.askPermissionPending
                }
                return (info, setup, stream)
            } catch {
                await stream.close()
                throw error
            }
        }

        // Modern 2-step 0x0023 / 0x07 transaction followed by 16-byte stream bind token.
        let clientCookie = UInt32.random(in: 1...UInt32.max)
        let setupReq = TimbuktuWire.encodeSessionSetupRequest(
            protocolVersion: info.protocolVersion,
            service: service,
            maxServiceVersion: maxServiceVersion,
            credentials: credentials,
            authMethod: info.authMethod,
            challenge: info.challenge,
            clientCookie: clientCookie,
            clientDisplayName: clientDisplayName,
            clientPlatform: clientPlatform
        )
        let setupReplyRaw = try await provider.sendTransaction(setupReq, timeout: timeout)
        let setup = try TimbuktuWire.decodeSessionSetupReply(setupReplyRaw, requestedService: service)
        if setup.askPending {
            throw TimbuktuError.askPermissionPending
        }
        guard setup.streamPort != 0 else {
            throw TimbuktuError.malformedPacket("Host returned streamPort = 0 in 0x0023/0x07 reply")
        }

        let stream = try await provider.openStream(port: setup.streamPort, timeout: timeout)
        do {
            // Send exact 16-byte Stream Bind Token (`HS_TListener::Poll @ 0x1000ed5c`).
            let bindToken = TimbuktuWire.encodeStreamBindToken(
                clientCookie: clientCookie,
                hostSessionToken: setup.hostSessionToken,
                challenge: info.challenge
            )
            try await stream.send(bindToken)
            return (info, setup, stream)
        } catch {
            await stream.close()
            throw error
        }
    }

    // MARK: - Screen Sharing (Observe & Control)

    /// Opens an interactive Observe or Control screen-sharing session over `provider`.
    ///
    /// - Parameters:
    ///   - provider: Underlying AppleTalk, TCP/IP, or loopback transport provider.
    ///   - mode: `.observe` (Service 1) or `.control` (Service 0).
    ///   - credentials: Guest, Registered User (DES), Old Guest, or Ask Permission credentials.
    ///   - clientDisplayName: Client name shown in the remote host's Timbuktu status window.
    ///   - preferNonMacBitmapText: When `true` (default), advertises `clientPlatform = 1` so Classic
    ///     Mac hosts skip `'FOND'` font negotiation and render all text directly into QDP bitmaps
    ///     (`pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10004b38`).
    ///   - colorEnabled: Requests color framebuffer updates (`0x02000000`).
    ///   - maxPixelDepth: Maximum bits-per-pixel requested (`1`, `4`, `8`, `16`, or `32`).
    public static func openScreenSession(
        provider: any TimbuktuTransportProvider,
        mode: TimbuktuScreenMode = .observe,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        preferNonMacBitmapText: Bool = true,
        colorEnabled: Bool = true,
        maxPixelDepth: Int16 = 32,
        timeout: Duration = .seconds(8)
    ) async throws -> TimbuktuScreenSession {
        let clientPlatform: TimbuktuPlatform = preferNonMacBitmapText ? .windowsOrNonMac : .macintosh
        let (info, setup, stream) = try await establishServiceStream(
            provider: provider,
            service: mode.serviceID,
            maxServiceVersion: TimbuktuConstants.maxScreenShareVersion,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            clientPlatform: clientPlatform,
            timeout: timeout
        )

        // Older hosts take pointer movement as separate datagrams (`docs/reverse-engineering/11-timbuktu.md` §5.3)
        // and don't know opcode 0x08, which would leave the stream out of step.
        guard mode == .observe || setup.negotiatedServiceVersion >= 9 else {
            await stream.close()
            throw TimbuktuError.unsupportedHostVersion("its screen can be watched but not controlled")
        }

        // When advertising clientPlatform = 0 (Macintosh) to a Mac host, send opcode 0x05 Display
        // Capabilities immediately so the host starts font/QDC negotiation (`ScreenSharingHost @ 0x100030fc`).
        // When clientPlatform = 1, ScreenSharingHost (`@ 0x10004b38`) starts QDC immediately without
        // waiting for 0x05 or 0x03, though sending 0x05 is harmless and updates maxPixelDepth.
        if setup.hostPlatform == .macintosh {
            let caps = TimbuktuWire.encodeDisplayCapabilities(
                qdpVersion: min(setup.negotiatedServiceVersion, TimbuktuConstants.maxScreenShareVersion),
                colorEnabled: colorEnabled,
                maxPixelDepth: maxPixelDepth
            )
            do {
                try await stream.send(caps)
            } catch {
                // Nobody else could close it: the caller gets no session.
                await stream.close()
                throw error
            }
        }

        let session = TimbuktuScreenSession(
            stream: stream,
            hostInfo: info,
            setupReply: setup,
            mode: mode,
            initialDepth: colorEnabled ? 8 : 1
        )
        await session.startReading()
        return session
    }

    /// Opens an Observe or Control session over AppleTalk on `node`.
    public static func openScreenSession(
        address: AppleTalkAddress,
        using node: AppleTalkNode,
        mode: TimbuktuScreenMode = .observe,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        preferNonMacBitmapText: Bool = true,
        colorEnabled: Bool = true,
        maxPixelDepth: Int16 = 32,
        timeout: Duration = .seconds(8)
    ) async throws -> TimbuktuScreenSession {
        let provider = TimbuktuAppleTalkTransportProvider(node: node, hostAddress: address)
        return try await openScreenSession(
            provider: provider,
            mode: mode,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            preferNonMacBitmapText: preferNonMacBitmapText,
            colorEnabled: colorEnabled,
            maxPixelDepth: maxPixelDepth,
            timeout: timeout
        )
    }

    #if !os(WASI)
    #endif

    /// Captures a complete initial screenshot from a Timbuktu host and cleanly closes the session.
    ///
    /// Waits for the initial QDP framebuffer burst to arrive and settle (`settleDuration`) so
    /// multi-band / multi-chunk initial screen paints are fully composited before returning.
    /// Throws `TimbuktuError.timeout` if no picture arrives. One with missing parts is returned, and its
    /// ``TimbuktuFrame/isFullyDrawn`` is `false`.
    public static func captureScreenshot(
        provider: any TimbuktuTransportProvider,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        timeout: Duration = .seconds(10),
        settleDuration: Duration = .milliseconds(450)
    ) async throws -> TimbuktuFrame {
        let session = try await openScreenSession(
            provider: provider,
            mode: .observe,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            timeout: timeout
        )
        return try await withCleanup({ await session.close() }) {
            try await session.waitForPicture(timeout: timeout, settleDuration: settleDuration)
        }
    }

    // MARK: - FlashNotes & Send File (Service ID 2)

    /// Sends a FlashNote instant message (and optional file attachments) to a Timbuktu host
    /// over Service ID `2` (`pef_0_Host.SendHost.ppc.pef @ 0x100022b4..0x10004ce4`).
    public static func sendFlashNote(
        provider: any TimbuktuTransportProvider,
        note: TimbuktuFlashNote,
        credentials: TimbuktuCredentials = .guest,
        clientDisplayName: String = TimbuktuConstants.defaultClientDisplayName,
        timeout: Duration = .seconds(10)
    ) async throws {
        let (_, setup, stream) = try await establishServiceStream(
            provider: provider,
            service: .send,
            maxServiceVersion: TimbuktuConstants.maxSendVersion,
            credentials: credentials,
            clientDisplayName: clientDisplayName,
            clientPlatform: .macintosh,
            timeout: timeout
        )
        try await withCleanup({ await stream.close() }) {
            let noteBody = TimbuktuWire.formatFlashNoteDocument(message: note.message)
            let noteFile = TimbuktuFileAttachment(
                filename: "FlashNote",
                fileType: 0x5445_5854,    // 'TEXT'
                fileCreator: 0x5424_3261, // 'T$2a' (Timbuktu Pro authentic FlashNote creator)
                dataFork: noteBody
            )
            let allFiles = [noteFile] + note.attachments
            let totalBytes = allFiles.reduce(UInt32(0)) { acc, f in
                acc &+ UInt32(f.dataFork.count) &+ UInt32(f.resourceFork.count)
            }
            // HFS dates count local time (*Inside Macintosh: Files*, Ch. 2).
            let now = Date()
            let macNow = UInt32(
                clamping: Int64(now.timeIntervalSince1970) + Int64(TimeZone.current.secondsFromGMT(for: now)) + 0x7C25_B080
            )
            // Hosts before version 5 answer every step; later ones only the start, the end, and a step that failed
            // (`docs/reverse-engineering/11-timbuktu.md` §6).
            let answersEveryStep = setup.negotiatedServiceVersion < 5
            func checkReply(after byteCount: Int = 0) async throws {
                // Data that was sent may still be under way; LocalTalk moves about 20 KB a second.
                let reply = try await readExact(from: stream, count: 2, timeout: timeout + .seconds(byteCount / 20_000))
                let status = TimbuktuWire.readI16BE(reply, at: 0)
                if status != 0 { throw TimbuktuError.fromHostCode(status, service: .send) }
            }
            func finishStep(_ message: Data, after byteCount: Int = 0) async throws {
                try await stream.send(message)
                if answersEveryStep { try await checkReply(after: byteCount) }
            }

            // 1. StartTransfer (0xFF [+ totalBytes + itemCount when ver >= 5])
            try await stream.send(
                TimbuktuWire.encodeStartTransfer(
                    protocolVersion: setup.negotiatedServiceVersion,
                    totalBytes: totalBytes,
                    itemCount: UInt32(allFiles.count)
                )
            )
            try await checkReply()

            // 2. Transmit the FlashNote text document first (dirDepth == 0), then any attachments.
            for (file, macName) in zip(allFiles, MacFileName.names(for: allFiles.map(\.filename))) {
                try await finishStep(
                    TimbuktuWire.encodeStartFile(
                        filename: macName,
                        fileType: file.fileType,
                        fileCreator: file.fileCreator,
                        finderFlags: file.finderFlags,
                        dataForkLength: UInt32(file.dataFork.count),
                        resourceForkLength: UInt32(file.resourceFork.count),
                        macTimestamp: macNow
                    )
                )
                // Data fork (forkType = 0)
                try await sendFork(file.dataFork, isResourceFork: false, over: stream, step: finishStep)
                // Resource fork (forkType = 1, only if non-empty)
                if !file.resourceFork.isEmpty {
                    try await sendFork(file.resourceFork, isResourceFork: true, over: stream, step: finishStep)
                }
                // EndFile (0xFA)
                try await finishStep(Data([TimbuktuWire.SendOpcode.endFile.rawValue]))
            }

            // 3. EndTransfer (0xFE)
            try await stream.send(Data([TimbuktuWire.SendOpcode.endTransfer.rawValue]))

            // 4. Read the final OSErr (`SendHost @ 0x10002798`), or the first error of a step before.
            if answersEveryStep {
                // Everything was answered, and this step has no answer. Give it time to arrive before the stream closes.
                _ = try? await readExact(from: stream, count: 1, timeout: .milliseconds(500))
            } else {
                try await checkReply(after: Int(totalBytes))
            }
        }
    }

    private static func sendFork(
        _ data: Data,
        isResourceFork: Bool,
        over stream: any TimbuktuStreamTransport,
        step: (Data, Int) async throws -> Void
    ) async throws {
        try await step(TimbuktuWire.encodeStartFork(isResourceFork: isResourceFork), 0)
        let maxChunk = 0x4000 // 16 KiB per 0xF8 chunk (well within signed i16 0x7FFF max)
        var offset = data.startIndex
        while offset < data.endIndex {
            let end = min(data.endIndex, offset + maxChunk)
            try await stream.send(TimbuktuWire.encodeForkChunk(Data(data[offset..<end])))
            offset = end
        }
        try await step(Data([TimbuktuWire.SendOpcode.endFork.rawValue]), data.count)
    }

    /// Reads exactly `count` bytes from `stream` within `timeout`.
    internal static func readExact(
        from stream: any TimbuktuStreamTransport,
        count: Int,
        timeout: Duration
    ) async throws -> Data {
        var acc = Data(capacity: count)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while acc.count < count {
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else {
                throw TimbuktuError.timeout("Reading \(count) bytes (got \(acc.count))")
            }
            let needed = count - acc.count
            let chunk = try await withThrowingTaskGroup(of: Data?.self) { group in
                group.addTask { try await stream.receive(maxBytes: needed) }
                group.addTask {
                    try await Task.sleep(for: remaining)
                    throw TimbuktuError.timeout("Stream read")
                }
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
            guard let chunk, !chunk.isEmpty else {
                throw TimbuktuError.sessionClosed
            }
            acc.append(chunk)
        }
        return acc
    }
}

// MARK: - Classic Mac US ADB Virtual Keycode Table

/// Maps Unicode scalars to Classic Mac US ADB virtual keycodes, MacRoman character bytes,
/// and Shift modifier flags (*Inside Macintosh: Toolbox Essentials*, Fig. 2-10).
public enum TimbuktuADBKeyMap {
    public static func lookup(_ scalar: UnicodeScalar) -> (adbKeyCode: UInt8, character: UInt8, modifiers: TimbuktuModifiers) {
        switch scalar {
        case "a": return (0x00, 0x61, [])
        case "A": return (0x00, 0x41, .shift)
        case "s": return (0x01, 0x73, [])
        case "S": return (0x01, 0x53, .shift)
        case "d": return (0x02, 0x64, [])
        case "D": return (0x02, 0x44, .shift)
        case "f": return (0x03, 0x66, [])
        case "F": return (0x03, 0x46, .shift)
        case "h": return (0x04, 0x68, [])
        case "H": return (0x04, 0x48, .shift)
        case "g": return (0x05, 0x67, [])
        case "G": return (0x05, 0x47, .shift)
        case "z": return (0x06, 0x7A, [])
        case "Z": return (0x06, 0x5A, .shift)
        case "x": return (0x07, 0x78, [])
        case "X": return (0x07, 0x58, .shift)
        case "c": return (0x08, 0x63, [])
        case "C": return (0x08, 0x43, .shift)
        case "v": return (0x09, 0x76, [])
        case "V": return (0x09, 0x56, .shift)
        case "b": return (0x0B, 0x62, [])
        case "B": return (0x0B, 0x42, .shift)
        case "q": return (0x0C, 0x71, [])
        case "Q": return (0x0C, 0x51, .shift)
        case "w": return (0x0D, 0x77, [])
        case "W": return (0x0D, 0x57, .shift)
        case "e": return (0x0E, 0x65, [])
        case "E": return (0x0E, 0x45, .shift)
        case "r": return (0x0F, 0x72, [])
        case "R": return (0x0F, 0x52, .shift)
        case "y": return (0x10, 0x79, [])
        case "Y": return (0x10, 0x59, .shift)
        case "t": return (0x11, 0x74, [])
        case "T": return (0x11, 0x54, .shift)
        case "1": return (0x12, 0x31, [])
        case "!": return (0x12, 0x21, .shift)
        case "2": return (0x13, 0x32, [])
        case "@": return (0x13, 0x40, .shift)
        case "3": return (0x14, 0x33, [])
        case "#": return (0x14, 0x23, .shift)
        case "4": return (0x15, 0x34, [])
        case "$": return (0x15, 0x24, .shift)
        case "6": return (0x16, 0x36, [])
        case "^": return (0x16, 0x5E, .shift)
        case "5": return (0x17, 0x35, [])
        case "%": return (0x17, 0x25, .shift)
        case "=": return (0x18, 0x3D, [])
        case "+": return (0x18, 0x2B, .shift)
        case "9": return (0x19, 0x39, [])
        case "(": return (0x19, 0x28, .shift)
        case "7": return (0x1A, 0x37, [])
        case "&": return (0x1A, 0x26, .shift)
        case "-": return (0x1B, 0x2D, [])
        case "_": return (0x1B, 0x5F, .shift)
        case "8": return (0x1C, 0x38, [])
        case "*": return (0x1C, 0x2A, .shift)
        case "0": return (0x1D, 0x30, [])
        case ")": return (0x1D, 0x29, .shift)
        case "]": return (0x1E, 0x5D, [])
        case "}": return (0x1E, 0x7D, .shift)
        case "o": return (0x1F, 0x6F, [])
        case "O": return (0x1F, 0x4F, .shift)
        case "u": return (0x20, 0x75, [])
        case "U": return (0x20, 0x55, .shift)
        case "[": return (0x21, 0x5B, [])
        case "{": return (0x21, 0x7B, .shift)
        case "i": return (0x22, 0x69, [])
        case "I": return (0x22, 0x49, .shift)
        case "p": return (0x23, 0x70, [])
        case "P": return (0x23, 0x50, .shift)
        case "\r", "\n": return (0x24, 0x0D, [])
        case "l": return (0x25, 0x6C, [])
        case "L": return (0x25, 0x4C, .shift)
        case "j": return (0x26, 0x6A, [])
        case "J": return (0x26, 0x4A, .shift)
        case "'": return (0x27, 0x27, [])
        case "\"": return (0x27, 0x22, .shift)
        case "k": return (0x28, 0x6B, [])
        case "K": return (0x28, 0x4B, .shift)
        case ";": return (0x29, 0x3B, [])
        case ":": return (0x29, 0x3A, .shift)
        case "\\": return (0x2A, 0x5C, [])
        case "|": return (0x2A, 0x7C, .shift)
        case ",": return (0x2B, 0x2C, [])
        case "<": return (0x2B, 0x3C, .shift)
        case "/": return (0x2C, 0x2F, [])
        case "?": return (0x2C, 0x3F, .shift)
        case "n": return (0x2D, 0x6E, [])
        case "N": return (0x2D, 0x4E, .shift)
        case "m": return (0x2E, 0x6D, [])
        case "M": return (0x2E, 0x4D, .shift)
        case ".": return (0x2F, 0x2E, [])
        case ">": return (0x2F, 0x3E, .shift)
        case "\t": return (0x30, 0x09, [])
        case " ": return (0x31, 0x20, [])
        case "`": return (0x32, 0x60, [])
        case "~": return (0x32, 0x7E, .shift)
        case "\u{08}", "\u{7F}": return (0x33, 0x08, []) // Delete/Backspace
        case "\u{1B}": return (0x35, 0x1B, [])           // Escape
        default:
            let macBytes = MacRomanCodec.encodeWithReplacement(String(scalar))
            return (0x00, macBytes.first ?? 0x3F, [])
        }
    }
}
