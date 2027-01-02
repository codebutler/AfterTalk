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
import Utilities

private let linkLogger = Logger(label: "com.codebutler.aftertalk.tashtalk.link")

/// Carries LLAP frames over a TashTalk USB adapter, and reconnects after it was unplugged.
///
/// It owns the serial stream, the receive decoder, the adapter's list of claimed node IDs and the
/// recovery loop. Its owner keeps the AppleTalk side: address, node probing and DDP.
///
/// Protocol reference: `lampmerchant/tashtalk/documentation/protocol.md` (commands `0x00` reset,
/// `0x01` transmit, `0x02` node IDs, and the `0x00` escapes in what is received).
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
    /// Serial ports of other devices, seen when the adapter was unplugged. `auto` must not take them for its return.
    private var otherPorts: Set<String> = [] {
        didSet { updateSearch() }
    }
    /// Changes on every open and close, so that work begun before notices.
    private var generation: UInt64 = 0

    /// Whether the adapter is connected, being looked for again, or closed.
    public private(set) var state: TashTalkLinkState = .disconnected {
        didSet { updateSearch() }
    }
    /// Times the connection was restored after an unplug.
    public private(set) var reconnectCount: UInt64 = 0
    /// Path of the serial device in use. Empty with an injected stream.
    public private(set) var devicePath: String {
        get { place.withLock { $0.path } }
        set { place.withLock { $0.path = newValue } }
    }

    /// Where the adapter is, for those who look for it from outside.
    struct Place {
        /// The same as ``TashTalkSerialLink/devicePath``.
        var path = ""
        /// While an adapter that was opened with `auto` is unplugged, the paths of other devices. It may return under
        /// any path but these.
        var searchedBesides: Set<String>?
    }

    nonisolated let place = Locked(Place())

    private func updateSearch() {
        let others: Set<String>? = if case .reconnecting = state, isAutomatic { otherPorts } else { nil }
        place.withLock { $0.searchedBesides = others }
    }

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
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        self.name = name
        self.configuration = configuration
        self.hotplugPolicy = hotplugPolicy
        self.injectedStream = serialStream
        self.streamFactory = streamFactory
        self.sleep = sleep ?? { try await Task.sleep(for: $0) }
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
    ///   - device: Path of the serial device, or `nil` for the only USB serial port.
    ///   - onFrame: Called for each frame with a valid FCS, one at a time and in order.
    public func open(device: String?, onFrame: @escaping @Sendable (LLAPFrame) async -> Void) async throws {
        guard stream == nil, reconnectTask == nil else { return }
        generation &+= 1
        let mine = generation
        isAutomatic = device == nil
        otherPorts = []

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
            return try onlySerialPort()
        }
        guard !device.isEmpty else { throw SerialPortError.emptyDevicePath }
        devicePath = device
        return POSIXSerialPort(path: device, configuration: configuration)
        #endif
    }

    /// The stream for a reconnect: the same device. With `auto` it is the only one besides
    /// ``otherPorts``, since the system may give the adapter another path.
    private func makeStreamForReconnect() async throws -> any SerialByteStream {
        if let streamFactory { return try await streamFactory() }
        #if os(WASI)
        throw AppleTalkIOError.rawDevicesUnavailable
        #else
        if isAutomatic {
            return try onlySerialPort()
        }
        guard !devicePath.isEmpty else { throw SerialPortError.emptyDevicePath }
        return POSIXSerialPort(path: devicePath, configuration: configuration)
        #endif
    }

    #if !os(WASI)
    private func onlySerialPort() throws -> any SerialByteStream {
        devicePath = try SerialPortDiscovery.onlyDevice(among: SerialPortDiscovery.availableDevices(), besides: &otherPorts).path
        return POSIXSerialPort(path: devicePath, configuration: configuration)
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
            linkLogger.warning("TashTalk '\(name)' could not send: \(error)")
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
            otherPorts = Set(SerialPortDiscovery.availableDevices().map(\.path)).subtracting([devicePath])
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
