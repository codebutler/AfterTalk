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

#if os(Linux)
/// PipeWire's programs for raw samples on a pipe.
enum ANAPipeWire {
    /// The command that runs `pw-record` or `pw-play` with raw samples on its standard output or input.
    ///
    /// Up to PipeWire 1.0, `-` always means raw samples. Later versions expect or write an AU file there and have
    /// `--raw` for samples (`man pw-cat`), which the older ones refuse as unknown. So a shell asks the program for its
    /// options and then becomes the program, which keeps its process ID.
    static func command(program: String, sampleRate: String) -> (path: String, args: [String]) {
        let script = """
        if "$0" --help </dev/null 2>&1 | grep -q -e --raw; then exec "$0" --raw "$@"; else exec "$0" "$@"; fi
        """
        return ("/bin/sh", [
            "-c", script, program, "--format", "s16", "--rate", sampleRate, "--channels", "1", "-",
        ])
    }
}
#endif

// MARK: - Host Audio Capture (Microphone -> Mono Float PCM Stream)

/// Captures live mono floating-point audio (`-1.0...1.0`) from the host's default microphone
/// at the requested sample rate (default `22,050` Hz, matching ANA 4.0's native rate).
///
/// `@unchecked` because `lock` guards all variables, among them the C pointers of Audio Queue Services.
@safe
public final class ANAAudioCapture: @unchecked Sendable {
    /// Sample rate in Hertz (`22050.0` default).
    public let sampleRateHz: Double
    /// Number of mono samples per emitted chunk (`~50 ms` = `1104` samples at 22,050 Hz, divisible by 6 for MACE).
    public let chunkSampleCount: Int

    private let lock = NSLock()
    private var isRunning = false
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var storedFailure: ANAAudioHostError?

    /// Why the stream ended although nobody called ``stop()``, for example because the recording program quit.
    public var failure: ANAAudioHostError? { lock.withLock { storedFailure } }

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
        stop()
        lock.lock()
        defer { lock.unlock() }

        var capturedCont: AsyncStream<[Float]>.Continuation?
        let stream = AsyncStream<[Float]>(bufferingPolicy: .bufferingNewest(16)) { cont in
            capturedCont = cont
        }
        self.continuation = capturedCont
        storedFailure = nil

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
    ///
    /// The device is stopped without holding `lock`: on macOS `AudioQueueStop(_:_:)` with an immediate stop waits
    /// for callbacks that are running, and those take `lock`.
    public func stop() {
        lock.lock()
        isRunning = false
        let finished = continuation
        continuation = nil
        #if os(macOS)
        let stoppedQueue = unsafe queue
        unsafe queue = nil
        unsafe buffers.removeAll()
        #elseif os(Linux)
        let stoppedProcess = process
        process = nil
        #endif
        lock.unlock()

        #if os(macOS)
        if let q = unsafe stoppedQueue {
            unsafe AudioQueueStop(q, true)
            unsafe AudioQueueDispose(q, true)
        }
        #elseif os(Linux)
        if let stoppedProcess, stoppedProcess.isRunning { stoppedProcess.terminate() }
        #endif
        finished?.finish()
    }

    private func emitSamples(_ samples: [Float]) {
        let cont: AsyncStream<[Float]>.Continuation? = lock.withLock {
            isRunning ? continuation : nil
        }
        cont?.yield(samples)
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
            ("/usr/bin/pw-record", []),
            ("/usr/bin/parec", ["--format=s16le", "--rate=\(rateStr)", "--channels=1"]),
            ("/usr/bin/arecord", ["-q", "-f", "S16_LE", "-r", rateStr, "-c", "1", "-t", "raw", "-"]),
        ]
        let tools = candidates.filter { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard !tools.isEmpty else {
            throw ANAAudioHostError.noAudioDevice("No Linux capture tool found (pw-record, parec, or arecord).")
        }
        try startLinuxLocked(tools: tools, sampleRate: rateStr)
    }

    /// Records with the first of `tools` that starts. The others are for when it ends without any sound, as `pw-record`
    /// does on a computer that has it but doesn't run PipeWire.
    private func startLinuxLocked(tools: [(path: String, args: [String])], sampleRate: String) throws {
        let tool = tools[0], others = Array(tools.dropFirst())
        let proc = Process()
        let command = tool.path.hasPrefix("/usr/bin/pw-")
            ? ANAPipeWire.command(program: tool.path, sampleRate: sampleRate) : tool
        proc.executableURL = URL(fileURLWithPath: command.path)
        proc.arguments = command.args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            guard others.isEmpty else { return try startLinuxLocked(tools: others, sampleRate: sampleRate) }
            throw ANAAudioHostError.deviceFailed("Failed to launch \(tool.path): \(error)")
        }
        self.process = proc

        let readHandle = pipe.fileHandleForReading
        let targetBytes = chunkSampleCount * 2
        ioQueue.async { [weak self] in
            var pending = Data()
            var hasSound = false
            while let self, self.lock.withLock({ self.isRunning && self.process === proc }) {
                let chunk = readHandle.availableData
                if chunk.isEmpty { break }
                hasSound = true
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
            self?.recorderEnded(proc, name: tool.path, others: hasSound ? [] : others, sampleRate: sampleRate)
        }
    }

    /// Tries the next program, or ends the stream and says why, unless ``stop()`` ended the recording.
    private func recorderEnded(
        _ ended: Process, name: String, others: [(path: String, args: [String])], sampleRate: String
    ) {
        let finished: AsyncStream<[Float]>.Continuation? = lock.withLock {
            guard isRunning, process === ended else { return nil }
            if !others.isEmpty, (try? startLinuxLocked(tools: others, sampleRate: sampleRate)) != nil { return nil }
            isRunning = false
            process = nil
            storedFailure = .deviceFailed("\((name as NSString).lastPathComponent) stopped recording. Check that a microphone is connected and sound works")
            defer { continuation = nil }
            return continuation
        }
        // It can have closed its output and still run.
        if ended.isRunning { ended.terminate() }
        finished?.finish()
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
///
/// `@unchecked` because `lock` guards all variables, among them the C pointers of Audio Queue Services.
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
    /// Bytes handed to `ioQueue` that the player hasn't taken yet.
    private var queuedBytes = 0
    #endif
    private var storedFailure: ANAAudioHostError?

    /// Why the playback ended by itself, or `nil`. Only Linux reports this.
    public var failure: ANAAudioHostError? { lock.withLock { storedFailure } }

    public init(sampleRateHz: Double = 22050.0) {
        self.sampleRateHz = sampleRateHz
    }

    deinit {
        stop()
    }

    /// Open and start the host speaker playback stream.
    public func start() throws {
        stop()
        lock.lock()
        defer { lock.unlock() }
        sampleRing.removeAll()
        storedFailure = nil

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
        // Like the macOS ring, hold at most about 1.5 seconds. When the player stalls, drop new audio.
        let maxQueued = Int(sampleRateHz * 1.5) * 2
        let handle: FileHandle? = lock.withLock {
            guard isRunning, let writeHandle, queuedBytes + payload.count <= max(maxQueued, payload.count) else { return nil }
            queuedBytes += payload.count
            return writeHandle
        }
        if let handle {
            ioQueue.async { [weak self] in
                try? handle.write(contentsOf: payload)
                guard let self else { return }
                self.lock.withLock { self.queuedBytes -= payload.count }
            }
        }
        #endif
    }

    /// Stop playback and release host speaker hardware.
    ///
    /// The device is stopped without holding `lock`, because `AudioQueueStop(_:_:)` waits for running callbacks
    /// that take it.
    public func stop() {
        lock.lock()
        isRunning = false
        sampleRing.removeAll()
        #if os(macOS)
        let stoppedQueue = unsafe queue
        unsafe queue = nil
        unsafe buffers.removeAll()
        #elseif os(Linux)
        let stoppedProcess = process
        let stoppedHandle = writeHandle
        process = nil
        writeHandle = nil
        #endif
        lock.unlock()

        #if os(macOS)
        if let q = unsafe stoppedQueue {
            unsafe AudioQueueStop(q, true)
            unsafe AudioQueueDispose(q, true)
        }
        #elseif os(Linux)
        // Ending the player first makes a write that is blocked on it fail. The pipe is closed after that write,
        // on the same queue, so its descriptor can't be reused while the write still runs.
        if let stoppedProcess, stoppedProcess.isRunning { stoppedProcess.terminate() }
        if let stoppedHandle {
            ioQueue.async { try? stoppedHandle.close() }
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
            ("/usr/bin/pw-play", []),
            ("/usr/bin/paplay", ["--raw", "--format=s16le", "--rate=\(rateStr)", "--channels=1"]),
            ("/usr/bin/aplay", ["-q", "-f", "S16_LE", "-r", rateStr, "-c", "1", "-t", "raw", "-"]),
        ]
        let tools = candidates.filter { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard !tools.isEmpty else {
            throw ANAAudioHostError.noAudioDevice("No Linux playback tool found (pw-play, paplay, or aplay).")
        }

        // Writing to a player that has ended raises SIGPIPE, which ends the process by default. Linux has no
        // per-pipe option for that, so ignore it as SwiftNIO does; the write then fails with EPIPE.
        _ = signal(SIGPIPE, SIG_IGN)
        try startLinuxLocked(tools: tools, sampleRate: rateStr)
    }

    /// Plays with the first of `tools` that starts. The others are for when it ends by itself, as `pw-play` does on a
    /// computer that has it but doesn't run PipeWire.
    private func startLinuxLocked(tools: [(path: String, args: [String])], sampleRate: String) throws {
        let tool = tools[0], others = Array(tools.dropFirst())
        let proc = Process()
        let command = tool.path.hasPrefix("/usr/bin/pw-")
            ? ANAPipeWire.command(program: tool.path, sampleRate: sampleRate) : tool
        proc.executableURL = URL(fileURLWithPath: command.path)
        proc.arguments = command.args
        let pipe = Pipe()
        proc.standardInput = pipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        proc.terminationHandler = { [weak self] ended in
            self?.playerEnded(ended, name: tool.path, others: others, sampleRate: sampleRate)
        }
        do {
            try proc.run()
        } catch {
            guard others.isEmpty else { return try startLinuxLocked(tools: others, sampleRate: sampleRate) }
            throw ANAAudioHostError.deviceFailed("Failed to launch \(tool.path): \(error)")
        }
        self.process = proc
        self.writeHandle = pipe.fileHandleForWriting
    }

    /// Goes on with the next program, or ends the playback and says why, unless ``stop()`` ended it.
    private func playerEnded(
        _ ended: Process, name: String, others: [(path: String, args: [String])], sampleRate: String
    ) {
        let oldHandle: FileHandle? = lock.withLock {
            guard isRunning, process === ended else { return nil }
            let oldHandle = writeHandle
            if !others.isEmpty, (try? startLinuxLocked(tools: others, sampleRate: sampleRate)) != nil { return oldHandle }
            isRunning = false
            process = nil
            writeHandle = nil
            storedFailure = .deviceFailed("\((name as NSString).lastPathComponent) stopped playing. Check that speakers are connected and sound works")
            return oldHandle
        }
        // After the writes that still use it, as in `stop()`.
        if let oldHandle { ioQueue.async { try? oldHandle.close() } }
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
