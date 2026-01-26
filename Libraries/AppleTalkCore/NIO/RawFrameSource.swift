// RawFrameSource.swift
// AppleTalkCore
//
// Raw Ethernet frame source using kqueue/DispatchSource for efficient I/O.
// Eliminates actor hops by using GCD for event-driven reads.

import Foundation
import Dispatch
import NIOCore
import Logging

/// A raw Ethernet frame source using kqueue via DispatchSource for true event-driven I/O.
/// This eliminates actor hops - frames flow directly from the device to consumers.
public final class RawFrameSource: @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.rawframesource")
    private let device: RawEthernetIO
    private let readQueue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var closed = false
    private let lock = NSLock()
    private var frameCount = 0

    /// Source for yielding frames to consumers
    private var frameSource: NIOAsyncSequenceProducer<Data, NIOAsyncSequenceProducerBackPressureStrategies.HighLowWatermark, RawFrameSourceDelegate>.Source?

    /// The async sequence of incoming frames
    public let frames: NIOAsyncSequenceProducer<Data, NIOAsyncSequenceProducerBackPressureStrategies.HighLowWatermark, RawFrameSourceDelegate>

    /// Create a new raw frame source
    /// - Parameters:
    ///   - device: The raw Ethernet I/O device (BPFDevice on macOS)
    public init(device: RawEthernetIO) {
        self.device = device
        self.readQueue = DispatchQueue(label: "com.codebutler.aftertalk.rawframe", qos: .userInteractive)

        // Create the async sequence producer
        let delegate = RawFrameSourceDelegate()
        let result = NIOAsyncSequenceProducer.makeSequence(
            elementType: Data.self,
            backPressureStrategy: NIOAsyncSequenceProducerBackPressureStrategies.HighLowWatermark(
                lowWatermark: 4,
                highWatermark: 32
            ),
            finishOnDeinit: true,
            delegate: delegate
        )
        self.frameSource = result.source
        self.frames = result.sequence
    }

    /// Start reading frames from the device using kqueue
    public func start() {
        lock.lock()
        defer { lock.unlock() }

        guard !closed, readSource == nil else { return }

        // Create a dispatch source that triggers when the FD is readable
        // This uses kqueue under the hood on macOS, epoll on Linux
        let source = DispatchSource.makeReadSource(
            fileDescriptor: device.fileDescriptor,
            queue: readQueue
        )

        source.setEventHandler { [weak self] in
            self?.handleReadable()
        }

        source.setCancelHandler { [weak self] in
            self?.handleCancelled()
        }

        self.readSource = source
        source.resume()
    }

    /// Stop reading and close the device
    public func stop() {
        lock.lock()
        let wasActive = !closed
        closed = true
        let source = readSource
        readSource = nil
        lock.unlock()

        if wasActive {
            source?.cancel()
            frameSource?.finish()
            device.close()
        }
    }

    /// Write a frame to the device (thread-safe)
    public func writeFrame(_ frame: Data) throws {
        try device.writeFrame(frame)
    }

    /// The underlying file descriptor (for advanced use)
    public var fileDescriptor: Int32 {
        device.fileDescriptor
    }

    // MARK: - Private

    private func handleReadable() {
        lock.lock()
        let isClosed = closed
        lock.unlock()

        guard !isClosed else { return }

        do {
            // Read all available frames
            let frames = try device.readFrames()
            for frame in frames {
                frameCount += 1
                // Log raw frame info: dest MAC, src MAC, ethertype/length
                if frame.count >= 14 {
                    let destMac = frame[0..<6].map { String(format: "%02X", $0) }.joined(separator: ":")
                    let srcMac = frame[6..<12].map { String(format: "%02X", $0) }.joined(separator: ":")
                    let typeLen = UInt16(frame[12]) << 8 | UInt16(frame[13])
                    logger.trace("Raw frame #\(frameCount): \(frame.count)B \(srcMac) -> \(destMac) type/len=0x\(String(format: "%04X", typeLen))")
                }
                if let source = frameSource {
                    _ = source.yield(frame)
                }
            }
        } catch {
            logger.error("Read error: \(error)")
            // On permanent error, stop
            stop()
        }
    }

    private func handleCancelled() {
        // Clean up when source is cancelled
        lock.lock()
        readSource = nil
        lock.unlock()
    }

    deinit {
        stop()
    }
}

/// Delegate for the async sequence producer
public final class RawFrameSourceDelegate: NIOAsyncSequenceProducerDelegate, Sendable {
    public init() {}

    public func produceMore() {
        // We're push-based (driven by kqueue events), so nothing to do here
    }

    public func didTerminate() {
        // Consumer disconnected
    }
}
