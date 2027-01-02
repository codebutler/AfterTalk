// TashTalkConnection.swift
// AppleTalkCore
//
// Lets several nodes of this program use one TashTalk adapter: the Chooser, the servers and the router.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

/// One node's connection to a TashTalk adapter.
///
/// A serial port can be open only once. All connections to the same device therefore share an adapter, and behave
/// as if each had an adapter of its own on the same LocalTalk cable: every connection gets the frames that the
/// others send, and finds a node ID taken that another one has (*Inside AppleTalk, 2nd Ed.*, Ch. 1,
/// "Dynamic node ID assignment").
public actor TashTalkConnection {
    private let name: String
    private let configuration: SerialPortConfiguration
    private let hotplugPolicy: TashTalkHotplugPolicy
    private let serialStream: (any SerialByteStream)?
    private let streamFactory: (@Sendable () async throws -> any SerialByteStream)?

    /// Kept after ``close()``, for the numbers.
    private var adapter: SharedTashTalkAdapter?
    private var member: Int?
    private var isOpening = false
    /// Calls of ``open(device:onFrame:)`` that wait for an earlier one.
    private var openers: [CheckedContinuation<Void, Never>] = []
    /// Changes on every open and close, so that an open that took long notices.
    private var generation: UInt64 = 0
    /// Ends the calls of ``open(device:onFrame:)`` that came before a close.
    private var closes: UInt64 = 0

    /// - Parameters:
    ///   - name: Names the link in log messages.
    ///   - serialStream: Used in place of a serial device, and not shared. It can't be reopened after an unplug.
    ///   - streamFactory: Makes the stream for each connection, in place of a serial device. Not shared.
    public init(
        name: String,
        configuration: SerialPortConfiguration,
        hotplugPolicy: TashTalkHotplugPolicy,
        serialStream: (any SerialByteStream)? = nil,
        streamFactory: (@Sendable () async throws -> any SerialByteStream)? = nil
    ) {
        self.name = name
        self.configuration = configuration
        self.hotplugPolicy = hotplugPolicy
        self.serialStream = serialStream
        self.streamFactory = streamFactory
    }

    /// Whether the adapter is connected, being looked for again, or closed.
    public var state: TashTalkLinkState {
        get async { await member == nil ? .disconnected : adapter?.link.state ?? .disconnected }
    }

    /// Times the adapter came back after an unplug.
    public var reconnectCount: UInt64 { get async { await adapter?.link.reconnectCount ?? 0 } }

    /// Path of the serial device in use. Empty with an injected stream.
    public var devicePath: String { get async { await adapter?.link.devicePath ?? "" } }

    /// Frames that the adapter received and discarded since it was opened or came back.
    public var decoderStats: (framesReceived: UInt64, crcErrors: UInt64, framingErrors: UInt64, abortedFrames: UInt64) {
        get async { await adapter?.link.decoderStats ?? (0, 0, 0, 0) }
    }

    /// Connects to the adapter, and opens it if this is its first link. The link has no node ID until
    /// ``setNodeIDs(_:)``, so that a node can be probed for first.
    ///
    /// Does nothing if the link is open. While another call opens it, this one waits for the result.
    ///
    /// - Parameters:
    ///   - device: Path of the serial device, or `nil` for the only USB serial port.
    ///   - onFrame: Called for each frame with a valid FCS, one at a time and in order.
    public func open(device: String?, onFrame: @escaping @Sendable (LLAPFrame) async -> Void) async throws {
        let closedBefore = closes
        while isOpening { await withCheckedContinuation { openers.append($0) } }
        // The other call may have opened it, or a close came after this call.
        guard member == nil else { return }
        guard closes == closedBefore else { throw CancellationError() }
        isOpening = true
        defer {
            isOpening = false
            for opener in openers { opener.resume() }
            openers = []
        }
        generation &+= 1
        let mine = generation
        let adapter = adapter(for: device)
        self.adapter = adapter
        let joined = try await adapter.join(device: device, onFrame: onFrame)
        guard generation == mine else {
            await adapter.leave(joined)
            throw CancellationError()
        }
        member = joined
    }

    private func adapter(for device: String?) -> SharedTashTalkAdapter {
        if serialStream != nil || streamFactory != nil {
            return adapter ?? SharedTashTalkAdapter(link: serialLink)
        }
        return SharedTashTalkAdapter.adapter(for: device) { serialLink }
    }

    private var serialLink: TashTalkSerialLink {
        TashTalkSerialLink(
            name: name, configuration: configuration, hotplugPolicy: hotplugPolicy,
            serialStream: serialStream, streamFactory: streamFactory
        )
    }

    /// Gives up the node IDs. The last link closes the adapter.
    public func close() async {
        generation &+= 1
        closes &+= 1
        guard let member else { return }
        self.member = nil
        await adapter?.leave(member)
    }

    /// Takes node IDs, for which the adapter answers `lapENQ` and `lapRTS`. They are kept when the adapter
    /// is unplugged, even though this throws then.
    public func setNodeIDs(_ bitmap: TashTalkNodeBitmap) async throws {
        guard let adapter, let member else { throw AppleTalkIOError.deviceNotOpen }
        try await adapter.setNodeIDs(bitmap, of: member)
    }

    /// Sends a frame to the cable and to the other links. While the adapter is unplugged, only those get it.
    public func transmit(_ frame: LLAPFrame) async throws {
        guard let adapter, let member else { throw AppleTalkIOError.deviceNotOpen }
        try await adapter.transmit(frame, from: member)
    }
}

/// A TashTalk adapter with all ``TashTalkConnection``s to it.
private actor SharedTashTalkAdapter {
    private struct Member {
        let frames: AsyncStream<LLAPFrame>.Continuation
        let delivering: Task<Void, Never>
        var nodeIDs = TashTalkNodeBitmap()
    }

    private struct Weak {
        weak var adapter: SharedTashTalkAdapter?
    }

    private static let adapters = Locked<[Weak]>([])

    /// Where the adapter was first looked for. It may have returned under another path since.
    private nonisolated let firstPath: String

    /// The adapter at `device`, which all links to it share.
    static func adapter(for device: String?, link: () -> TashTalkSerialLink) -> SharedTashTalkAdapter {
        let onlyPath = device == nil ? onlyDevicePath() : nil
        let path = device ?? onlyPath ?? TashTalkConstants.autoDeviceToken
        return adapters.withLock { adapters in
            adapters.removeAll { $0.adapter == nil }
            let known = adapters.compactMap { known in
                known.adapter.map { (adapter: $0, place: $0.link.place.withLock { $0 }) }
            }
            if let same = known.first(where: { ($0.place.path.isEmpty ? $0.adapter.firstPath : $0.place.path) == path }) {
                return same.adapter
            }
            // The only device is the one that another link is waiting for, unless it was there beside that one.
            if let onlyPath, let waiting = known.first(where: { $0.place.searchedBesides?.contains(onlyPath) == false }) {
                return waiting.adapter
            }
            let adapter = SharedTashTalkAdapter(link: link(), firstPath: path)
            adapters.append(Weak(adapter: adapter))
            return adapter
        }
    }

    /// Where `auto` leads, so that it meets a link that names the same device.
    private static func onlyDevicePath() -> String? {
        #if os(WASI)
        return nil
        #else
        var others: Set<String> = []
        return try? SerialPortDiscovery.onlyDevice(among: SerialPortDiscovery.availableDevices(), besides: &others).path
        #endif
    }

    /// Frames that wait for a link that is slow to take them, as in a receive buffer.
    private static let queueLength = 256

    let link: TashTalkSerialLink
    private var members: [Int: Member] = [:]
    private var nextMember = 0
    /// Opening and closing the serial port take turns.
    private var isBusy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(link: TashTalkSerialLink, firstPath: String = "") {
        self.link = link
        self.firstPath = firstPath
    }

    func join(device: String?, onFrame: @escaping @Sendable (LLAPFrame) async -> Void) async throws -> Int {
        await takeTurn()
        defer { endTurn() }
        if await link.state == .disconnected {
            try await link.open(device: device) { [weak self] frame in await self?.deliver(frame) }
            // After an adapter that was given up as lost, other links are still here.
            if !members.isEmpty { try? await link.setNodeIDs(nodeIDs()) }
        }
        nextMember += 1
        let (frames, continuation) = AsyncStream.makeStream(of: LLAPFrame.self, bufferingPolicy: .bufferingOldest(Self.queueLength))
        members[nextMember] = Member(frames: continuation, delivering: Task {
            for await frame in frames { await onFrame(frame) }
        })
        return nextMember
    }

    func leave(_ member: Int) async {
        guard let gone = members.removeValue(forKey: member) else { return }
        gone.frames.finish()
        gone.delivering.cancel()
        await takeTurn()
        defer { endTurn() }
        if members.isEmpty {
            await link.close()
        } else {
            try? await link.setNodeIDs(nodeIDs())
        }
    }

    func setNodeIDs(_ bitmap: TashTalkNodeBitmap, of member: Int) async throws {
        guard members[member] != nil else { throw AppleTalkIOError.deviceNotOpen }
        members[member]?.nodeIDs = bitmap
        try await link.setNodeIDs(nodeIDs())
    }

    func transmit(_ frame: LLAPFrame, from member: Int) async throws {
        guard members[member] != nil else { throw AppleTalkIOError.deviceNotOpen }
        for (other, value) in members where other != member { value.frames.yield(frame) }
        if members.contains(where: { $0.key != member && $0.value.nodeIDs.contains(frame.destinationNode) }) {
            // The cable has nobody else with that node ID, and the adapter does not answer itself.
            if frame.lapType == TashTalkConstants.lapENQ {
                members[member]?.frames.yield(LLAPFrame(
                    destinationNode: frame.sourceNode, sourceNode: frame.destinationNode, lapType: TashTalkConstants.lapACK
                ))
            }
            return
        }
        try await link.transmit(frame)
    }

    private func deliver(_ frame: LLAPFrame) {
        for member in members.values { member.frames.yield(frame) }
    }

    private func nodeIDs() -> TashTalkNodeBitmap {
        TashTalkNodeBitmap(nodeIDs: (1...254).filter { node in members.values.contains { $0.nodeIDs.contains(node) } })
    }

    private func takeTurn() async {
        guard isBusy else {
            isBusy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func endTurn() {
        if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
    }
}
