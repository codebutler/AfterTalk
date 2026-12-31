// Exports.swift
// AfterTalkEmbed
//
// The embedder ABI. Imports come from wasm module "aftertalk"; exports are
// the `at_*` functions. Record formats are in AfterTalkEmbedKit/Records.swift.
//
// The embedder never calls back into the module from inside an import:
// frames, replies and requests it receives during one are queued and handed
// in after the import returns.

#if os(WASI)
import AfterTalkEmbedKit
import Logging
import WASILibc
@_spi(ExperimentalCustomExecutors) import _Concurrency
import HostPolledExecutor

// MARK: Imports

/// Transmit one Ethernet frame (802.3 + SNAP) onto the LAN.
@_extern(wasm, module: "aftertalk", name: "host_send_frame")
func host_send_frame(_ ptr: UnsafeRawPointer?, _ len: Int32)

/// One UTF-8 log line. Level: 0 trace, 1 debug, 2 info, 3 warning, 4 error.
@_extern(wasm, module: "aftertalk", name: "host_log")
func host_log(_ level: Int32, _ ptr: UnsafeRawPointer?, _ len: Int32)

/// One event record: `responseReady` (op 0x80) or `sessionLost` (op 0x81).
/// A host switches on the op.
@_extern(wasm, module: "aftertalk", name: "host_event")
func host_event(_ ptr: UnsafeRawPointer?, _ len: Int32)

/// One volume call record; the embedder answers with `at_volume_reply`.
@_extern(wasm, module: "aftertalk", name: "host_volume_call")
func host_volume_call(_ ptr: UnsafeRawPointer?, _ len: Int32)

private func pass(_ bytes: [UInt8], to sink: (UnsafeRawPointer?, Int32) -> Void) {
    bytes.withUnsafeBytes { sink($0.baseAddress, Int32(clamping: $0.count)) }
}

private func bytes(_ ptr: UnsafeRawPointer?, _ len: Int32) -> [UInt8] {
    guard let ptr, len > 0 else { return [] }
    return Array(UnsafeRawBufferPointer(start: ptr, count: Int(len)))
}

struct HostLogHandler: LogHandler {
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level
    let label: String

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(
        level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?,
        source: String, file: String, function: String, line: UInt
    ) {
        let code: Int32 = switch level {
        case .trace: 0
        case .debug: 1
        case .info, .notice: 2
        case .warning: 3
        case .error, .critical: 4
        }
        pass(Array("[\(label)] \(message)".utf8)) { host_log(code, $0, $1) }
    }
}

nonisolated(unsafe) private var station: EmbedStation?
/// Stations closed (by `at_close`, or replaced by `at_open`) that are still
/// finishing: their server sessions' replies, fork closes and CloseSess.
/// Volume replies still reach them (call IDs are unique across stations).
nonisolated(unsafe) private var closingStations: [EmbedStation] = []

private func closeStation() {
    closingStations.removeAll { $0.isFinished }
    if let station {
        station.close()
        closingStations.append(station)
    }
    station = nil
}
nonisolated(unsafe) private var runtimeReady = false

// MARK: Exports

@_expose(wasm, "at_alloc")
@_cdecl("at_alloc")
func at_alloc(_ size: Int32) -> UnsafeMutableRawPointer? {
    malloc(Int(max(1, size)))
}

@_expose(wasm, "at_free")
@_cdecl("at_free")
func at_free(_ ptr: UnsafeMutableRawPointer?) {
    free(ptr)
}

/// Open the station with the 6-byte MAC at `macPtr`. `logLevel` is the
/// lowest level passed to `host_log` (0 trace … 4 error). Opening again
/// closes the previous station. Returns 0.
@_expose(wasm, "at_open")
@_cdecl("at_open")
func at_open(_ macPtr: UnsafeRawPointer, _ logLevel: Int32) -> Int32 {
    if !runtimeReady {
        _createExecutors(factory: ReactorExecutorFactory.self)
        let level: Logger.Level = [.trace, .debug, .info, .warning, .error][Int(max(0, min(4, logLevel)))]
        LoggingSystem.bootstrap { label in HostLogHandler(logLevel: level, label: label) }
        runtimeReady = true
    }
    closeStation()
    station = EmbedStation(
        mac: bytes(macPtr, 6),
        host: EmbedHost(
            sendFrame: { pass($0) { host_send_frame($0, $1) } },
            event: { pass($0) { host_event($0, $1) } },
            volumeCall: { pass($0) { host_volume_call($0, $1) } }
        )
    )
    return 0
}

/// Close the station. Requests fail with `badState` until `at_open`. On the
/// following `at_poll`s its client sessions' CloseSess go out, and its
/// server stops as serverStop does (each session's command in progress
/// finishes and replies, its forks close, then CloseSess; the host keeps
/// answering volume calls meanwhile, `at_volume_reply`); then its node and
/// port close. Returns 0.
@_expose(wasm, "at_close")
@_cdecl("at_close")
func at_close() -> Int32 {
    closeStation()
    return 0
}

/// Hand the station one Ethernet frame from the LAN.
@_expose(wasm, "at_receive_frame")
@_cdecl("at_receive_frame")
func at_receive_frame(_ ptr: UnsafeRawPointer?, _ len: Int32) {
    if let station {
        station.receiveFrame(bytes(ptr, len))
    } else {
        // No open station: one still closing hears its sessions' last
        // answers (AttentionReply, CloseSessReply, TRel).
        let frame = bytes(ptr, len)
        closingStations.filter { !$0.isFinished }.forEach { $0.receiveFrame(frame) }
    }
}

/// Run ready jobs. Returns milliseconds until the next timer, 0 if more work
/// is ready (call again soon), or -1 if nothing is scheduled until the next
/// frame, request or volume reply.
@_expose(wasm, "at_poll")
@_cdecl("at_poll")
func at_poll() -> Int32 {
    guard runtimeReady else { return -1 }
    return ReactorExecutor.shared.poll(budget: 10_000)
}

/// Start a request (one record). Returns its id (> 0), or a negative
/// EmbedStatus. The response is announced by a `responseReady` event.
@_expose(wasm, "at_request")
@_cdecl("at_request")
func at_request(_ ptr: UnsafeRawPointer?, _ len: Int32) -> Int32 {
    guard let station else { return EmbedStatus.badState.rawValue }
    return station.request(bytes(ptr, len))
}

/// The response record for request `id` (its first 4 bytes are its length),
/// allocated with `at_alloc`: the embedder frees it with `at_free`. 0 if the
/// response is not ready or was already taken.
@_expose(wasm, "at_take_response")
@_cdecl("at_take_response")
func at_take_response(_ id: Int32) -> UnsafeMutableRawPointer? {
    guard id > 0, let record = station?.takeResponse(UInt32(id)), let ptr = malloc(record.count) else { return nil }
    record.withUnsafeBytes { ptr.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    return ptr
}

/// Answer a volume call (one record, `id` = the call's). Returns 0, or a
/// negative EmbedStatus.
@_expose(wasm, "at_volume_reply")
@_cdecl("at_volume_reply")
func at_volume_reply(_ ptr: UnsafeRawPointer?, _ len: Int32) -> Int32 {
    let record = bytes(ptr, len)
    closingStations.removeAll { $0.isFinished }
    var result = EmbedStatus.badState.rawValue
    for candidate in [station].compactMap({ $0 }) + closingStations {
        result = candidate.volumeReply(record)
        // Malformed, or answered: done. Unknown call ID: maybe another's.
        if result != EmbedStatus.badState.rawValue { return result }
    }
    return result
}
#endif
