// ANAAudioHostIO.swift
// AppleNetworkAssistant
//
// Cross-platform host microphone capture and speaker playback wrapper for ANA 4.0
// Audio Announce and Two-Way Voice Talk (excluded from WASI via `#if !os(WASI)`).
//
// - macOS (`#if os(macOS)`): Uses Apple `AudioToolbox` (`AudioQueueNewInput` / `AudioQueueNewOutput`)
//   at native 22,050 Hz mono 16-bit signed PCM. Callbacks run on CoreAudio's internal real-time
//   audio threads, never blocking Swift's cooperative thread pool.
// - Linux (`#if os(Linux)`): Non-blocking PCM pipe bridge on a dedicated non-cooperative
//   `DispatchQueue` using PipeWire (`pw-cat`/`pw-record`), PulseAudio (`paplay`/`parec`), or
//   ALSA (`aplay`/`arecord`) when available, with graceful `ANAAudioHostError.noAudioDevice`
//   fallback on headless hosts without audio hardware.

#if !os(WASI)
import Foundation
import Dispatch

#if os(macOS)
import AudioToolbox
#endif

// MARK: - Host Audio Errors

/// Errors raised when opening or operating host microphone/speaker audio I/O.
public enum ANAAudioHostError: Error, Sendable, Equatable, CustomStringConvertible {
    /// No audio playback or capture backend/device is available on this host.
    case noAudioDevice(String)
    /// Underlying OS audio subsystem failed to initialize or start.
    case deviceFailed(String)

    public var description: String {
        switch self {
        case .noAudioDevice(let msg): return "No host audio device available: \(msg)"
        case .deviceFailed(let msg): return "Host audio I/O error: \(msg)"
        }
    }
}

// MARK: - Host Audio Capture (Microphone -> Mono Float PCM Stream)

/// Captures live mono floating-point audio (`-1.0...1.0`) from the host's default microphone
/// at the requested sample rate (default `22,050` Hz, matching ANA 4.0's native rate).
@safe
public final class ANAAudioCapture: @unchecked Sendable {
    /// Sample rate in Hertz (`22050.0` default).
    public let sampleRateHz: Double
    /// Number of mono samples per emitted chunk (`~50 ms` = `1104` samples at 22,050 Hz, divisible by 6 for MACE).
    public let chunkSampleCount: Int

    private let lock = NSLock()
    private var isRunning = false
    private var continuation: AsyncStream<[Float]>.Continuation?

    #if os(macOS)
    private var queue: AudioQueueRef?
    private var buffers: [AudioQueueBufferRef] = unsafe []
    #elseif os(Linux)
    private let ioQueue = DispatchQueue(label: "com.codebutler.aftertalk.ana.audio.capture")
    private var process: Process?
    #endif

    public init(sampleRateHz: Double = 22050.0, chunkSampleCount: Int = 1104) {
        self.sampleRateHz = sampleRateHz
        // Align chunk size to a multiple of 6 samples so MACE 3:1/6:1 frames never pad mid-stream.
        let aligned = max(60, (chunkSampleCount / 6) * 6)
        self.chunkSampleCount = aligned
    }

    deinit {
        stop()
    }

    /// Start capturing live microphone audio and return an `AsyncStream<[Float]>` of mono PCM chunks.
    public func start() throws -> AsyncStream<[Float]> {
        lock.lock()
        defer { lock.unlock() }
        if isRunning {
            stopLocked()
        }

        var capturedCont: AsyncStream<[Float]>.Continuation?
        let stream = AsyncStream<[Float]>(bufferingPolicy: .bufferingNewest(16)) { cont in
            capturedCont = cont
        }
        self.continuation = capturedCont

        #if os(macOS)
        try startMacOSLocked()
        #elseif os(Linux)
        try startLinuxLocked()
        #else
        capturedCont?.finish()
        self.continuation = nil
        throw ANAAudioHostError.noAudioDevice("Live microphone capture is not supported on this platform.")
        #endif

        isRunning = true
        return stream
    }

    /// Stop microphone capture and finish the PCM stream.
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    private func emitSamples(_ samples: [Float]) {
        let cont: AsyncStream<[Float]>.Continuation? = lock.withLock {
            isRunning ? continuation : nil
        }
        cont?.yield(samples)
    }

    private func stopLocked() {
        isRunning = false
        #if os(macOS)
        if let q = unsafe queue {
            unsafe AudioQueueStop(q, true)
            unsafe AudioQueueDispose(q, true)
            unsafe queue = nil
            unsafe buffers.removeAll()
        }
        #elseif os(Linux)
        if let proc = process {
            if proc.isRunning { proc.terminate() }
            process = nil
        }
        #endif
        continuation?.finish()
        continuation = nil
    }

    #if os(macOS)
    private func startMacOSLocked() throws {
        var desc = AudioStreamBasicDescription(
            mSampleRate: sampleRateHz,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var newQueue: AudioQueueRef?
        let userData = unsafe Unmanaged.passUnretained(self).toOpaque()
        let createStatus = unsafe AudioQueueNewInput(
            &desc,
            anaMacAudioInputCallback,
            userData,
            nil,
            nil,
            0,
            &newQueue
        )
        guard createStatus == noErr, let q = unsafe newQueue else {
            throw ANAAudioHostError.noAudioDevice("AudioQueueNewInput failed (OSStatus \(createStatus))")
        }

        let bufferBytes = UInt32(chunkSampleCount * 2)
        var allocated: [AudioQueueBufferRef] = unsafe []
        for _ in 0..<4 {
            var bufRef: AudioQueueBufferRef?
            let allocStatus = unsafe AudioQueueAllocateBuffer(q, bufferBytes, &bufRef)
            guard allocStatus == noErr, let buf = unsafe bufRef else {
                unsafe AudioQueueDispose(q, true)
                throw ANAAudioHostError.deviceFailed("AudioQueueAllocateBuffer failed (OSStatus \(allocStatus))")
            }
            let enqStatus = unsafe AudioQueueEnqueueBuffer(q, buf, 0, nil)
            guard enqStatus == noErr else {
                unsafe AudioQueueDispose(q, true)
                throw ANAAudioHostError.deviceFailed("AudioQueueEnqueueBuffer failed (OSStatus \(enqStatus))")
            }
            unsafe allocated.append(buf)
        }

        let startStatus = unsafe AudioQueueStart(q, nil)
        guard startStatus == noErr else {
            unsafe AudioQueueDispose(q, true)
            throw ANAAudioHostError.deviceFailed("AudioQueueStart (input) failed (OSStatus \(startStatus))")
        }

        unsafe self.queue = q
        unsafe self.buffers = allocated
    }

    fileprivate func handleMacInputBuffer(queue q: AudioQueueRef, buffer: AudioQueueBufferRef) {
        let byteCount = Int(unsafe buffer.pointee.mAudioDataByteSize)
        if byteCount >= 2 {
            let sampleCount = byteCount / 2
            var floats = [Float](repeating: 0, count: sampleCount)
            let rawPtr = unsafe buffer.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
            for i in 0..<sampleCount {
                floats[i] = Float(unsafe rawPtr[i]) / 32768.0
            }
            emitSamples(floats)
        }
        let stillRunning = lock.withLock { isRunning }
        if stillRunning {
            _ = unsafe AudioQueueEnqueueBuffer(q, buffer, 0, nil)
        }
    }
    #endif

    #if os(Linux)
    private func startLinuxLocked() throws {
        let rateStr = "\(Int(sampleRateHz.rounded()))"
        let candidates: [(path: String, args: [String])] = [
            ("/usr/bin/pw-record", ["--format", "s16", "--rate", rateStr, "--channels", "1", "-"]),
            ("/usr/bin/parec", ["--format=s16le", "--rate=\(rateStr)", "--channels=1"]),
            ("/usr/bin/arecord", ["-q", "-f", "S16_LE", "-r", rateStr, "-c", "1", "-t", "raw", "-"]),
        ]
        guard let tool = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw ANAAudioHostError.noAudioDevice("No Linux capture tool found (pw-record, parec, or arecord).")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tool.path)
        proc.arguments = tool.args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            throw ANAAudioHostError.deviceFailed("Failed to launch \(tool.path): \(error)")
        }
        self.process = proc

        let readHandle = pipe.fileHandleForReading
        let targetBytes = chunkSampleCount * 2
        ioQueue.async { [weak self] in
            var pending = Data()
            while let self, self.lock.withLock({ self.isRunning }) {
                let chunk = readHandle.availableData
                if chunk.isEmpty { break }
                pending.append(chunk)
                while pending.count >= targetBytes {
                    let slice = pending.prefix(targetBytes)
                    pending.removeFirst(targetBytes)
                    var floats = [Float](repeating: 0, count: targetBytes / 2)
                    let base = slice.startIndex
                    for i in 0..<floats.count {
                        let lo = UInt16(slice[base + i * 2])
                        let hi = UInt16(slice[base + i * 2 + 1]) << 8
                        floats[i] = Float(Int16(bitPattern: lo | hi)) / 32768.0
                    }
                    self.emitSamples(floats)
                }
            }
            try? readHandle.close()
        }
    }
    #endif
}

#if os(macOS)
@unsafe
private func anaMacAudioInputCallback(
    _ inUserData: UnsafeMutableRawPointer?,
    _ inAQ: AudioQueueRef,
    _ inBuffer: AudioQueueBufferRef,
    _ inStartTime: UnsafePointer<AudioTimeStamp>,
    _ inNumberPacketDescriptions: UInt32,
    _ inPacketDescs: UnsafePointer<AudioStreamPacketDescription>?
) {
    guard let raw = unsafe inUserData else { return }
    let capture = unsafe Unmanaged<ANAAudioCapture>.fromOpaque(raw).takeUnretainedValue()
    unsafe capture.handleMacInputBuffer(queue: inAQ, buffer: inBuffer)
}
#endif

// MARK: - Host Audio Playback (Mono Float PCM -> Speaker)

/// Plays mono floating-point audio (`-1.0...1.0`) to the host's default speaker output
/// at the requested sample rate (default `22,050` Hz, matching ANA 4.0 Talk receive audio).
@safe
public final class ANAAudioPlayer: @unchecked Sendable {
    /// Sample rate in Hertz (`22050.0` default).
    public let sampleRateHz: Double

    private let lock = NSLock()
    private var isRunning = false
    private var sampleRing: [Int16] = []

    #if os(macOS)
    private var queue: AudioQueueRef?
    private var buffers: [AudioQueueBufferRef] = unsafe []
    private let bufferSamples: Int = 1024
    #elseif os(Linux)
    private let ioQueue = DispatchQueue(label: "com.codebutler.aftertalk.ana.audio.playback")
    private var process: Process?
    private var writeHandle: FileHandle?
    #endif

    public init(sampleRateHz: Double = 22050.0) {
        self.sampleRateHz = sampleRateHz
    }

    deinit {
        stop()
    }

    /// Open and start the host speaker playback stream.
    public func start() throws {
        lock.lock()
        defer { lock.unlock() }
        if isRunning { stopLocked() }
        sampleRing.removeAll()

        #if os(macOS)
        try startMacOSLocked()
        #elseif os(Linux)
        try startLinuxLocked()
        #else
        throw ANAAudioHostError.noAudioDevice("Host audio playback is not supported on this platform.")
        #endif

        isRunning = true
    }

    /// Enqueue normalized mono floating-point samples (`-1.0...1.0`) for playback.
    public func enqueue(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        #if os(macOS)
        lock.lock()
        if isRunning {
            // Keep ring bounded to ~1.5 seconds to avoid runaway latency on jittery networks.
            let maxBuffered = Int(sampleRateHz * 1.5)
            if sampleRing.count + samples.count > maxBuffered {
                let drop = min(sampleRing.count, (sampleRing.count + samples.count) - maxBuffered)
                sampleRing.removeFirst(drop)
            }
            sampleRing.reserveCapacity(sampleRing.count + samples.count)
            for s in samples {
                sampleRing.append(Int16(ANAAudioCodec.floatToSigned16Int(s)))
            }
        }
        lock.unlock()
        #elseif os(Linux)
        var bytes = Data(capacity: samples.count * 2)
        for s in samples {
            let u = UInt16(bitPattern: Int16(ANAAudioCodec.floatToSigned16Int(s)))
            bytes.append(UInt8(u & 0xFF))
            bytes.append(UInt8((u >> 8) & 0xFF))
        }
        let payload = bytes
        let handle = lock.withLock { isRunning ? writeHandle : nil }
        if let handle {
            ioQueue.async {
                try? handle.write(contentsOf: payload)
            }
        }
        #endif
    }

    /// Stop playback and release host speaker hardware.
    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    private func stopLocked() {
        isRunning = false
        sampleRing.removeAll()
        #if os(macOS)
        if let q = unsafe queue {
            unsafe AudioQueueStop(q, true)
            unsafe AudioQueueDispose(q, true)
            unsafe queue = nil
            unsafe buffers.removeAll()
        }
        #elseif os(Linux)
        if let h = writeHandle {
            try? h.close()
            writeHandle = nil
        }
        if let proc = process {
            if proc.isRunning { proc.terminate() }
            process = nil
        }
        #endif
    }

    #if os(macOS)
    private func startMacOSLocked() throws {
        var desc = AudioStreamBasicDescription(
            mSampleRate: sampleRateHz,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var newQueue: AudioQueueRef?
        let userData = unsafe Unmanaged.passUnretained(self).toOpaque()
        let createStatus = unsafe AudioQueueNewOutput(
            &desc,
            anaMacAudioOutputCallback,
            userData,
            nil,
            nil,
            0,
            &newQueue
        )
        guard createStatus == noErr, let q = unsafe newQueue else {
            throw ANAAudioHostError.noAudioDevice("AudioQueueNewOutput failed (OSStatus \(createStatus))")
        }

        let bufferBytes = UInt32(bufferSamples * 2)
        var allocated: [AudioQueueBufferRef] = unsafe []
        for _ in 0..<4 {
            var bufRef: AudioQueueBufferRef?
            let allocStatus = unsafe AudioQueueAllocateBuffer(q, bufferBytes, &bufRef)
            guard allocStatus == noErr, let buf = unsafe bufRef else {
                unsafe AudioQueueDispose(q, true)
                throw ANAAudioHostError.deviceFailed("AudioQueueAllocateBuffer (output) failed (OSStatus \(allocStatus))")
            }
            unsafe buf.pointee.mAudioDataByteSize = bufferBytes
            let dst = unsafe buf.pointee.mAudioData.assumingMemoryBound(to: Int16.self)
            for i in 0..<bufferSamples {
                unsafe dst[i] = 0
            }
            let enqStatus = unsafe AudioQueueEnqueueBuffer(q, buf, 0, nil)
            guard enqStatus == noErr else {
                unsafe AudioQueueDispose(q, true)
                throw ANAAudioHostError.deviceFailed("AudioQueueEnqueueBuffer (output) failed (OSStatus \(enqStatus))")
            }
            unsafe allocated.append(buf)
        }

        let startStatus = unsafe AudioQueueStart(q, nil)
        guard startStatus == noErr else {
            unsafe AudioQueueDispose(q, true)
            throw ANAAudioHostError.deviceFailed("AudioQueueStart (output) failed (OSStatus \(startStatus))")
        }

        unsafe self.queue = q
        unsafe self.buffers = allocated
    }

    fileprivate func handleMacOutputBuffer(queue q: AudioQueueRef, buffer: AudioQueueBufferRef) {
        let count = bufferSamples
        let dst = unsafe buffer.pointee.mAudioData.assumingMemoryBound(to: Int16.self)

        lock.lock()
        let running = isRunning
        let take = min(count, sampleRing.count)
        if take > 0 {
            for i in 0..<take {
                unsafe dst[i] = sampleRing[i]
            }
            sampleRing.removeFirst(take)
        }
        lock.unlock()

        if take < count {
            for i in take..<count {
                unsafe dst[i] = 0
            }
        }
        unsafe buffer.pointee.mAudioDataByteSize = UInt32(count * 2)
        if running {
            _ = unsafe AudioQueueEnqueueBuffer(q, buffer, 0, nil)
        }
    }
    #endif

    #if os(Linux)
    private func startLinuxLocked() throws {
        let rateStr = "\(Int(sampleRateHz.rounded()))"
        let candidates: [(path: String, args: [String])] = [
            ("/usr/bin/pw-play", ["--format", "s16", "--rate", rateStr, "--channels", "1", "-"]),
            ("/usr/bin/paplay", ["--raw", "--format=s16le", "--rate=\(rateStr)", "--channels=1"]),
            ("/usr/bin/aplay", ["-q", "-f", "S16_LE", "-r", rateStr, "-c", "1", "-t", "raw", "-"]),
        ]
        guard let tool = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw ANAAudioHostError.noAudioDevice("No Linux playback tool found (pw-play, paplay, or aplay).")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tool.path)
        proc.arguments = tool.args
        let pipe = Pipe()
        proc.standardInput = pipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            throw ANAAudioHostError.deviceFailed("Failed to launch \(tool.path): \(error)")
        }
        self.process = proc
        self.writeHandle = pipe.fileHandleForWriting
    }
    #endif
}

#if os(macOS)
@unsafe
private func anaMacAudioOutputCallback(
    _ inUserData: UnsafeMutableRawPointer?,
    _ inAQ: AudioQueueRef,
    _ inBuffer: AudioQueueBufferRef
) {
    guard let raw = unsafe inUserData else { return }
    let player = unsafe Unmanaged<ANAAudioPlayer>.fromOpaque(raw).takeUnretainedValue()
    unsafe player.handleMacOutputBuffer(queue: inAQ, buffer: inBuffer)
}
#endif
#endif
