// UDPEthernetDevice.swift
// AppleTalkCore
//
// Rootless raw Ethernet L2 frame transport over localhost/IPv4 UDP datagrams.
// Interoperates natively with QEMU `-netdev dgram` (QEMU 9/10/11+) and
// AfterTalk's pure-Python rootless L2 learning switch (`scripts/vm-lab/l2_hub.py`)
// with zero elevated privileges, zero `/dev/bpf`, and zero `vmnet` on both
// macOS and Linux.
//
// Authoritative specifications:
// - IEEE 802.3 / IEEE 802.2 LLC/SNAP (14-byte Ethernet header + 8-byte SNAP
//   header, 60-byte minimum frame without 4-byte FCS).
// - Inside AppleTalk, Second Edition (1990), Chapter 2 ("AARP", pp. 2-3–2-16)
//   and Chapter 3 ("ELAP / EtherTalk Phase 2", pp. 3-3–3-12).
// - QEMU `-netdev dgram` raw L2 datagram backend (`net/dgram.c`): each UDP
//   datagram carries exactly one raw Ethernet frame starting with the 6-byte
//   destination MAC, 6-byte source MAC, and 2-byte length/EtherType (zero
//   encapsulation overhead).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
import Dispatch
import Logging
import Utilities
import NIOConcurrencyHelpers
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - UDPEthernetSpec (WASI-safe)

/// Parsed endpoint specification for a raw-Ethernet-over-UDP (`udp://`) EtherTalk link.
///
/// Each UDP datagram on the wire carries one raw IEEE 802.3 / Ethernet II frame
/// (minimum 14-byte MAC header, zero framing header) matching QEMU's `-netdev dgram`
/// backend and `scripts/vm-lab/l2_hub.py`.
///
/// Supported interface URI forms:
/// - `udp://<remoteHost>:<remotePort>` — bind an ephemeral local port and register
///   with a rootless L2 hub (e.g. `udp://127.0.0.1:15000`).
/// - `udp://<localHost>:<localPort>@<remotePort>` — bind an explicit local port and
///   send to `<localHost>:<remotePort>` (e.g. `udp://127.0.0.1:15001@15000`).
/// - `udp://<localHost>:<localPort>@<remoteHost>:<remotePort>` — explicit local and
///   remote IPv4/hostname endpoints (ideal for direct peer-to-peer or static hub links).
/// - Optional query parameters: `?mac=02:AF:7A:xx:xx:xx` and/or `?local=<port>`.
/// - `udp-eth://` is accepted as an alias for `udp://`.
public struct UDPEthernetSpec: Equatable, Hashable, Sendable {
    /// Primary URI prefix recognizing a UDP-encapsulated raw Ethernet interface.
    public static let interfacePrefix = "udp://"
    /// Alternate URI prefix alias for explicit EtherTalk-over-UDP specs.
    public static let aliasPrefix = "udp-eth://"

    /// 8-byte control magic sent to `l2_hub.py` on open to register dynamic/passive
    /// clients (such as `aft talk sniff`) before they transmit any Ethernet frames.
    ///
    /// Because valid IEEE 802.3 Ethernet frames are at least 14 bytes long
    /// (`6B dst + 6B src + 2B len/type`), raw Ethernet peers ignore 8-byte packets
    /// and `l2_hub.py` consumes them without forwarding to QEMU VMs.
    public static let registrationMagic = Data("AFTL2REG".utf8)

    /// 8-byte control magic sent to `l2_hub.py` on close for clean peer removal.
    public static let deregistrationMagic = Data("AFTL2BYE".utf8)

    /// Minimum length of a valid raw Ethernet II / IEEE 802.3 frame header (no FCS).
    public static let minimumEthernetFrameLength = 14

    /// Maximum raw Ethernet frame buffer size (1500 MTU + 14 hdr + 4 VLAN + safety margin).
    public static let maxReceiveBufferSize = 2048

    /// Remote hub or peer host (IPv4 literal or hostname such as `"127.0.0.1"`).
    public let remoteHost: String
    /// Remote hub or peer UDP port (`1...65535`).
    public let remotePort: UInt16
    /// Local bind host (`"127.0.0.1"` for loopback remotes, `"0.0.0.0"` otherwise).
    public let localHost: String
    /// Local bind UDP port (`0` requests an OS-assigned ephemeral port).
    public let localPort: UInt16
    /// Optional explicit 6-byte unicast Ethernet MAC address (`?mac=...`).
    public let explicitMac: [UInt8]?

    /// Creates a validated raw-Ethernet-over-UDP endpoint specification.
    ///
    /// - Parameters:
    ///   - remoteHost: Remote hub or peer host.
    ///   - remotePort: Remote hub or peer UDP port.
    ///   - localHost: Local bind address (defaults to `"127.0.0.1"` when `remoteHost`
    ///     is loopback, else `"0.0.0.0"`).
    ///   - localPort: Local bind UDP port (`0` for ephemeral).
    ///   - explicitMac: Optional 6-byte unicast MAC override.
    public init(
        remoteHost: String,
        remotePort: UInt16,
        localHost: String? = nil,
        localPort: UInt16 = 0,
        explicitMac: [UInt8]? = nil
    ) {
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        if let localHost, !localHost.isEmpty {
            self.localHost = localHost
        } else {
            self.localHost = Self.isLoopbackHost(remoteHost) ? "127.0.0.1" : "0.0.0.0"
        }
        self.localPort = localPort
        self.explicitMac = explicitMac
    }

    /// Returns `true` when `value` uses the `udp://` or `udp-eth://` scheme.
    public static func isUDPEthernetInterface(_ value: String) -> Bool {
        let lower = trimWhitespace(value).lowercased()
        return lower.hasPrefix(interfacePrefix) || lower.hasPrefix(aliasPrefix)
    }

    /// Parses a `udp://` or `udp-eth://` interface string, or a bare `<host>:<port>` /
    /// `<localHost>:<localPort>@<remoteHost>:<remotePort>` endpoint (when the transport
    /// kind is already known to be `.udpEthernet`, e.g., in GUI Settings or structured MCP
    /// router port configs).
    ///
    /// - Parameter raw: Full URI or bare endpoint specification string.
    /// - Returns: A parsed ``UDPEthernetSpec``, or `nil` if malformed.
    public static func resolve(_ raw: String) -> UDPEthernetSpec? {
        let trimmed = trimWhitespace(raw)
        guard !trimmed.isEmpty else { return nil }
        if isUDPEthernetInterface(trimmed) {
            return parse(trimmed)
        }
        return parse("\(interfacePrefix)\(trimmed)")
    }

    /// Parses a `udp://` or `udp-eth://` interface string into a ``UDPEthernetSpec``.
    ///
    /// Uses pure substring tokenization (no regular expressions) so parsing is
    /// deterministic and WASI-compatible.
    ///
    /// - Parameter raw: Interface specification string.
    /// - Returns: A parsed ``UDPEthernetSpec``, or `nil` if malformed.
    public static func parse(_ raw: String) -> UDPEthernetSpec? {
        let trimmed = trimWhitespace(raw)
        let lower = trimmed.lowercased()
        let bodyWithQuery: String
        if lower.hasPrefix(interfacePrefix) {
            bodyWithQuery = String(trimmed.dropFirst(interfacePrefix.count))
        } else if lower.hasPrefix(aliasPrefix) {
            bodyWithQuery = String(trimmed.dropFirst(aliasPrefix.count))
        } else {
            return nil
        }

        // Split optional `?key=value&...` query section from endpoint authority.
        let authority: String
        let queryString: String?
        if let qIdx = bodyWithQuery.firstIndex(of: "?") {
            authority = String(bodyWithQuery[..<qIdx])
            queryString = String(bodyWithQuery[bodyWithQuery.index(after: qIdx)...])
        } else {
            authority = bodyWithQuery
            queryString = nil
        }

        // Reject path components or whitespace inside the authority section.
        guard !authority.isEmpty,
              !authority.contains("/"),
              !authority.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            return nil
        }

        var queryLocalPort: UInt16?
        var queryMac: [UInt8]?
        if let queryString, !queryString.isEmpty {
            for pair in queryString.split(separator: "&", omittingEmptySubsequences: true) {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard kv.count == 2 else { return nil }
                let key = kv[0].lowercased()
                let value = String(kv[1])
                switch key {
                case "local":
                    guard let port = UInt16(value) else { return nil }
                    queryLocalPort = port
                case "mac":
                    guard let mac = parseUnicastMAC(value) else { return nil }
                    queryMac = mac
                default:
                    return nil
                }
            }
        }

        if let atIdx = authority.firstIndex(of: "@") {
            // Explicit local@remote form:
            //   <localHost>:<localPort>@<remotePort>
            //   <localHost>:<localPort>@<remoteHost>:<remotePort>
            let localPart = String(authority[..<atIdx])
            let remotePart = String(authority[authority.index(after: atIdx)...])
            guard !remotePart.contains("@") else { return nil }

            guard let (lHost, lPort) = parseHostPort(localPart, allowZeroPort: true) else {
                return nil
            }
            let rHost: String
            let rPort: UInt16
            if let portOnly = UInt16(remotePart), portOnly > 0 {
                // Shorthand `udp://127.0.0.1:15001@15000` reuses `lHost` for remote.
                rHost = lHost
                rPort = portOnly
            } else if let (parsedRHost, parsedRPort) = parseHostPort(remotePart, allowZeroPort: false) {
                rHost = parsedRHost
                rPort = parsedRPort
            } else {
                return nil
            }

            return UDPEthernetSpec(
                remoteHost: rHost,
                remotePort: rPort,
                localHost: lHost,
                localPort: queryLocalPort ?? lPort,
                explicitMac: queryMac
            )
        } else {
            // Hub client form: `<remoteHost>:<remotePort>` with ephemeral local port (or `?local=`).
            guard let (rHost, rPort) = parseHostPort(authority, allowZeroPort: false) else {
                return nil
            }
            return UDPEthernetSpec(
                remoteHost: rHost,
                remotePort: rPort,
                localHost: nil,
                localPort: queryLocalPort ?? 0,
                explicitMac: queryMac
            )
        }
    }

    /// Canonical `udp://` string representation suitable for logs, snapshots, and port IDs.
    public var canonicalString: String {
        if localPort == 0 {
            return "\(Self.interfacePrefix)\(remoteHost):\(remotePort)"
        }
        if localHost == remoteHost {
            return "\(Self.interfacePrefix)\(localHost):\(localPort)@\(remotePort)"
        }
        return "\(Self.interfacePrefix)\(localHost):\(localPort)@\(remoteHost):\(remotePort)"
    }

    /// Generates a deterministic, locally administered unicast IEEE 802.3 MAC address
    /// (`02:AF:7A:xx:yy:zz`) unique per bound local UDP port, process ID, and instance sequence.
    ///
    /// Per IEEE 802-2014 Section 8.2.2, bit 0 (`I/G`) is `0` (unicast) and bit 1 (`U/L`)
    /// is `1` (locally administered), giving first octet `0x02`. Bytes 1–2 carry AfterTalk's
    /// readable marker `AF:7A`, byte 3 mixes process ID and instance sequence, and bytes 4–5
    /// encode the OS-unique bound local UDP port so two concurrent processes on the same host
    /// can never collide on AARP or switch MAC tables.
    ///
    /// - Parameters:
    ///   - localPort: The actual bound local UDP port number.
    ///   - processID: The current OS process identifier (`getpid()`).
    ///   - sequence: Monotonic per-process instance sequence number.
    /// - Returns: A 6-byte unicast locally administered Ethernet MAC address.
    public static func makeLocallyAdministeredMAC(
        localPort: UInt16,
        processID: UInt32,
        sequence: UInt8 = 0
    ) -> [UInt8] {
        let pidMix = UInt8((processID ^ (processID >> 8) ^ (processID >> 16)) & 0xFF)
        let discriminator = pidMix ^ sequence
        return [
            0x02,
            0xAF,
            0x7A,
            discriminator,
            UInt8((localPort >> 8) & 0xFF),
            UInt8(localPort & 0xFF),
        ]
    }

    /// Computes a deterministic fallback locally administered MAC when queried by
    /// interface string alone (`PlatformFactory.macAddress(for:)`) without a live socket.
    ///
    /// Uses FNV-1a 32-bit hashing over `spec.canonicalString` mixed with `processID`
    /// unless `spec.explicitMac` was provided.
    ///
    /// - Parameters:
    ///   - spec: Parsed UDP Ethernet specification.
    ///   - processID: Current OS process ID.
    /// - Returns: A 6-byte unicast locally administered Ethernet MAC address.
    public static func fallbackMAC(for spec: UDPEthernetSpec, processID: UInt32) -> [UInt8] {
        if let explicit = spec.explicitMac {
            return explicit
        }
        // FNV-1a 32-bit hash over canonical endpoint string + PID bytes.
        var hash: UInt32 = 2_166_136_261
        for byte in spec.canonicalString.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        for shift in stride(from: 0, through: 24, by: 8) {
            hash ^= (processID >> shift) & 0xFF
            hash = hash &* 16_777_619
        }
        return [
            0x02,
            0xAF,
            0x7A,
            UInt8((hash >> 16) & 0xFF),
            UInt8((hash >> 8) & 0xFF),
            UInt8(hash & 0xFF),
        ]
    }

    // MARK: - Parsing Helpers

    private static func isLoopbackHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower == "127.0.0.1" || lower == "localhost"
    }

    private static func parseHostPort(_ raw: String, allowZeroPort: Bool) -> (String, UInt16)? {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let host = String(parts[0])
        guard !host.isEmpty, let port = UInt16(parts[1]) else { return nil }
        guard allowZeroPort || port > 0 else { return nil }
        return (host, port)
    }

    private static func parseUnicastMAC(_ raw: String) -> [UInt8]? {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        for part in parts {
            guard part.count == 2, let byte = UInt8(part, radix: 16) else { return nil }
            bytes.append(byte)
        }
        // Reject multicast/broadcast MACs (IEEE 802 I/G bit must be 0).
        guard (bytes[0] & 0x01) == 0 else { return nil }
        return bytes
    }

    private static func trimWhitespace(_ s: String) -> String {
        var slice = Substring(s)
        while let first = slice.first, first.isWhitespace || first.isNewline {
            slice = slice.dropFirst()
        }
        while let last = slice.last, last.isWhitespace || last.isNewline {
            slice = slice.dropLast()
        }
        return String(slice)
    }
}

// MARK: - UDPEthernetDevice (macOS & Linux POSIX UDP raw Ethernet I/O)

#if !os(WASI)

private let udpEthLogger = Logger(label: "com.codebutler.aftertalk.udpeth")

/// Errors thrown by ``UDPEthernetDevice`` when opening or transmitting raw Ethernet
/// frames over a UDP socket.
public enum UDPEthernetError: Error, LocalizedError, Sendable {
    /// The `udp://` interface specification string could not be parsed.
    case invalidSpec(String)
    /// Hostname or IPv4 address resolution failed.
    case addressResolutionFailed(String)
    /// A POSIX socket syscall failed with the reported `errno`.
    case socketFailed(operation: String, errno: Int32)
    /// The UDP Ethernet device is already closed.
    case notOpen

    public var errorDescription: String? {
        switch self {
        case .invalidSpec(let spec):
            return "Invalid UDP Ethernet interface specification '\(spec)'. Expected udp://<host>:<port> or udp://<localHost>:<localPort>@<remoteHost>:<remotePort>."
        case .addressResolutionFailed(let host):
            return "Failed to resolve UDP Ethernet IPv4 address '\(host)'."
        case .socketFailed(let operation, let code):
            let msg = unsafe String(cString: strerror(code))
            return "UDP Ethernet \(operation) failed (errno \(code): \(msg))."
        case .notOpen:
            return "UDP Ethernet device is closed."
        }
    }
}

/// Raw Ethernet L2 frame device carried over unprivileged IPv4 UDP datagrams.
///
/// Conforms to ``RawEthernetIO`` (the same protocol implemented by ``BPFDevice`` on macOS
/// and ``AFPacketDevice`` on Linux), so every AfterTalk subsystem (`LocalAppleTalkService`,
/// `EtherTalkRouterPort`, `AppleTalkIOAdapter`, `RawFrameSource`, `AFPServer`, `PAPProtocol`,
/// `PPCToolbox`, `MacIPGateway`, `TimeServer`, `AppleNetworkAssistant`, `aft talk ...`) works
/// transparently over `--interface udp://127.0.0.1:<hubPort>` with zero `sudo`, zero
/// `/dev/bpf`, and zero `vmnet`.
///
/// Wire compatibility:
/// - Sends and receives raw IEEE 802.3 / Ethernet II frames (14-byte header + payload, no FCS)
///   directly as UDP payloads, matching QEMU `-netdev dgram` (`net/dgram.c`) and
///   `scripts/vm-lab/l2_hub.py`.
/// - On open, transmits an 8-byte ``UDPEthernetSpec/registrationMagic`` (`AFTL2REG`) datagram
///   to the hub so passive listeners (such as `aft talk sniff`) immediately receive frames;
///   on close, transmits ``UDPEthernetSpec/deregistrationMagic`` (`AFTL2BYE`).
/// - Applies the same EtherTalk Phase 2 LLC/SNAP and Ethernet II AppleTalk/AARP receive
///   filter as `BPFDevice` / `AFPacketDevice` when `enableSNAPFilter == true`.
/// - Implements event-driven ``waitForFrames(until:)`` via a lazy `DispatchSourceRead`
///   (kqueue on macOS, epoll on Linux) so `LocalAppleTalkService` parks with zero CPU spin
///   while remaining completely compatible with `RawFrameSource` (which monitors
///   ``fileDescriptor`` directly and never calls ``waitForFrames(until:)``).
public final class UDPEthernetDevice: RawEthernetIO, @unchecked Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Bool, any Error>
        let timer: Task<Void, Never>?
    }

    private static let nextInstanceSequence = NIOLockedValueBox<UInt8>(0)

    private static func allocateSequence() -> UInt8 {
        nextInstanceSequence.withLockedValue { value in
            let current = value
            value &+= 1
            return current
        }
    }

    /// Parsed UDP endpoint specification for this virtual NIC.
    public let spec: UDPEthernetSpec
    /// Actual OS-bound local UDP port (resolved via `getsockname` when `spec.localPort == 0`).
    public let boundLocalPort: UInt16
    /// Locally administered 6-byte Ethernet MAC address owned by this device instance.
    public let hardwareAddress: [UInt8]
    /// Whether incoming frames are filtered to AppleTalk DDP (`0x809B`) and AARP (`0x80F3`).
    public let enableSNAPFilter: Bool

    private let lock = NIOLock()
    private let remoteAddr: sockaddr_in
    private var fd: Int32 = -1
    private var closed = false
    private var waitQueue: DispatchQueue?
    private var waitSource: (any DispatchSourceRead)?
    private var keepaliveTimer: (any DispatchSourceTimer)?
    private var isWaitSourceSuspended = false
    private var waiters: [UInt64: Waiter] = [:]
    private var cancelledBeforePark: Set<UInt64> = []
    private var nextWaiterID: UInt64 = 0
    private let maxFramesPerRead = 64

    // MARK: - RawEthernetIO

    /// The underlying non-blocking IPv4 UDP socket descriptor for kqueue/epoll monitoring.
    public var fileDescriptor: Int32 {
        lock.withLock { fd }
    }

    /// Device-owned 6-byte Ethernet MAC address (`02:AF:7A:...`).
    public var hardwareAddressBytes: [UInt8]? {
        hardwareAddress
    }

    /// Opens a raw-Ethernet-over-UDP device from a `udp://` interface string off Swift's
    /// cooperative thread pool so hostname DNS lookups (`getaddrinfo(3)`) never block
    /// cooperative worker threads.
    public static func openAsync(
        interfaceName: String,
        enableSNAPFilter: Bool = true
    ) async throws -> UDPEthernetDevice {
        guard let parsed = UDPEthernetSpec.parse(interfaceName) else {
            throw UDPEthernetError.invalidSpec(interfaceName)
        }
        return try await openAsync(spec: parsed, enableSNAPFilter: enableSNAPFilter)
    }

    /// Opens and binds a non-blocking IPv4 UDP socket for exchanging raw Ethernet L2 frames,
    /// running any hostname DNS resolution off Swift's cooperative thread pool.
    public static func openAsync(
        spec: UDPEthernetSpec,
        enableSNAPFilter: Bool = true
    ) async throws -> UDPEthernetDevice {
        let (remoteAddr, localBindAddr): (sockaddr_in, sockaddr_in) = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let remote = try Self.resolveIPv4Address(host: spec.remoteHost, port: spec.remotePort)
                    let local = try Self.resolveIPv4Address(host: spec.localHost, port: spec.localPort)
                    continuation.resume(returning: (remote, local))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        return try UDPEthernetDevice(
            spec: spec,
            remoteAddr: remoteAddr,
            localBindAddr: localBindAddr,
            enableSNAPFilter: enableSNAPFilter
        )
    }

    /// Opens a raw-Ethernet-over-UDP device from a `udp://` interface string.
    ///
    /// - Parameters:
    ///   - interfaceName: A `udp://...` or `udp-eth://...` specification string.
    ///   - enableSNAPFilter: When `true` (default), drops non-AppleTalk/AARP Ethernet frames.
    public convenience init(interfaceName: String, enableSNAPFilter: Bool = true) throws {
        guard let parsed = UDPEthernetSpec.parse(interfaceName) else {
            throw UDPEthernetError.invalidSpec(interfaceName)
        }
        try self.init(spec: parsed, enableSNAPFilter: enableSNAPFilter)
    }

    /// Opens and binds a non-blocking IPv4 UDP socket for exchanging raw Ethernet L2 frames.
    ///
    /// - Parameters:
    ///   - spec: Parsed ``UDPEthernetSpec`` describing local bind and remote peer/hub endpoints.
    ///   - enableSNAPFilter: When `true` (default), only AppleTalk/AARP frames are returned.
    public convenience init(spec: UDPEthernetSpec, enableSNAPFilter: Bool = true) throws {
        let remoteAddr = try Self.resolveIPv4Address(host: spec.remoteHost, port: spec.remotePort)
        let localBindAddr = try Self.resolveIPv4Address(host: spec.localHost, port: spec.localPort)
        try self.init(
            spec: spec,
            remoteAddr: remoteAddr,
            localBindAddr: localBindAddr,
            enableSNAPFilter: enableSNAPFilter
        )
    }

    private init(
        spec: UDPEthernetSpec,
        remoteAddr: sockaddr_in,
        localBindAddr: sockaddr_in,
        enableSNAPFilter: Bool
    ) throws {
        self.spec = spec
        self.enableSNAPFilter = enableSNAPFilter
        self.remoteAddr = remoteAddr

        #if canImport(Darwin)
        let sockFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #elseif canImport(Glibc)
        let sockFD = Glibc.socket(AF_INET, Int32(SOCK_DGRAM.rawValue), Int32(IPPROTO_UDP))
        #endif
        guard sockFD >= 0 else {
            throw UDPEthernetError.socketFailed(operation: "socket", errno: errno)
        }

        do {
            // Allow rapid re-binding only when reusing an explicit fixed local port;
            // leave SO_REUSEADDR off for OS-assigned ephemeral ports (localPort == 0)
            // so concurrent processes/tests never collide on ephemeral UDP bindings.
            if spec.localPort != 0 {
                var reuse: Int32 = 1
                _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            }

            // Best-effort larger socket buffers so AFP/ATP bursts never drop in kernel queues.
            var bufSize: Int32 = 262_144
            _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
            _ = unsafe setsockopt(sockFD, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

            var bindAddr = localBindAddr
            let bindResult = unsafe withSockAddr(&bindAddr) { sa in
                unsafe bind(sockFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
            guard bindResult == 0 else {
                throw UDPEthernetError.socketFailed(operation: "bind", errno: errno)
            }

            // Query actual assigned local port via getsockname (essential when localPort == 0).
            var boundAddr = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = unsafe withMutableSockAddr(&boundAddr) { sa in
                unsafe getsockname(sockFD, sa, &boundLen)
            }
            guard nameResult == 0 else {
                throw UDPEthernetError.socketFailed(operation: "getsockname", errno: errno)
            }
            let assignedPort = UInt16(bigEndian: boundAddr.sin_port)

            // Configure O_NONBLOCK so readFrames() returns immediately on EAGAIN/EWOULDBLOCK.
            let flags = fcntl(sockFD, F_GETFL, 0)
            guard flags >= 0 else {
                throw UDPEthernetError.socketFailed(operation: "F_GETFL", errno: errno)
            }
            guard fcntl(sockFD, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                throw UDPEthernetError.socketFailed(operation: "F_SETFL", errno: errno)
            }

            self.fd = sockFD
            self.boundLocalPort = assignedPort
            let pid = UInt32(bitPattern: getpid())
            self.hardwareAddress = spec.explicitMac
                ?? UDPEthernetSpec.makeLocallyAdministeredMAC(
                    localPort: assignedPort,
                    processID: pid,
                    sequence: Self.allocateSequence()
                )

            // Announce our bound port to l2_hub.py immediately so passive listeners receive frames,
            // and refresh AFTL2REG every 60s so idle daemons (TimeLord, MacIP, PAP, sniffers)
            // never age out of l2_hub.py's 300s dynamic peer TTL.
            sendControlDatagram(UDPEthernetSpec.registrationMagic, on: sockFD)
            startKeepaliveTimerLocked()

            let macString = self.hardwareAddress.map { $0.hex(2) }.joined(separator: ":")
            udpEthLogger.debug("Opened UDP Ethernet device local=\(spec.localHost):\(assignedPort) remote=\(spec.remoteHost):\(spec.remotePort) mac=\(macString)")
        } catch {
            Self.closeDescriptor(sockFD)
            throw error
        }
    }

    deinit {
        close()
    }

    /// Reads all currently queued Ethernet L2 frames (non-blocking, bounded to 64 per call).
    ///
    /// Datagrams from anyone but the configured remote are discarded: the socket may be bound to all
    /// interfaces, and a frame is trusted like one from the local cable.
    /// Control packets shorter than 14 bytes (such as `AFTL2REG`/`AFTL2BYE`) are discarded.
    /// When `enableSNAPFilter` is enabled, frames that do not carry EtherTalk DDP (`0x809B`)
    /// or AARP (`0x80F3`) over IEEE 802.3 LLC/SNAP or Ethernet II are filtered out.
    public func readFrames() throws -> [Data] {
        let currentFD = lock.withLock { fd }
        guard currentFD >= 0 else { throw UDPEthernetError.notOpen }

        var frames: [Data] = []
        var buffer = [UInt8](repeating: 0, count: UDPEthernetSpec.maxReceiveBufferSize)

        for _ in 0..<maxFramesPerRead {
            var bytesRead = -1
            var sender = sockaddr_in()
            while true {
                bytesRead = unsafe withMutableByteBuffer(&buffer) { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
                    return unsafe withMutablePointerCompat(to: &sender) { senderPtr in
                        unsafe senderPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            unsafe recvfrom(currentFD, base, rawBuf.count, 0, sa, &senderLength)
                        }
                    }
                }
                if bytesRead < 0 && errno == EINTR { continue }
                break
            }
            if bytesRead < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK {
                    break
                }
                if !frames.isEmpty {
                    break
                }
                throw UDPEthernetError.socketFailed(operation: "recvfrom", errno: err)
            }
            guard isFromRemote(sender) else { continue }
            // Ignore zero-length datagrams and hub control datagrams (< 14-byte Ethernet header).
            if bytesRead < UDPEthernetSpec.minimumEthernetFrameLength {
                continue
            }

            let frame = Data(buffer.prefix(bytesRead))
            if enableSNAPFilter && EtherTalkFramer.parse(frame) == nil {
                continue
            }
            frames.append(frame)
        }

        return frames
    }

    /// Whether `sender` is the configured hub or peer.
    ///
    /// Peers of a multicast or broadcast remote answer from their own addresses, and a remote of
    /// `0.0.0.0` reaches whatever local address the system picks, so those match on less.
    private func isFromRemote(_ sender: sockaddr_in) -> Bool {
        let remote = UInt32(bigEndian: remoteAddr.sin_addr.s_addr)
        if remote >> 28 == 0xE || remote == 0xFFFF_FFFF { return true }
        guard sender.sin_port == remoteAddr.sin_port else { return false }
        return remote == 0 || sender.sin_addr.s_addr == remoteAddr.sin_addr.s_addr
    }

    /// Transmits one raw Ethernet L2 frame to the configured hub or remote peer.
    ///
    /// Frames shorter than the 14-byte Ethernet header are ignored; valid EtherTalk Phase 2
    /// frames produced by ``EtherTalkFramer`` are already padded to 60 bytes.
    public func writeFrame(_ frame: Data) throws {
        guard !frame.isEmpty else { return }
        guard frame.count >= UDPEthernetSpec.minimumEthernetFrameLength else { return }
        let currentFD = lock.withLock { fd }
        guard currentFD >= 0 else { throw UDPEthernetError.notOpen }

        var target = remoteAddr
        while true {
            let sent = unsafe frame.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return unsafe withSockAddr(&target) { sa in
                    unsafe sendto(currentFD, base, frame.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if sent >= 0 { return }
            let err = errno
            if err == EINTR { continue }
            // EAGAIN / ENOBUFS on a momentarily full loopback socket is transient on Ethernet;
            // surface all hard errors cleanly.
            if err != EAGAIN && err != EWOULDBLOCK && err != ENOBUFS {
                throw UDPEthernetError.socketFailed(operation: "sendto", errno: err)
            }
            return
        }
    }

    /// Suspends the caller until at least one UDP datagram is readable on the socket,
    /// `deadline` expires, or the task is cancelled.
    ///
    /// Uses a lazily installed, auto-suspending `DispatchSourceRead` (kqueue/epoll) so
    /// idle `LocalAppleTalkService` readers consume zero CPU while keeping full compatibility
    /// with ``RawFrameSource`` (which never invokes this method).
    public func waitForFrames(until deadline: ContinuousClock.Instant?) async throws -> Bool {
        let id: UInt64 = lock.withLock {
            nextWaiterID += 1
            return nextWaiterID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
                let outcome: UDPFrameWaitOutcome = lock.withLock {
                    if closed || fd < 0 { return .closed }
                    if cancelledBeforePark.remove(id) != nil { return .cancelled }
                    if Self.isDescriptorReadableNow(fd) { return .ready }
                    if let deadline, deadline <= .now { return .ready }

                    let timer = deadline.map { deadline in
                        Task { [weak self] in
                            guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
                            self?.wake(id, with: .success(true))
                        }
                    }
                    waiters[id] = Waiter(continuation: continuation, timer: timer)
                    ensureWaitSourceResumedLocked()
                    return .parked
                }
                switch outcome {
                case .parked:
                    break
                case .ready:
                    continuation.resume(returning: true)
                case .closed:
                    continuation.resume(throwing: AppleTalkIOError.deviceClosed)
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            wake(id, with: .failure(CancellationError()), rememberIfUnparked: true)
        }
    }

    /// Deregisters from the L2 hub, wakes any waiting readers, and releases the UDP socket.
    public func close() {
        let (fdToClose, sourceToCancel, keepaliveToCancel, wasSuspended, pendingWaiters): (Int32, (any DispatchSourceRead)?, (any DispatchSourceTimer)?, Bool, [Waiter]) = lock.withLock {
            guard !closed else { return (-1, nil, nil, false, []) }
            closed = true
            let currentFD = fd
            fd = -1
            let currentSource = waitSource
            waitSource = nil
            let currentTimer = keepaliveTimer
            keepaliveTimer = nil
            let suspended = isWaitSourceSuspended
            isWaitSourceSuspended = false
            let drained = Array(waiters.values)
            waiters.removeAll()
            cancelledBeforePark.removeAll()
            return (currentFD, currentSource, currentTimer, suspended, drained)
        }

        keepaliveToCancel?.cancel()

        if fdToClose >= 0 {
            sendControlDatagram(UDPEthernetSpec.deregistrationMagic, on: fdToClose)
        }

        for waiter in pendingWaiters {
            waiter.timer?.cancel()
            waiter.continuation.resume(throwing: AppleTalkIOError.deviceClosed)
        }

        if let sourceToCancel {
            // A suspended DispatchSource must be resumed before cancellation so GCD
            // invokes its cancel handler and closes `fdToClose` strictly after unregistration.
            if wasSuspended {
                sourceToCancel.resume()
            }
            sourceToCancel.cancel()
        } else if fdToClose >= 0 {
            Self.closeDescriptor(fdToClose)
        }
    }

    // MARK: - Private Wait Source & Socket Helpers

    private func ensureWaitSourceResumedLocked() {
        guard !closed, fd >= 0 else { return }
        if let existing = waitSource {
            if isWaitSourceSuspended {
                isWaitSourceSuspended = false
                existing.resume()
            }
            return
        }

        let queue = DispatchQueue(label: "com.codebutler.aftertalk.udpeth.wait.\(boundLocalPort)", qos: .userInteractive)
        self.waitQueue = queue
        let capturedFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: capturedFD, queue: queue)
        source.setEventHandler { [weak self] in
            self?.handleSocketReadable()
        }
        source.setCancelHandler {
            Self.closeDescriptor(capturedFD)
        }
        self.waitSource = source
        self.isWaitSourceSuspended = false
        source.resume()
    }

    private func handleSocketReadable() {
        let woken: [Waiter] = lock.withLock {
            let list = Array(waiters.values)
            waiters.removeAll()
            if !closed, let source = waitSource, !isWaitSourceSuspended {
                isWaitSourceSuspended = true
                source.suspend()
            }
            return list
        }
        for waiter in woken {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    private func wake(_ id: UInt64, with result: Result<Bool, any Error>, rememberIfUnparked: Bool = false) {
        let waiter: Waiter? = lock.withLock {
            if let existing = waiters.removeValue(forKey: id) {
                if waiters.isEmpty, !closed, let source = waitSource, !isWaitSourceSuspended {
                    isWaitSourceSuspended = true
                    source.suspend()
                }
                return existing
            }
            if rememberIfUnparked {
                cancelledBeforePark.insert(id)
            }
            return nil
        }
        guard let waiter else { return }
        waiter.timer?.cancel()
        waiter.continuation.resume(with: result)
    }

    private func startKeepaliveTimerLocked() {
        let queue = DispatchQueue(label: "com.codebutler.aftertalk.udpeth.keepalive")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(60), repeating: .seconds(60), leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Hold `lock` across the non-blocking 8-byte control sendto so `close()` cannot
            // close and allow FD reuse while a keepalive sendto is still executing.
            self.lock.withLock {
                guard !self.closed, self.fd >= 0 else { return }
                self.sendControlDatagram(UDPEthernetSpec.registrationMagic, on: self.fd)
            }
        }
        keepaliveTimer = timer
        timer.resume()
    }

    private func sendControlDatagram(_ data: Data, on sockFD: Int32) {
        var target = remoteAddr
        _ = unsafe data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return -1 }
            return unsafe withSockAddr(&target) { sa in
                unsafe sendto(sockFD, base, data.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    private static func isDescriptorReadableNow(_ sockFD: Int32) -> Bool {
        var pfd = pollfd(fd: sockFD, events: Int16(POLLIN), revents: 0)
        let ready = unsafe poll(&pfd, 1, 0)
        return ready > 0 && (pfd.revents & Int16(POLLIN | POLLERR | POLLHUP)) != 0
    }

    private static func closeDescriptor(_ sockFD: Int32) {
        guard sockFD >= 0 else { return }
        #if canImport(Darwin)
        _ = Darwin.close(sockFD)
        #elseif canImport(Glibc)
        _ = Glibc.close(sockFD)
        #endif
    }

    /// Resolves an IPv4 literal or hostname into a `sockaddr_in` structure.
    private static func resolveIPv4Address(host: String, port: UInt16) throws -> sockaddr_in {
        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian

        // Fast path: direct IPv4 dotted-quad literal or "localhost" without touching DNS (`getaddrinfo`).
        if host.lowercased() == "localhost" {
            addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
            return addr
        }
        if (unsafe withCStringCompat(host) { unsafe inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 {
            return addr
        }

        // Fallback: POSIX getaddrinfo for hostnames such as "localhost".
        var hints = unsafe addrinfo()
        unsafe hints.ai_family = AF_INET
        #if canImport(Darwin)
        unsafe hints.ai_socktype = SOCK_DGRAM
        #elseif canImport(Glibc)
        unsafe hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
        #endif

        var result: UnsafeMutablePointer<addrinfo>?
        let status = unsafe withCStringCompat(host) { cHost in
            unsafe getaddrinfo(cHost, nil, &hints, &result)
        }
        guard status == 0, let first = unsafe result else {
            throw UDPEthernetError.addressResolutionFailed(host)
        }
        defer { unsafe freeaddrinfo(result) }

        guard let aiAddr = unsafe first.pointee.ai_addr else {
            throw UDPEthernetError.addressResolutionFailed(host)
        }
        let resolved = unsafe aiAddr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { unsafe $0.pointee }
        addr.sin_addr = resolved.sin_addr
        return addr
    }
}

/// File-scope outcome enum for `UDPEthernetDevice.waitForFrames(until:)` to avoid
/// Swift 6.2 local-enum IRGen issues inside continuation closures.
private enum UDPFrameWaitOutcome {
    case parked
    case ready
    case closed
    case cancelled
}

#endif // !os(WASI)
