// TashTalkDiscovery.swift
// AppleTalkCore
//
// Pure-Swift, WASI-safe TashTalk v2 Self-ID auto-discovery (`0x04` -> `0x00 0xFB 'TT' ...`)
// and graceful USB hotplug policy/state types.
//
// Verified against:
//   - `lampmerchant/tashtalk` issue #2 (TashTalk v2 Self-ID probe `0x04` -> `0x00 0xFB 'TT' <ver>`)
//   - `lampmerchant/tashtalk/documentation/protocol.md` (1024x `0x00` NOP resync, 1 Mbps 8N1 RTS/CTS)
//   - `lampmerchant/tashrouter` issue #12 (graceful USB disconnect/reconnect without lockup on shutdown)

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Discovered TashTalk Bridge

/// A USB serial device verified to be a TashTalk LocalTalk bridge via the v2 Self-ID probe
/// (`0x04` → `0x00 0xFB 'TT' <major><minor><patch>`, `lampmerchant/tashtalk #2`).
public struct TashTalkDiscoveredDevice: Identifiable, Equatable, Hashable, Codable, Sendable {
    /// Stable device identifier (the serial path).
    public var id: String { device.path }
    /// Underlying serial port descriptor (`/dev/cu.usbserial-*`, `/dev/ttyUSB*`, etc.).
    public let device: SerialPortDevice
    /// Decoded firmware Self-ID returned by the TashTalk adapter.
    public let selfID: TashTalkSelfID

    /// Create a verified TashTalk discovery entry.
    public init(device: SerialPortDevice, selfID: TashTalkSelfID) {
        self.device = device
        self.selfID = selfID
    }

    /// Friendly display label including the verified firmware version
    /// (e.g. `"TashTalk v2.1.3 — cu.usbserial-FT1234"`).
    public var displayLabel: String {
        "TashTalk v\(selfID.displayVersion) — \(device.name)"
    }
}

// MARK: - Hotplug & Reconnect Policy

/// Connection lifecycle state of a ``TashTalkService`` or `TashTalkRouterPort` serial link.
public enum TashTalkLinkState: Equatable, Hashable, Sendable {
    /// Port has not been opened or was explicitly closed.
    case disconnected
    /// Serial link is open, synchronized, and actively framing LocalTalk packets.
    case connected
    /// USB serial bridge disconnected or reset unexpectedly; attempting automatic recovery.
    case reconnecting(attempt: Int)
}

/// Configuration controlling graceful USB hotplug recovery when a TashTalk serial adapter
/// is unplugged, bumped, or power-cycled (`lampmerchant/tashrouter #12`).
public struct TashTalkHotplugPolicy: Equatable, Hashable, Sendable {
    /// Whether automatic reconnect recovery is enabled after an unexpected serial EOF/error.
    public var enabled: Bool
    /// Delay before the first reconnect attempt.
    public var initialRetryDelay: Duration
    /// Upper bound for exponential backoff between reconnect attempts.
    public var maxRetryDelay: Duration
    /// Maximum number of consecutive reconnect attempts before giving up (`nil` = retry until closed).
    public var maxRetries: Int?
    /// When `true`, sends `0x04` Self-ID after reopening to verify the reattached device is a TashTalk v2 bridge.
    public var verifySelfIDOnReconnect: Bool
    /// Timeout for an optional Self-ID probe during open or reconnect.
    public var selfIDProbeTimeout: Duration

    /// Default production hotplug policy: enabled, 500 ms → 5 s exponential backoff, unlimited retries.
    public static let `default` = TashTalkHotplugPolicy(
        enabled: true,
        initialRetryDelay: .milliseconds(500),
        maxRetryDelay: .seconds(5),
        maxRetries: nil,
        verifySelfIDOnReconnect: false,
        selfIDProbeTimeout: .milliseconds(250)
    )

    /// Disabled hotplug policy (surface serial disconnects immediately without retrying).
    public static let disabled = TashTalkHotplugPolicy(
        enabled: false,
        initialRetryDelay: .milliseconds(500),
        maxRetryDelay: .seconds(5),
        maxRetries: 0,
        verifySelfIDOnReconnect: false,
        selfIDProbeTimeout: .milliseconds(250)
    )

    /// Create a custom TashTalk hotplug recovery policy.
    public init(
        enabled: Bool = true,
        initialRetryDelay: Duration = .milliseconds(500),
        maxRetryDelay: Duration = .seconds(5),
        maxRetries: Int? = nil,
        verifySelfIDOnReconnect: Bool = false,
        selfIDProbeTimeout: Duration = .milliseconds(250)
    ) {
        self.enabled = enabled
        self.initialRetryDelay = initialRetryDelay
        self.maxRetryDelay = max(initialRetryDelay, maxRetryDelay)
        self.maxRetries = maxRetries
        self.verifySelfIDOnReconnect = verifySelfIDOnReconnect
        self.selfIDProbeTimeout = selfIDProbeTimeout
    }

    /// Compute the capped exponential backoff delay for 1-based reconnect `attempt`.
    public func retryDelay(forAttempt attempt: Int) -> Duration {
        let shift = min(max(0, attempt - 1), 6)
        let multiplier = Int64(1 << shift)
        let baseComps = initialRetryDelay.components
        let baseNanos = baseComps.seconds &* 1_000_000_000 &+ (baseComps.attoseconds / 1_000_000_000)
        let scaledNanos = baseNanos.multipliedReportingOverflow(by: multiplier).partialValue
        let candidate = Duration.nanoseconds(max(0, scaledNanos))
        return min(candidate, maxRetryDelay)
    }
}

// MARK: - TashTalk v2 Self-ID Auto-Discovery

/// Auto-discovers attached TashTalk USB serial bridges using the TashTalk v2 Self-ID probe
/// (`0x04` → `0x00 0xFB 'T' 'T' <major><minor><patch>`, `lampmerchant/tashtalk #2`).
///
/// Uses strictly non-blocking `SerialByteStream` I/O (`O_NONBLOCK` + `DispatchSourceRead` +
/// dedicated serial `DispatchQueue` on POSIX platforms) so Swift's cooperative thread pool is
/// never blocked even if an unrelated serial device is unresponsive.
public enum TashTalkDiscovery {
    /// Default per-port Self-ID response timeout (`250 ms`).
    public static let defaultProbeTimeout: Duration = .milliseconds(250)

    /// Probe a single ``SerialByteStream`` with the TashTalk v2 Self-ID command (`0x04`).
    ///
    /// Opens `stream`, optionally transmits the 1024-byte `0x00` NOP resync sequence
    /// (`documentation/protocol.md`), transmits `0x04` Self-ID Query (`tashtalk #2`), and
    /// awaits a valid `0x00 0xFB 'TT' <ver>` response until `timeout`. Always closes `stream`
    /// before returning (even on timeout or cancellation).
    ///
    /// - Parameters:
    ///   - stream: Serial stream to probe (physical `POSIXSerialPort` or `VirtualTashTalkPort`).
    ///   - sendReset: Whether to prepend the 1024-byte `0x00` NOP reset before `0x04` (default `true`).
    ///   - timeout: Maximum duration to wait for `0x00 0xFB 'TT' <ver>` (default `250 ms`).
    /// - Returns: Decoded ``TashTalkSelfID`` if the port responded as a TashTalk v2 bridge, else `nil`.
    public static func probe(
        stream: any SerialByteStream,
        sendReset: Bool = true,
        timeout: Duration = defaultProbeTimeout
    ) async -> TashTalkSelfID? {
        do {
            try await stream.open()
        } catch {
            return nil
        }

        let incoming = await stream.incomingBytes()
        do {
            if sendReset {
                try await stream.write(TashTalkFrameCodec.encodeResetSequence())
            }
            try await stream.write(TashTalkFrameCodec.encodeSelfIDQuery())
        } catch {
            await stream.close()
            return nil
        }

        // Race incoming UART decoding against the bounded probe timeout without blocking any thread.
        let found: TashTalkSelfID? = await withTaskGroup(of: TashTalkSelfID?.self) { group in
            group.addTask {
                var decoder = TashTalkFrameCodec.RXDecoder()
                for await chunk in incoming {
                    if Task.isCancelled { return nil }
                    for event in decoder.feed(chunk) {
                        if case .selfID(let id) = event {
                            return id
                        }
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        await stream.close()
        return found
    }

    /// Probe candidate USB serial ports concurrently and return every verified TashTalk v2 bridge.
    ///
    /// - Parameters:
    ///   - candidates: Candidate serial devices (defaults to `SerialPortDiscovery.availableDevices()`).
    ///   - timeout: Per-device Self-ID timeout (default `250 ms`).
    ///   - streamFactory: Optional custom stream factory for deterministic unit tests. When `nil`,
    ///     opens each candidate with `POSIXSerialPort(path:configuration:.tashTalk)` off WASI.
    /// - Returns: Verified ``TashTalkDiscoveredDevice`` entries sorted deterministically by path.
    public static func discoverDevices(
        candidates: [SerialPortDevice]? = nil,
        timeout: Duration = defaultProbeTimeout,
        streamFactory: (@Sendable (SerialPortDevice) -> (any SerialByteStream)?)? = nil
    ) async -> [TashTalkDiscoveredDevice] {
        let devices = candidates ?? SerialPortDiscovery.availableDevices()
        guard !devices.isEmpty else { return [] }

        return await withTaskGroup(of: TashTalkDiscoveredDevice?.self) { group in
            for device in devices {
                group.addTask {
                    let candidateStream: (any SerialByteStream)?
                    if let streamFactory {
                        candidateStream = streamFactory(device)
                    } else {
                        #if os(WASI)
                        candidateStream = nil
                        #else
                        candidateStream = POSIXSerialPort(path: device.path, configuration: .tashTalk)
                        #endif
                    }
                    guard let candidateStream else { return nil }
                    guard let selfID = await probe(stream: candidateStream, timeout: timeout) else {
                        return nil
                    }
                    return TashTalkDiscoveredDevice(device: device, selfID: selfID)
                }
            }

            var verified: [TashTalkDiscoveredDevice] = []
            for await item in group {
                if let item {
                    verified.append(item)
                }
            }
            verified.sort { $0.device.path < $1.device.path }
            return verified
        }
    }

    /// Convenience helper returning the first verified TashTalk v2 bridge (or `nil` if none responded).
    public static func autoDiscoverFirstDevice(
        candidates: [SerialPortDevice]? = nil,
        timeout: Duration = defaultProbeTimeout,
        streamFactory: (@Sendable (SerialPortDevice) -> (any SerialByteStream)?)? = nil
    ) async -> TashTalkDiscoveredDevice? {
        let found = await discoverDevices(
            candidates: candidates,
            timeout: timeout,
            streamFactory: streamFactory
        )
        return found.first
    }
}
