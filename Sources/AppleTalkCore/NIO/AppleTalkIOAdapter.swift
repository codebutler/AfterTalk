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

    public init() {}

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

        let spec = AppleTalkInterfaceSpec.parse(interface)

        // Create raw Ethernet device via factory
        let rawDevice = try await PlatformFactory.createRawEthernetDeviceAsync(
            interface: spec.sendInterface,
            promiscuous: promiscuous,
            enableSNAPFilter: true
        )
        logger.debug("Raw Ethernet device opened, fd=\(rawDevice.fileDescriptor)")

        guard stateLock.withLock({ openGeneration == gen }) else {
            rawDevice.close()
            throw CancellationError()
        }

        // Get our MAC address; close rawDevice on failure so FD isn't leaked
        let sourceMac: [UInt8]
        do {
            if let deviceMac = rawDevice.hardwareAddressBytes {
                sourceMac = deviceMac
            } else {
                sourceMac = try PlatformFactory.macAddress(for: spec.sendInterface)
            }
        } catch {
            rawDevice.close()
            throw error
        }
        logger.debug("Source MAC: \(sourceMac.map { $0.hex(2) }.joined(separator: ":"))")

        // Create and start the channel
        let chan = AppleTalkIOChannel(device: rawDevice, sourceMac: sourceMac)
        let frames = QueuedFrameDevice(capacity: 64, transmit: { _ in })
        chan.setFrameObserver { frames.deliver($0) }
        let installed: Bool = stateLock.withLock {
            guard openGeneration == gen else { return false }
            self.frameQueue = frames
            self.unreadFrames.removeAll()
            self.device = rawDevice
            self.channel = chan
            self.isOpen = true
            if let localAddress = self.localAddress {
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

        // Start reading into bounded buffer
        let task = Task { [weak self] in
            var packetCount = 0
            for await message in chan.incomingDatagrams {
                guard let self else { break }
                packetCount += 1
                self.logger.trace("Adapter received packet #\(packetCount): type=\(message.protocolType) to socket=\(message.destination.socket)")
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
                self.enqueueDatagram(datagram)
            }
            self?.logger.debug("Adapter read task ended after \(packetCount) packets")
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

    private func enqueueDatagram(_ datagram: AppleTalkDatagram) {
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
