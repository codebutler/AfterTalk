#if !os(WASI)
// AppleTalkIOAdapter.swift
// AppleTalkCore
//
// Adapter that wraps AppleTalkIOChannel to provide the AppleTalkDatagramIO interface.
// This allows existing code (like ASPServer) to use the new efficient I/O layer.

public import Foundation
import NIOConcurrencyHelpers
import Logging
import Utilities

/// Adapter that provides AppleTalkDatagramIO and AppleTalkFrameIO interfaces over AppleTalkIOChannel
public final class AppleTalkIOAdapter: AppleTalkDatagramIO, AppleTalkFrameIO, @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.ioadapter")
    private let stateLock = NIOLock()
    private var channel: AppleTalkIOChannel?
    private var device: (any RawEthernetIO)?
    private var readBuffer: [AppleTalkDatagram] = []
    private var readBufferHead = 0
    private let maxBufferedDatagrams = 4096
    /// Copies of the latest raw frames for `readFrame`. The channel is the only reader of the
    /// device; a second one would steal frames from it.
    private var frameQueue: QueuedFrameDevice?
    private var unreadFrames: [Data] = []
    private var readTask: Task<Void, Never>?
    private var localAddress: AppleTalkAddress?
    private var isOpen = false
    private let openDevice: @Sendable (_ interface: String, _ promiscuous: Bool) async throws -> any RawEthernetIO
    private let reopenInterval: Duration

    public convenience init() {
        self.init(reopenInterval: .seconds(2)) { interface, promiscuous in
            try await PlatformFactory.createRawEthernetDeviceAsync(
                interface: interface,
                promiscuous: promiscuous,
                enableSNAPFilter: true
            )
        }
    }

    init(
        reopenInterval: Duration,
        openDevice: @escaping @Sendable (_ interface: String, _ promiscuous: Bool) async throws -> any RawEthernetIO
    ) {
        self.reopenInterval = reopenInterval
        self.openDevice = openDevice
    }

    deinit {
        let (task, chan, dev) = stateLock.withLock { () -> (Task<Void, Never>?, AppleTalkIOChannel?, (any RawEthernetIO)?) in
            let t = readTask
            let c = channel
            let d = device
            readTask = nil
            channel = nil
            device = nil
            isOpen = false
            readBuffer.removeAll()
            readBufferHead = 0
            return (t, c, d)
        }
        task?.cancel()
        if let chan {
            chan.stop()
        } else {
            dev?.close()
        }
    }

    private var openGeneration: UInt64 = 0

    public func open(interface: String, promiscuous: Bool) async throws {
        logger.debug("AppleTalkIOAdapter opening on \(interface)")

        // Close any previously open resources before re-opening
        await close()
        let gen: UInt64 = stateLock.withLock {
            openGeneration &+= 1
            return openGeneration
        }

        let sendInterface = AppleTalkInterfaceSpec.parse(interface).sendInterface
        let chan = try await openChannel(on: sendInterface, promiscuous: promiscuous, generation: gen)

        // Start reading into bounded buffer
        let task = Task { [weak self] in
            var current = chan
            while true {
                for await message in current.incomingDatagrams {
                    guard let self else { return }
                    self.enqueueDatagram(message)
                }
                guard let self,
                      let next = await self.reopenChannel(
                          on: sendInterface, promiscuous: promiscuous, generation: gen
                      ) else { return }
                current = next
            }
        }

        let keepTask: Bool = stateLock.withLock {
            guard openGeneration == gen else { return false }
            self.readTask = task
            return true
        }
        if !keepTask {
            task.cancel()
        }
    }

    /// Opens the interface's raw Ethernet device and starts a channel over it.
    private func openChannel(
        on interface: String, promiscuous: Bool, generation: UInt64
    ) async throws -> AppleTalkIOChannel {
        let rawDevice = try await openDevice(interface, promiscuous)
        logger.debug("Raw Ethernet device opened, fd=\(rawDevice.fileDescriptor)")

        // Get our MAC address; close rawDevice on failure so FD isn't leaked
        let sourceMac: [UInt8]
        do {
            sourceMac = try rawDevice.hardwareAddressBytes ?? PlatformFactory.macAddress(for: interface)
        } catch {
            rawDevice.close()
            throw error
        }
        logger.debug("Source MAC: \(sourceMac.map { $0.hex(2) }.joined(separator: ":"))")

        // Create and start the channel
        let chan = AppleTalkIOChannel(device: rawDevice, sourceMac: sourceMac)
        let installed: Bool = stateLock.withLock {
            guard openGeneration == generation else { return false }
            let frames = frameQueue ?? QueuedFrameDevice(capacity: 64, transmit: { _ in })
            frameQueue = frames
            chan.setFrameObserver { frames.deliver($0) }
            device = rawDevice
            channel = chan
            isOpen = true
            if let localAddress {
                chan.setLocalAddress(localAddress)
            }
            return true
        }
        guard installed else {
            rawDevice.close()
            throw CancellationError()
        }

        chan.start()
        logger.debug("AppleTalkIOChannel started")
        return chan
    }

    /// Opens the interface again after reading from it failed for good, trying until it works.
    ///
    /// That happens when an interface goes away, such as `vmenet0` when the last virtual machine
    /// stops, or a USB adapter that is unplugged. A server has to be reachable again when the
    /// interface is back, so this does not give up. `nil` once the adapter was closed.
    private func reopenChannel(
        on interface: String, promiscuous: Bool, generation: UInt64
    ) async -> AppleTalkIOChannel? {
        guard stateLock.withLock({ openGeneration == generation }) else { return nil }
        logger.warning("Reading from \(interface) stopped. Waiting for the interface to come back.")
        while (try? await Task.sleep(for: reopenInterval)) != nil {
            guard stateLock.withLock({ openGeneration == generation }) else { return nil }
            do {
                let chan = try await openChannel(on: interface, promiscuous: promiscuous, generation: generation)
                logger.notice("Reading from \(interface) again.")
                return chan
            } catch {
                logger.debug("\(interface) is not back: \(error)")
            }
        }
        return nil
    }

    public func close() async {
        let (task, chan, dev, frames) = stateLock.withLock { () -> (Task<Void, Never>?, AppleTalkIOChannel?, (any RawEthernetIO)?, QueuedFrameDevice?) in
            openGeneration &+= 1
            let t = readTask
            let c = channel
            let d = device
            readTask = nil
            channel = nil
            device = nil
            isOpen = false
            readBuffer.removeAll()
            readBufferHead = 0
            let f = frameQueue
            frameQueue = nil
            unreadFrames.removeAll()
            return (t, c, d, f)
        }
        task?.cancel()
        frames?.close()
        if let chan {
            chan.stop()
        } else {
            dev?.close()
        }
    }

    public func setLocalAddress(network: UInt16, node: UInt8) async throws {
        let address = AppleTalkAddress(network: network, node: node, socket: 0)
        let chan = stateLock.withLock { () -> AppleTalkIOChannel? in
            localAddress = address
            return channel
        }
        chan?.setLocalAddress(address)
    }

    public func sendDDP(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payload: Data
    ) async throws {
        guard let chan = stateLock.withLock({ channel }) else {
            throw NSError(domain: "AppleTalkCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Channel not open"])
        }
        try await chan.sendDDP(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payload: payload
        )
    }

    public func sendDDPBatch(
        destination: AppleTalkAddress,
        sourceSocket: UInt8,
        protocolType: UInt8,
        payloads: [Data]
    ) async throws {
        guard let chan = stateLock.withLock({ channel }) else {
            throw NSError(domain: "AppleTalkCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Channel not open"])
        }
        try await chan.sendDDPBatch(
            destination: destination,
            sourceSocket: sourceSocket,
            protocolType: protocolType,
            payloads: payloads
        )
    }

    public func readDDP() async throws -> AppleTalkDatagram? {
        try Task.checkCancellation()

        if let datagram = try dequeueDatagramOrThrowIfClosed() {
            return datagram
        }

        // Wait briefly for incoming packets, propagating cancellation cleanly
        try await Task.sleep(nanoseconds: 1_000_000)

        return try dequeueDatagramOrThrowIfClosed()
    }

    // MARK: - AppleTalkFrameIO

    public func sendFrame(_ frame: Data) async throws {
        guard let chan = stateLock.withLock({ channel }) else {
            throw NSError(domain: "AppleTalkCore", code: 6, userInfo: [NSLocalizedDescriptionKey: "Channel not open"])
        }
        try chan.writeRawFrame(frame)
    }

    public func readFrame() async throws -> Data? {
        try dequeueFrame()
    }

    /// Reads one frame, parking until one arrives or `deadline` passes.
    public func readFrame(until deadline: ContinuousClock.Instant) async throws -> Data? {
        if let frame = try dequeueFrame() { return frame }
        guard let frames = stateLock.withLock({ frameQueue }) else { return nil }
        _ = try await frames.waitForFrames(until: deadline)
        return try dequeueFrame()
    }

    private func dequeueFrame() throws -> Data? {
        try stateLock.withLock {
            guard let frameQueue else {
                throw NSError(domain: "AppleTalkCore", code: 7, userInfo: [NSLocalizedDescriptionKey: "Device not open"])
            }
            if unreadFrames.isEmpty {
                unreadFrames = try frameQueue.readFrames()
            }
            return unreadFrames.isEmpty ? nil : unreadFrames.removeFirst()
        }
    }

    // MARK: - Private Buffer Helpers

    private func enqueueDatagram(_ message: DDPMessage) {
        let datagram = AppleTalkDatagram(
            sourceNet: message.source.network,
            sourceNode: message.source.node,
            sourceSocket: message.source.socket,
            destinationNet: message.destination.network,
            destinationNode: message.destination.node,
            destinationSocket: message.destination.socket,
            protocolType: message.protocolType,
            payload: message.payload
        )
        stateLock.withLock {
            let bufferedCount = readBuffer.count - readBufferHead
            if bufferedCount >= maxBufferedDatagrams {
                // Drop oldest datagram to enforce bounded memory
                readBufferHead += 1
            }
            readBuffer.append(datagram)
            compactBufferIfNeededLocked()
        }
    }

    private func dequeueDatagramOrThrowIfClosed() throws -> AppleTalkDatagram? {
        try stateLock.withLock {
            if readBufferHead < readBuffer.count {
                let datagram = readBuffer[readBufferHead]
                readBufferHead += 1
                compactBufferIfNeededLocked()
                return datagram
            }
            guard isOpen else {
                throw NSError(domain: "AppleTalkCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "Channel not open"])
            }
            return nil
        }
    }

    private func compactBufferIfNeededLocked() {
        if readBufferHead >= readBuffer.count {
            readBuffer.removeAll(keepingCapacity: true)
            readBufferHead = 0
        } else if readBufferHead >= 256 && readBufferHead * 2 >= readBuffer.count {
            readBuffer.removeFirst(readBufferHead)
            readBufferHead = 0
        }
    }
}
#endif // !os(WASI)
