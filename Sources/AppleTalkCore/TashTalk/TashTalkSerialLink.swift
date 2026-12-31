// TashTalkSerialLink.swift
// AppleTalkCore
//
// The serial side of a TashTalk adapter, shared by `TashTalkService` and the router's TashTalk port.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Logging

private let linkLogger = Logger(label: "com.codebutler.aftertalk.tashtalk.link")

/// Carries LLAP frames over a TashTalk USB serial adapter, and restores the connection after the
/// adapter was unplugged.
///
/// It owns the serial stream, the receive decoder, the adapter's list of claimed node IDs and the
/// recovery loop. Its owner keeps the AppleTalk side: address, node probing and DDP.
///
/// Protocol reference: `lampmerchant/tashtalk/documentation/protocol.md` (commands `0x00` reset,
/// `0x01` transmit, `0x02` node IDs, `0x04` Self-ID, and the `0x00` escapes in what is received).
public actor TashTalkSerialLink {
    private let name: String
    private let configuration: SerialPortConfiguration
    private let hotplugPolicy: TashTalkHotplugPolicy
    private let injectedStream: (any SerialByteStream)?
    private let streamFactory: (@Sendable () async throws -> any SerialByteStream)?
    private let sleep: @Sendable (Duration) async throws -> Void

    private var stream: (any SerialByteStream)?
    private var rxTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var decoder = TashTalkFrameCodec.RXDecoder()
    private var onFrame: (@Sendable (LLAPFrame) async -> Void)?
    /// Node IDs the adapter should answer for. Programmed again after a reconnect.
    private var nodeIDs = TashTalkNodeBitmap()
    private var isAutomatic = false
    /// Changes on every open and close, so that work begun before notices.
    private var generation: UInt64 = 0

    /// Whether the adapter is connected, being looked for again, or closed.
    public private(set) var state: TashTalkLinkState = .disconnected
    /// The firmware's answer to the Self-ID query, if it supports `0x04`.
    public private(set) var selfID: TashTalkSelfID?
    /// Times the connection was restored after an unplug.
    public private(set) var reconnectCount: UInt64 = 0
    /// Path of the serial device in use. Empty with an injected stream.
    public private(set) var devicePath = ""

    /// - Parameters:
    ///   - name: Names the link in log messages.
    ///   - serialStream: Used in place of a serial device. It can't be reopened after an unplug.
    ///   - streamFactory: Makes the stream for each connection, in place of a serial device.
    ///   - sleep: Times the delay before each reconnect attempt. Tests pass their own.
    public init(
        name: String,
        configuration: SerialPortConfiguration,
        hotplugPolicy: TashTalkHotplugPolicy,
        serialStream: (any SerialByteStream)? = nil,
        streamFactory: (@Sendable () async throws -> any SerialByteStream)? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.name = name
        self.configuration = configuration
        self.hotplugPolicy = hotplugPolicy
        self.injectedStream = serialStream
        self.streamFactory = streamFactory
        self.sleep = sleep
    }

    /// Frames received and discarded since the link was opened or restored.
    public var decoderStats: (framesReceived: UInt64, crcErrors: UInt64, framingErrors: UInt64, abortedFrames: UInt64) {
        (decoder.framesReceived, decoder.crcErrors, decoder.framingErrors, decoder.abortedFrames)
    }

    // MARK: - Opening and closing

    /// Open the adapter, bring it to a known state and start to receive. It claims no node ID until
    /// ``setNodeIDs(_:)``, so that a node can be probed for first.
    ///
    /// - Parameters:
    ///   - device: Path of the serial device, or `nil` to look for an adapter.
    ///   - onFrame: Called for each frame with a valid FCS, one at a time and in order.
    public func open(device: String?, onFrame: @escaping @Sendable (LLAPFrame) async -> Void) async throws {
        guard stream == nil, reconnectTask == nil else { return }
        generation &+= 1
        let mine = generation
        isAutomatic = device == nil

        let opened = try await makeStream(device: device)
        guard generation == mine else { throw CancellationError() }
        self.onFrame = onFrame
        nodeIDs = TashTalkNodeBitmap()
        try await connect(opened, generation: mine)
        state = .connected
    }

    /// Release the claimed node IDs and close the adapter. It does not wait for an unplugged one
    /// (`lampmerchant/tashrouter #12`).
    public func close() async {
        generation &+= 1
        state = .disconnected
        reconnectTask?.cancel()
        reconnectTask = nil
        rxTask?.cancel()
        rxTask = nil
        onFrame = nil
        nodeIDs = TashTalkNodeBitmap()
        if let active = stream {
            stream = nil
            // An adapter that has stopped taking data blocks the write until the port is closed.
            let limit = Task {
                try await Task.sleep(for: .seconds(1))
                await active.close()
            }
            try? await active.write(TashTalkFrameCodec.encodeSetNodeIDs(TashTalkNodeBitmap()))
            limit.cancel()
            await active.close()
        }
    }

    /// Open `opened`, reset the adapter's UART parser, clear its node IDs and start to receive.
    /// Closes `opened` again if any of that fails.
    private func connect(_ opened: any SerialByteStream, generation mine: UInt64) async throws {
        do {
            try await opened.open()
            guard generation == mine else { throw CancellationError() }
            stream = opened
            decoder.reset()
            // protocol.md: enough NOPs to end any command that was cut off.
            try await opened.write(TashTalkFrameCodec.encodeResetSequence())
            try checkActive(opened, generation: mine)
            try await opened.write(TashTalkFrameCodec.encodeSetNodeIDs(TashTalkNodeBitmap()))
            try checkActive(opened, generation: mine)
            startReceiving(from: opened)
            // Firmware 1.x ignores the query (`lampmerchant/tashtalk #2`).
            try? await opened.write(TashTalkFrameCodec.encodeSelfIDQuery())
            try checkActive(opened, generation: mine)
        } catch {
            await abandon(opened, generation: mine)
            throw error
        }
    }

    /// Close a stream whose setup failed.
    private func abandon(_ opened: any SerialByteStream, generation mine: UInt64) async {
        if isActive(opened, generation: mine) {
            rxTask?.cancel()
            rxTask = nil
            stream = nil
        }
        await opened.close()
    }

    /// Throws if the link was closed, or the adapter unplugged, while a write was under way.
    private func checkActive(_ opened: any SerialByteStream, generation mine: UInt64) throws {
        guard generation == mine else { throw CancellationError() }
        guard isActive(opened, generation: mine) else { throw SerialPortError.notOpen }
    }

    private func isActive(_ candidate: any SerialByteStream, generation mine: UInt64) -> Bool {
        guard generation == mine, let stream else { return false }
        return ObjectIdentifier(stream as AnyObject) == ObjectIdentifier(candidate as AnyObject)
    }

    /// The stream for the first connection.
    private func makeStream(device: String?) async throws -> any SerialByteStream {
        if let streamFactory { return try await streamFactory() }
        if let injectedStream { return injectedStream }
        #if os(WASI)
        throw AppleTalkIOError.rawDevicesUnavailable
        #else
        guard let device else {
            // Prefer an adapter that answers the Self-ID query over the first serial port, which
            // may have firmware 1.x.
            if let found = await discover() { return found }
            guard let fallback = SerialPortDiscovery.availableDevices().first else {
                throw SerialPortError.emptyDevicePath
            }
            devicePath = fallback.path
            return POSIXSerialPort(path: fallback.path, configuration: configuration)
        }
        guard !device.isEmpty else { throw SerialPortError.emptyDevicePath }
        devicePath = device
        return POSIXSerialPort(path: device, configuration: configuration)
        #endif
    }

    /// The stream for a reconnect: the same device, or a new search if the first was found by one,
    /// since the system may give the adapter another path.
    private func makeStreamForReconnect() async throws -> any SerialByteStream {
        if let streamFactory { return try await streamFactory() }
        #if os(WASI)
        throw AppleTalkIOError.rawDevicesUnavailable
        #else
        if isAutomatic {
            guard let found = await discover() else { throw SerialPortError.notOpen }
            return found
        }
        guard !devicePath.isEmpty else { throw SerialPortError.emptyDevicePath }
        return POSIXSerialPort(path: devicePath, configuration: configuration)
        #endif
    }

    #if !os(WASI)
    private func discover() async -> (any SerialByteStream)? {
        guard let found = await TashTalkDiscovery.autoDiscoverFirstDevice(
            timeout: hotplugPolicy.selfIDProbeTimeout
        ) else { return nil }
        devicePath = found.device.path
        selfID = found.selfID
        linkLogger.info("Found \(found.displayLabel) at \(found.device.path) for '\(name)'")
        return POSIXSerialPort(path: found.device.path, configuration: configuration)
    }
    #endif

    // MARK: - Frames

    /// Tell the firmware which nodes to answer `lapENQ` and `lapRTS` for (command `0x02`). It is
    /// kept for later reconnects, even when it throws because the adapter is unplugged now.
    public func setNodeIDs(_ bitmap: TashTalkNodeBitmap) async throws {
        nodeIDs = bitmap
        guard let stream else { throw AppleTalkIOError.deviceNotOpen }
        try await stream.write(TashTalkFrameCodec.encodeSetNodeIDs(bitmap))
    }

    /// Transmit a frame (command `0x01`). While the adapter is unplugged the frame is lost, as on a
    /// disconnected LocalTalk cable.
    public func transmit(_ frame: LLAPFrame) async throws {
        guard let stream else {
            if case .reconnecting = state { return }
            throw AppleTalkIOError.deviceNotOpen
        }
        let wire = try TashTalkFrameCodec.encodeTransmit(frame)
        do {
            try await stream.write(wire)
        } catch {
            guard canReconnect else { throw error }
            await handleDisconnect(of: stream)
        }
    }

    private func startReceiving(from source: any SerialByteStream) {
        rxTask?.cancel()
        rxTask = Task { [weak self] in
            for await chunk in await source.incomingBytes() {
                guard let self, !Task.isCancelled else { break }
                await self.receive(chunk)
            }
            guard let self, !Task.isCancelled else { return }
            await self.handleDisconnect(of: source)
        }
    }

    private func receive(_ chunk: Data) async {
        for event in decoder.feed(chunk) {
            switch event {
            case .frame(let frame):
                await onFrame?(frame)
            case .selfID(let answer):
                selfID = answer
                linkLogger.debug("TashTalk '\(name)' has firmware \(answer.displayVersion)")
            case .crcError:
                linkLogger.debug("TashTalk '\(name)' dropped a frame with a wrong FCS")
            case .framingError:
                linkLogger.debug("TashTalk '\(name)' reported a framing error (0x00 0xFE)")
            case .frameAborted:
                linkLogger.debug("TashTalk '\(name)' reported an aborted frame (0x00 0xFA)")
            }
        }
    }

    // MARK: - Unplugging and plugging in again

    private var canReconnect: Bool {
        hotplugPolicy.enabled && (streamFactory != nil || injectedStream == nil)
    }

    /// The stream ended or refused a write: look for the adapter until it is back
    /// (`lampmerchant/tashrouter #12`).
    private func handleDisconnect(of failed: any SerialByteStream) async {
        // Not the current stream: a late notice about one that was closed or replaced.
        guard isActive(failed, generation: generation) else { return }
        stream = nil
        guard canReconnect else {
            state = .disconnected
            await failed.close()
            return
        }
        // While a reconnect is still running, it notices by itself that its stream is gone.
        if reconnectTask == nil, state == .connected {
            state = .reconnecting(attempt: 1)
            linkLogger.warning("TashTalk '\(name)' was disconnected (\(failed.deviceDescription)); waiting for it to return")
            let mine = generation
            reconnectTask = Task { [weak self] in
                await failed.close()
                await self?.reconnect(generation: mine)
            }
        } else {
            await failed.close()
        }
    }

    private func reconnect(generation mine: UInt64) async {
        var attempt = 1
        while generation == mine {
            if let maxRetries = hotplugPolicy.maxRetries, attempt > maxRetries {
                state = .disconnected
                reconnectTask = nil
                linkLogger.error("TashTalk '\(name)' did not return after \(maxRetries) attempt(s)")
                return
            }
            state = .reconnecting(attempt: attempt)
            do {
                try await sleep(hotplugPolicy.retryDelay(forAttempt: attempt))
            } catch {
                return
            }
            guard generation == mine else { return }

            do {
                try await restore(generation: mine)
                reconnectCount &+= 1
                state = .connected
                reconnectTask = nil
                linkLogger.info("TashTalk '\(name)' is connected again (reconnect #\(reconnectCount))")
                return
            } catch {
                linkLogger.debug("TashTalk '\(name)' reconnect attempt #\(attempt) failed: \(error)")
                attempt += 1
            }
        }
    }

    private func restore(generation mine: UInt64) async throws {
        let opened = try await makeStreamForReconnect()
        guard generation == mine else { throw CancellationError() }
        if hotplugPolicy.verifySelfIDOnReconnect {
            // The probe opens the stream and closes it again.
            guard let answer = await TashTalkDiscovery.probe(
                stream: opened, timeout: hotplugPolicy.selfIDProbeTimeout
            ) else { throw SerialPortError.notOpen }
            guard generation == mine else { throw CancellationError() }
            selfID = answer
        }
        try await connect(opened, generation: mine)
        do {
            try await setNodeIDs(nodeIDs)
            try checkActive(opened, generation: mine)
        } catch {
            await abandon(opened, generation: mine)
            throw error
        }
    }
}
