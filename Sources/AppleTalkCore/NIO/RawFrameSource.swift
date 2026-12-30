#if !os(WASI)
// RawFrameSource.swift
// AppleTalkCore
//
// Raw Ethernet frame source using kqueue/DispatchSource for efficient I/O.
// Eliminates actor hops by using GCD for event-driven reads.

public import Foundation
import Dispatch
public import NIOCore
import NIOConcurrencyHelpers
import Logging
import Utilities

/// A raw Ethernet frame source using kqueue via DispatchSource for true event-driven I/O.
/// This eliminates actor hops - frames flow directly from the device to consumers.
public final class RawFrameSource: @unchecked Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.rawframesource")
    private let device: any RawEthernetIO
    private let readQueue: DispatchQueue
    private var readSource: (any DispatchSourceRead)?
    private var closed = false
    private var isSuspended = false
    /// How often the consumer has asked for more frames.
    private var demandCount: UInt64 = 0
    private let lock = NIOLock()
    private var frameCount = 0

    /// Source for yielding frames to consumers
    private var frameSource: NIOAsyncSequenceProducer<Data, NIOAsyncSequenceProducerBackPressureStrategies.HighLowWatermark, RawFrameSourceDelegate>.Source?
    private let delegate: RawFrameSourceDelegate

    /// The async sequence of incoming frames
    public let frames: NIOAsyncSequenceProducer<Data, NIOAsyncSequenceProducerBackPressureStrategies.HighLowWatermark, RawFrameSourceDelegate>

    /// Create a new raw frame source
    /// - Parameters:
    ///   - device: The raw Ethernet I/O device (BPFDevice on macOS)
    public init(device: any RawEthernetIO) {
        self.device = device
        self.readQueue = DispatchQueue(label: "com.codebutler.aftertalk.rawframe", qos: .userInteractive)

        let delegate = RawFrameSourceDelegate()
        self.delegate = delegate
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

        delegate.setHandlers(
            onProduceMore: { [weak self] in
                self?.resumeReadingIfSuspended()
            },
            onTerminate: { [weak self] in
                self?.stop()
            }
        )
    }

    /// Start reading frames from the device using kqueue
    public func start() {
        lock.withLock {
            guard !closed, readSource == nil else { return }
            let fd = device.fileDescriptor
            guard fd >= 0 else {
                logger.error("Cannot start RawFrameSource: device file descriptor is closed")
                return
            }

            // Create a dispatch source that triggers when the FD is readable
            // This uses kqueue under the hood on macOS, epoll on Linux
            let source = DispatchSource.makeReadSource(
                fileDescriptor: fd,
                queue: readQueue
            )

            source.setEventHandler { [weak self] in
                self?.handleReadable()
            }

            // Capture device directly so it is closed strictly AFTER GCD stops monitoring the FD,
            // even if `self` is already deallocated when the cancel handler fires.
            let capturedDevice = self.device
            source.setCancelHandler { [weak self] in
                capturedDevice.close()
                self?.handleCancelled()
            }

            self.readSource = source
            self.isSuspended = false
            source.resume()
        }
    }

    /// Stop reading and close the device
    public func stop() {
        let (wasActive, source, wasSuspended) = lock.withLock { () -> (Bool, (any DispatchSourceRead)?, Bool) in
            let active = !closed
            closed = true
            let currentSource = readSource
            readSource = nil
            let suspended = isSuspended
            isSuspended = false
            return (active, currentSource, suspended)
        }

        guard wasActive else { return }

        frameSource?.finish()
        if let source {
            // A suspended DispatchSource must be resumed before cancelling or releasing
            if wasSuspended {
                source.resume()
            }
            // Device will be closed safely inside the cancel handler once GCD releases the FD
            source.cancel()
        } else {
            // Source was never started, safe to close directly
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

    /// The consumer's demand so far. Take it before `yield`, for `suspendReading(unlessDemandSince:)`.
    func demandMark() -> UInt64 {
        lock.withLock { demandCount }
    }

    var isReadingSuspended: Bool {
        lock.withLock { isSuspended }
    }

    func resumeReadingIfSuspended() {
        lock.withLock {
            demandCount &+= 1
            guard !closed, isSuspended, let source = readSource else { return }
            isSuspended = false
            source.resume()
        }
    }

    /// Pause reading after `yield` reported a full buffer.
    ///
    /// The consumer runs on another thread and may drain the buffer and ask for more before this
    /// runs. That request is not repeated, so pausing after it would stop reception for good.
    func suspendReading(unlessDemandSince mark: UInt64) {
        lock.withLock {
            guard demandCount == mark, !closed, !isSuspended, let source = readSource else { return }
            isSuspended = true
            source.suspend()
        }
    }

    private func handleReadable() {
        let isClosed = lock.withLock { closed }
        guard !isClosed else { return }

        do {
            // Read all available frames
            let frames = try device.readFrames()
            for frame in frames {
                frameCount += 1
                // Log raw frame info: dest MAC, src MAC, ethertype/length (slice-safe)
                if frame.count >= 14 {
                    let base = frame.startIndex
                    let destMac = frame[base..<(base + 6)].map { $0.hex(2) }.joined(separator: ":")
                    let srcMac = frame[(base + 6)..<(base + 12)].map { $0.hex(2) }.joined(separator: ":")
                    let typeLen = UInt16(frame[base + 12]) << 8 | UInt16(frame[base + 13])
                    logger.trace("Raw frame #\(frameCount): \(frame.count)B \(srcMac) -> \(destMac) type/len=0x\(typeLen.hex(4))")
                }
                if let source = frameSource {
                    let mark = demandMark()
                    switch source.yield(frame) {
                    case .produceMore:
                        break
                    case .stopProducing:
                        suspendReading(unlessDemandSince: mark)
                    case .dropped:
                        break
                    }
                }
            }
        } catch {
            logger.error("Read error: \(error)")
            // On permanent error, stop
            stop()
        }
    }

    private func handleCancelled() {
        lock.withLock {
            readSource = nil
            isSuspended = false
        }
    }

    deinit {
        stop()
    }
}

/// Delegate for the async sequence producer
public final class RawFrameSourceDelegate: NIOAsyncSequenceProducerDelegate, @unchecked Sendable {
    private let lock = NIOLock()
    private var onProduceMore: (@Sendable () -> Void)?
    private var onTerminate: (@Sendable () -> Void)?

    public init() {}

    func setHandlers(
        onProduceMore: @escaping @Sendable () -> Void,
        onTerminate: @escaping @Sendable () -> Void
    ) {
        lock.withLock {
            self.onProduceMore = onProduceMore
            self.onTerminate = onTerminate
        }
    }

    public func produceMore() {
        let handler = lock.withLock { onProduceMore }
        handler?()
    }

    public func didTerminate() {
        let handler = lock.withLock { onTerminate }
        handler?()
    }
}
#endif // !os(WASI)
