#if !os(WASI)
// RawFrameSource.swift
// AppleTalkCore
//
// Raw Ethernet frame source using kqueue/DispatchSource for efficient I/O.
// Eliminates actor hops by using GCD for event-driven reads.

public import Foundation
import Dispatch
public import NIOCore
import Logging
import Utilities

/// A raw Ethernet frame source using kqueue via DispatchSource for true event-driven I/O.
/// This eliminates actor hops - frames flow directly from the device to consumers.
public final class RawFrameSource: Sendable {
    private let logger = Logger(label: "com.codebutler.aftertalk.rawframesource")
    private let device: any RawEthernetIO
    private let readQueue: DispatchQueue

    private struct State {
        var readSource: SourceBox<any DispatchSourceRead>?
        var closed = false
        var isSuspended = false
        /// How often the consumer has asked for more frames.
        var demandCount: UInt64 = 0
        var frameCount = 0
    }

    private let state = Locked(State())

    /// Source for yielding frames to consumers
    private let frameSource: NIOAsyncSequenceProducer<Data, NIOAsyncSequenceProducerBackPressureStrategies.HighLowWatermark, RawFrameSourceDelegate>.Source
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
        state.withLock { state in
            guard !state.closed, state.readSource == nil else { return }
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

            state.readSource = SourceBox(source)
            state.isSuspended = false
            source.resume()
        }
    }

    /// Stop reading and close the device
    public func stop() {
        let (wasActive, source, wasSuspended) = state.withLock { state -> (Bool, SourceBox<any DispatchSourceRead>?, Bool) in
            let active = !state.closed
            state.closed = true
            let currentSource = state.readSource
            state.readSource = nil
            let suspended = state.isSuspended
            state.isSuspended = false
            return (active, currentSource, suspended)
        }

        guard wasActive else { return }

        frameSource.finish()
        if let source {
            // A suspended DispatchSource must be resumed before cancelling or releasing
            if wasSuspended {
                source.value.resume()
            }
            // Device will be closed safely inside the cancel handler once GCD releases the FD
            source.value.cancel()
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
        state.withLock { $0.demandCount }
    }

    var isReadingSuspended: Bool {
        state.withLock { $0.isSuspended }
    }

    func resumeReadingIfSuspended() {
        state.withLock { state in
            state.demandCount &+= 1
            guard !state.closed, state.isSuspended, let source = state.readSource else { return }
            state.isSuspended = false
            source.value.resume()
        }
    }

    /// Pause reading after `yield` reported a full buffer.
    ///
    /// The consumer runs on another thread and may drain the buffer and ask for more before this
    /// runs. That request is not repeated, so pausing after it would stop reception for good.
    func suspendReading(unlessDemandSince mark: UInt64) {
        state.withLock { state in
            guard state.demandCount == mark, !state.closed, !state.isSuspended, let source = state.readSource else { return }
            state.isSuspended = true
            source.value.suspend()
        }
    }

    private func handleReadable() {
        let isClosed = state.withLock { $0.closed }
        guard !isClosed else { return }

        do {
            // Read all available frames
            let frames = try device.readFrames()
            for frame in frames {
                let number = state.withLock { state in
                    state.frameCount += 1
                    return state.frameCount
                }
                // Log raw frame info: dest MAC, src MAC, ethertype/length (slice-safe)
                if frame.count >= 14 {
                    let base = frame.startIndex
                    let destMac = frame[base..<(base + 6)].map { $0.hex(2) }.joined(separator: ":")
                    let srcMac = frame[(base + 6)..<(base + 12)].map { $0.hex(2) }.joined(separator: ":")
                    let typeLen = UInt16(frame[base + 12]) << 8 | UInt16(frame[base + 13])
                    logger.trace("Raw frame #\(number): \(frame.count)B \(srcMac) -> \(destMac) type/len=0x\(typeLen.hex(4))")
                }
                let mark = demandMark()
                switch frameSource.yield(frame) {
                case .produceMore:
                    break
                case .stopProducing:
                    suspendReading(unlessDemandSince: mark)
                case .dropped:
                    break
                }
            }
        } catch {
            logger.error("Read error: \(error)")
            // On permanent error, stop
            stop()
        }
    }

    private func handleCancelled() {
        state.withLock { state in
            state.readSource = nil
            state.isSuspended = false
        }
    }

    deinit {
        stop()
    }
}

/// Delegate for the async sequence producer
public final class RawFrameSourceDelegate: NIOAsyncSequenceProducerDelegate, Sendable {
    private struct State {
        var onProduceMore: (@Sendable () -> Void)?
        var onTerminate: (@Sendable () -> Void)?
    }

    private let state = Locked(State())

    public init() {}

    func setHandlers(
        onProduceMore: @escaping @Sendable () -> Void,
        onTerminate: @escaping @Sendable () -> Void
    ) {
        state.withLock { state in
            state.onProduceMore = onProduceMore
            state.onTerminate = onTerminate
        }
    }

    public func produceMore() {
        let handler = state.withLock { $0.onProduceMore }
        handler?()
    }

    public func didTerminate() {
        let handler = state.withLock { $0.onTerminate }
        handler?()
    }
}
#endif // !os(WASI)
