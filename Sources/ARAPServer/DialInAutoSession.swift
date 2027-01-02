// DialInAutoSession.swift
// ARAPServer
//
// Pure-Swift, WASI-safe automatic dial-in session front-end that performs Hayes AT
// modem negotiation (`ATModemResponder`), sniffs the first post-carrier framing
// signature via `DialInProtocolDetector` (Apple `OTLib$AR2` `0x01 0x1B 0x02` /
// MNP4 `0x16 0x10 0x02` vs RFC 1662 PPP `0x7E`), and hands off the live stream
// losslessly to either `ARAPSession` or `PPPSession`.

public import Foundation
public import AppleTalkCore
public import Utilities

// MARK: - Forwarding Serial Byte Stream

/// Lightweight `SerialByteStream` adapter used during `DialInProtocolMode.auto` handoff.
///
/// Replays buffered framing trigger bytes into `incomingBytes()` and forwards all
/// subsequent chunks from the underlying stream, while writing outbound bytes straight
/// to the underlying `SerialByteStream`.
final class ForwardingSerialByteStream: SerialByteStream, @unchecked Sendable {
    let deviceDescription: String

    private let underlying: any SerialByteStream
    private let incoming = DialInByteQueue()

    init(underlying: any SerialByteStream, initialBytes: Data) {
        self.underlying = underlying
        self.deviceDescription = underlying.deviceDescription
        _ = incoming.offer(initialBytes)
    }

    /// Pass received bytes on, waiting while the child session is behind.
    func forwardIncoming(_ data: Data) async {
        await incoming.send(data)
    }

    func finishIncoming() {
        incoming.finish()
    }

    func open() async throws {
        // Underlying stream was already opened by `DialInAutoSession`.
    }

    func write(_ data: Data) async throws {
        try await underlying.write(data)
    }

    func incomingBytes() async -> AsyncStream<Data> {
        incoming.stream()
    }

    func close() async {
        incoming.finish()
        await underlying.close()
    }
}

// MARK: - Auto-Detecting Dial-In Session Actor

/// Actor that negotiates Hayes AT carrier on an incoming `SerialByteStream`, auto-detects
/// whether the dial-in Classic Mac is speaking **ARAP** (`0x01 0x1B 0x02` / `0x16 0x10 0x02`)
/// or **PPP** (`0x7E`), and seamlessly delegates the remaining lifecycle to `ARAPSession`
/// or `PPPSession` without losing a single byte.
public actor DialInAutoSession {
    public nonisolated let id: String

    private let stream: any SerialByteStream
    private let arapConfig: ARAPSessionConfiguration
    private let pppConfig: PPPSessionConfiguration
    private weak var routerBridge: (any ARAPSessionRouterBridge)?
    private weak var pppBridge: (any PPPNetworkBridge)?
    private let onUpdate: (@Sendable (ARAPClientSnapshot) -> Void)?
    private let onEnded: (@Sendable (String) -> Void)?

    private var modem: ATModemResponder
    private var detector = DialInProtocolDetector()
    private var phase: ARAPSessionPhase = .awaitingCarrier
    private var connectSpeed: UInt32?
    /// Failed logins of this caller over all its sessions.
    private let loginThrottle: LoginThrottle
    private let connectedAt: Date = Date()

    private var forwardStream: ForwardingSerialByteStream?
    private var arapChild: ARAPSession?
    private var pppChild: PPPSession?
    private var readTask: Task<Void, Never>?
    private var isStopped = false
    private var completionWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        id: String = UUID().uuidString,
        stream: any SerialByteStream,
        arapConfig: ARAPSessionConfiguration,
        pppConfig: PPPSessionConfiguration,
        routerBridge: (any ARAPSessionRouterBridge)?,
        pppBridge: (any PPPNetworkBridge)?,
        loginThrottle: LoginThrottle = LoginThrottle(),
        onUpdate: (@Sendable (ARAPClientSnapshot) -> Void)? = nil,
        onEnded: (@Sendable (String) -> Void)? = nil
    ) {
        self.id = id
        self.stream = stream
        self.arapConfig = arapConfig
        self.pppConfig = pppConfig
        self.routerBridge = routerBridge
        self.pppBridge = pppBridge
        self.loginThrottle = loginThrottle
        self.onUpdate = onUpdate
        self.onEnded = onEnded
        self.modem = ATModemResponder(
            mode: arapConfig.modemMode,
            advertisedBaudRate: arapConfig.baudRate,
            physicalInitCommand: arapConfig.physicalModemInit
        )
    }

    /// Snapshot reported while awaiting carrier or sniffing the initial framing protocol.
    public func snapshot() async -> ARAPClientSnapshot {
        if let arapChild { return await arapChild.snapshot() }
        if let pppChild { return await pppChild.snapshot() }
        return ARAPClientSnapshot(
            id: id,
            transportDescription: stream.deviceDescription,
            phase: phase,
            username: "",
            isGuest: false,
            arapVersion: nil,
            assignedAddress: nil,
            connectSpeed: connectSpeed,
            connectedAt: connectedAt,
            rxPackets: 0,
            txPackets: 0,
            rxBytes: 0,
            txBytes: 0,
            dialInProtocol: .arap
        )
    }

    private var isStarting = false

    /// Open the stream and start AT negotiation + protocol auto-detection.
    public func start() async throws {
        guard readTask == nil, !isStarting, !isStopped else { return }
        isStarting = true
        defer { isStarting = false }

        try await stream.open()
        guard !isStopped else {
            await stream.close()
            return
        }
        let initBytes = modem.initialOutboundBytes()
        if !initBytes.isEmpty {
            try await stream.write(initBytes)
        }
        guard !isStopped else {
            await stream.close()
            return
        }

        if arapConfig.modemMode == .directRawMNP4 { connectSpeed = arapConfig.baudRate }
        phase = .awaitingCarrier
        publishPreHandoffSnapshot()

        let incoming = await stream.incomingBytes()
        guard !isStopped else {
            await stream.close()
            return
        }
        readTask = Task { [weak self] in
            for await chunk in incoming {
                guard let self, !Task.isCancelled else { break }
                await self.handleIncomingBytes(chunk)
            }
            if let self {
                await self.handleUnderlyingEOF()
            }
        }
    }

    /// Suspend until the auto-detect session (and any spawned ARAP/PPP child session) finishes.
    public func waitForCompletion() async {
        if isStopped { return }
        await withCheckedContinuation { cont in
            if isStopped {
                cont.resume()
            } else {
                completionWaiters.append(cont)
            }
        }
    }

    /// Stop this session and any delegated ARAP or PPP child session cleanly.
    public func stop(reason: ARAPResultCode = .serverDisconnect, message: String = "Disconnected by server.") async {
        guard !isStopped else { return }
        isStopped = true

        readTask?.cancel()
        readTask = nil
        forwardStream?.finishIncoming()

        if let arapChild {
            self.arapChild = nil
            await arapChild.stop(reason: reason, message: message)
        } else if let pppChild {
            self.pppChild = nil
            await pppChild.stop(sendTerminate: true, reason: message)
        } else {
            await stream.close()
            phase = .disconnected
            publishPreHandoffSnapshot()
        }

        // The child also reports its end, but `handleChildEnded` ignores that once stopped.
        onEnded?(id)
        resumeWaiters()
    }

    // MARK: - Byte Dispatch & Handoff

    private func handleIncomingBytes(_ data: Data) async {
        guard !isStopped, !data.isEmpty else { return }

        // Already handed off to ARAP or PPP child session: forward directly.
        if let forwardStream {
            await forwardStream.forwardIncoming(data)
            return
        }

        // Still in AT command / physical modem answer phase.
        if modem.state != .onlineData {
            let step = modem.feed(data)
            if !step.bytesToSend.isEmpty {
                try? await stream.write(step.bytesToSend)
            }
            if step.carrierLost {
                await stop(reason: .ok, message: "Carrier lost.")
                return
            }
            if step.enteredDataMode {
                connectSpeed = step.connectSpeed ?? arapConfig.baudRate
                phase = .detectingProtocol
                publishPreHandoffSnapshot()
            }
            if !step.trailingDataBytes.isEmpty {
                await detectProtocol(step.trailingDataBytes)
            }
            return
        }

        // Without modem commands, a call begins with the first bytes.
        if phase == .awaitingCarrier {
            phase = .detectingProtocol
            publishPreHandoffSnapshot()
        }
        await detectProtocol(data)
    }

    private func detectProtocol(_ data: Data) async {
        guard let detection = detector.feed(data) else { return }

        let fwd = ForwardingSerialByteStream(underlying: stream, initialBytes: detection.replayBytes)
        self.forwardStream = fwd

        switch detection.protocolKind {
        case .arap:
            var directARAP = arapConfig
            directARAP.modemMode = .directRawMNP4
            let child = ARAPSession(
                id: id,
                stream: fwd,
                configuration: directARAP,
                routerBridge: routerBridge,
                initialConnectSpeed: connectSpeed,
                loginThrottle: loginThrottle,
                onUpdate: onUpdate,
                onEnded: { [weak self] endedID in
                    Task { await self?.handleChildEnded(endedID) }
                }
            )
            self.arapChild = child
            try? await child.start()

        case .ppp:
            var directPPP = pppConfig
            directPPP.modemMode = .directRawMNP4
            let child = PPPSession(
                id: id,
                stream: fwd,
                configuration: directPPP,
                networkBridge: pppBridge,
                initialConnectSpeed: connectSpeed,
                loginThrottle: loginThrottle,
                onUpdate: onUpdate,
                onEnded: { [weak self] endedID in
                    Task { await self?.handleChildEnded(endedID) }
                }
            )
            self.pppChild = child
            try? await child.start()
        }
    }

    private func handleUnderlyingEOF() async {
        if let forwardStream {
            forwardStream.finishIncoming()
            if let arapChild {
                await arapChild.waitForCompletion()
            } else if let pppChild {
                await pppChild.waitForCompletion()
            }
            // The child reports its end from a task that may come later, or never if it did not start.
            await handleChildEnded(id)
            return
        }
        await stop(reason: .ok, message: "Remote closed connection.")
    }

    /// Ends this session after its ARAP or PPP child, and reports that once: `ARAPServer` frees the
    /// session's place only when it hears of the end.
    private func handleChildEnded(_ endedID: String) async {
        guard !isStopped else { return }
        isStopped = true
        readTask?.cancel()
        readTask = nil
        arapChild = nil
        pppChild = nil
        forwardStream = nil
        onEnded?(endedID)
        resumeWaiters()
    }

    private func publishPreHandoffSnapshot() {
        let snap = ARAPClientSnapshot(
            id: id,
            transportDescription: stream.deviceDescription,
            phase: phase,
            username: "",
            isGuest: false,
            arapVersion: nil,
            assignedAddress: nil,
            connectSpeed: connectSpeed,
            connectedAt: connectedAt,
            rxPackets: 0,
            txPackets: 0,
            rxBytes: 0,
            txBytes: 0,
            dialInProtocol: .arap
        )
        onUpdate?(snap)
    }

    private func resumeWaiters() {
        let waiters = completionWaiters
        completionWaiters.removeAll()
        for w in waiters {
            w.resume()
        }
    }
}
