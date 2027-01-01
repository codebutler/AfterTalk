// UDPEthernetRouterPort.swift
// AppleTalkRouter
//
// Zero-root EtherTalk Phase 2 router port carried over IPv4 UDP raw Ethernet
// L2 datagrams (`UDPEthernetDevice`), interoperable with QEMU `-netdev dgram`
// (and `scripts/vm-lab/l2_hub.py`) for bridging Classic Mac VMs directly to
// P2P, EtherTalk, LocalTalk over UDP (LToUDP), TashTalk, ARAP, and AURP.
//
// Authoritative specifications:
// - Inside AppleTalk, Second Edition (1990):
//   - Chapter 2: AppleTalk Address Resolution Protocol (AARP, pp. 2-3–2-16)
//   - Chapter 3: EtherTalk Link Access Protocol (ELAP / IEEE 802.3 + 802.2 LLC/SNAP
//     `08-00-07 / 0x809B` DDP and `00-00-00 / 0x80F3` AARP, pp. 3-3–3-12)
//   - Chapter 4: Datagram Delivery Protocol (DDP long headers & hop limits, pp. 4-6–4-16)
//   - Chapter 5: Routing Table Maintenance Protocol (RTMP seed/non-seed/soft-seed, pp. 5-8–5-26)
//   - Chapter 8: Zone Information Protocol (ZIP GetNetInfo & zone multicast hashing
//     `09:00:07:00:00:xx`, pp. 8-4–8-22)
// - QEMU `-netdev dgram` raw L2 datagram backend (`net/dgram.c`): one raw IEEE 802.3
//   Ethernet frame per UDP datagram starting at the 6-byte destination MAC (no FCS).

import Logging
public import AppleTalkCore

private let udpEthPortLogger = Logger(label: "com.codebutler.aftertalk.router.port.udpeth")

/// Zero-root EtherTalk Phase 2 router port over IPv4 UDP raw Ethernet L2 frames.
///
/// Wraps ``UDPEthernetDevice`` (or an injected ``RawFrameDevice`` for deterministic
/// tests and WASI builds) and delegates all IEEE 802.3 / 802.2 LLC/SNAP framing
/// (`08-00-07 / 0x809B` DDP, `00-00-00 / 0x80F3` AARP), Phase 2 AARP address
/// acquisition and defense, Address Mapping Table gleaning, ZIP zone multicast
/// hashing (`09:00:07:00:00:xx`), and optional EtherTalk Phase 1 Ethernet II
/// transition framing (`0x809B` / `0x80F3`) directly to ``EtherTalkRouterPort`` so
/// Ethernet wire semantics are never duplicated.
///
/// Because every UDP datagram carries an unmodified IEEE 802.3 frame matching QEMU's
/// `-netdev dgram` (`net/dgram.c`) and `scripts/vm-lab/l2_hub.py`, Classic Mac VMs
/// running System 7, Mac OS 8, or Mac OS 9 in QEMU can route seamlessly across
/// `AppleTalkRouter` to P2P Trusted Peers, physical EtherTalk, LToUDP, TashTalk USB
/// LocalTalk, ARAP dial-in, and AURP tunnels with zero `sudo`, zero `/dev/bpf`, and
/// zero `vmnet`.
///
/// References:
/// - *Inside AppleTalk, Second Edition*, Ch. 2 (AARP, pp. 2-3–2-16)
/// - *Inside AppleTalk, Second Edition*, Ch. 3 (ELAP Phase 2, pp. 3-3–3-12)
/// - *Inside AppleTalk, Second Edition*, Ch. 4 (DDP, pp. 4-6–4-16)
/// - *Inside AppleTalk, Second Edition*, Ch. 5 (RTMP, pp. 5-8–5-26)
/// - *Inside AppleTalk, Second Edition*, Ch. 8 (ZIP & Zone Multicast, pp. 8-4–8-22)
public actor UDPEthernetRouterPort: RouterPort {
    /// Stable router port identifier (typically the canonical `udp://...` endpoint string).
    public nonisolated let id: String
    /// Port configuration (`.udpEthernet` kind, endpoint URI, seed mode, cable range, zones).
    public nonisolated let config: RouterPortConfig
    /// Always `true`: UDP Ethernet carries standard Phase 2 extended EtherTalk networks
    /// (*Inside AppleTalk, Second Edition*, Ch. 3 pp. 3-3–3-12; Ch. 4 p. 4-6).
    public nonisolated var isExtended: Bool { true }
    /// Always `true`: IEEE 802.3 multicast addresses (`09:00:07:FF:FF:FF` broadcast and
    /// `09:00:07:00:00:xx` zone multicast per *Inside AppleTalk*, Ch. 8 pp. 8-20–8-22)
    /// are carried verbatim inside the L2 frame over UDP.
    public nonisolated var supportsMulticast: Bool { true }
    /// `true` when EtherTalk Phase 1 Ethernet II (`0x809B` DDP / `0x80F3` AARP) transition
    /// routing is enabled alongside Phase 2 802.3 LLC/SNAP on this UDP Ethernet port.
    public nonisolated let phase1TransitionEnabled: Bool

    private let injectedDevice: (any RawFrameDevice)?
    private let injectedMac: [UInt8]?
    private let probeCount: Int
    private let probeInterval: Duration
    private let aarpTimeout: Duration

    /// Inner ``EtherTalkRouterPort`` providing shared IEEE 802.3 LLC/SNAP, AARP,
    /// Phase 1 transition, and kqueue/epoll `RawFrameSource` frame dispatch.
    private var innerPort: EtherTalkRouterPort?
    private var activeHardwareAddress: [UInt8]?
    #if !os(WASI)
    private var activeBoundLocalPort: UInt16?
    #endif
    private var isOpen = false

    /// Creates a UDP Ethernet router port.
    ///
    /// - Parameters:
    ///   - config: Router port configuration (`.udpEthernet` with `udp://...`, `udp-eth://...`,
    ///     or bare `<host>:<port>` endpoint in `config.interface`).
    ///   - device: Optional injected ``RawFrameDevice`` (e.g., ``QueuedFrameDevice`` for
    ///     deterministic in-process tests or WASI, or a pre-opened ``UDPEthernetDevice``).
    ///     When `nil`, ``open(onPacket:onExteriorEvent:exportRoutesAndZones:)`` opens a live
    ///     ``UDPEthernetDevice`` off Swift's cooperative thread pool.
    ///   - mac: Optional explicit 6-byte unicast Ethernet MAC address override. When `nil`,
    ///     uses `device.hardwareAddressBytes` if available, else derives a locally administered
    ///     unicast MAC (`02:AF:7A:...`) via ``UDPEthernetSpec``.
    ///   - phase1TransitionEnabled: Override for EtherTalk Phase 1 Ethernet II transition routing
    ///     (defaults to `config.phase1TransitionEnabled`).
    ///   - probeCount: Number of AARP probes transmitted during node address acquisition
    ///     (*Inside AppleTalk*, Ch. 2 p. 2-12; default 5 for quick local virtual-switch bring-up).
    ///   - probeInterval: Delay between consecutive AARP probes.
    ///   - aarpTimeout: Timeout waiting for an AARP Response when resolving a unicast destination MAC.
    public init(
        config: RouterPortConfig,
        device: (any RawFrameDevice)? = nil,
        mac: [UInt8]? = nil,
        phase1TransitionEnabled: Bool? = nil,
        probeCount: Int = 5,
        probeInterval: Duration = .milliseconds(15),
        aarpTimeout: Duration = .milliseconds(150)
    ) {
        self.id = config.id
        self.config = config
        self.phase1TransitionEnabled = phase1TransitionEnabled ?? config.phase1TransitionEnabled
        self.injectedDevice = device
        self.injectedMac = mac
        self.probeCount = max(1, probeCount)
        self.probeInterval = probeInterval
        self.aarpTimeout = aarpTimeout
    }

    /// Opens the UDP Ethernet port, performs Phase 2 AARP address acquisition
    /// (*Inside AppleTalk*, Ch. 2 pp. 2-11–2-14), announces the acquired address with a
    /// gratuitous AARP Response, and begins delivering parsed DDP datagrams to `onPacket`.
    ///
    /// For live sockets (when no `device` was injected), DNS/endpoint resolution runs off
    /// Swift's cooperative thread pool via ``UDPEthernetDevice/openAsync(spec:enableSNAPFilter:)``,
    /// and the resulting non-blocking UDP socket is monitored via kqueue/epoll (`RawFrameSource`).
    private var isOpening = false
    private var openGeneration: UInt64 = 0

    public func open(
        onPacket: @escaping @Sendable (IncomingRouterPacket) -> Void,
        onExteriorEvent: @escaping @Sendable (ExteriorPortRoutingEvent) async -> Void,
        exportRoutesAndZones: @escaping @Sendable () async -> (routes: [AURPRouteTuple], zones: [UInt16: [String]])
    ) async throws -> AppleTalkAddress {
        if isOpen, let innerPort {
            return await innerPort.currentAddress()
        }
        guard !isOpening else {
            throw AppleTalkIOError.deviceNotOpen
        }
        isOpening = true
        openGeneration &+= 1
        let gen = openGeneration
        defer {
            if openGeneration == gen {
                isOpening = false
            }
        }

        let dev: any RawFrameDevice
        let macBytes: [UInt8]

        if let injectedDevice {
            dev = injectedDevice
            #if !os(WASI)
            if let udpDev = injectedDevice as? UDPEthernetDevice {
                self.activeBoundLocalPort = udpDev.boundLocalPort
                macBytes = injectedMac ?? udpDev.hardwareAddress
            } else {
                macBytes = injectedMac ?? Self.deriveFallbackMAC(for: config.interface)
            }
            #else
            macBytes = injectedMac ?? Self.deriveFallbackMAC(for: config.interface)
            #endif
        } else {
            #if os(WASI)
            // POSIX UDP sockets are unavailable under WASI; callers must inject a RawFrameDevice.
            throw AppleTalkIOError.rawDevicesUnavailable
            #else
            guard let parsedSpec = UDPEthernetSpec.resolve(config.interface) else {
                throw UDPEthernetError.invalidSpec(config.interface)
            }
            // Open and bind non-blocking IPv4 UDP socket off Swift's cooperative pool
            // (with SNAP filter enabled for 802.3 LLC/SNAP DDP 0x809B & AARP 0x80F3,
            // plus Ethernet II 0x809B/0x80F3 for Phase 1 transition routing).
            let udpDev = try await UDPEthernetDevice.openAsync(
                spec: parsedSpec,
                enableSNAPFilter: true
            )
            guard openGeneration == gen else {
                udpDev.close()
                throw CancellationError()
            }
            dev = udpDev
            macBytes = injectedMac ?? udpDev.hardwareAddress
            self.activeBoundLocalPort = udpDev.boundLocalPort
            #endif
        }

        // Compose EtherTalkRouterPort to share 100% of IEEE 802.3 LLC/SNAP framing,
        // Phase 2 AARP probe/defense/AMT gleaning, ZIP zone multicast addressing,
        // optional Phase 1 Ethernet II transition framing, and RawFrameSource kqueue/epoll I/O.
        let inner = EtherTalkRouterPort(
            config: config,
            device: dev,
            mac: macBytes,
            phase1TransitionEnabled: phase1TransitionEnabled,
            probeCount: probeCount,
            probeInterval: probeInterval,
            aarpTimeout: aarpTimeout
        )

        do {
            let acquired = try await inner.open(
                onPacket: onPacket,
                onExteriorEvent: onExteriorEvent,
                exportRoutesAndZones: exportRoutesAndZones
            )
            guard openGeneration == gen else {
                await inner.close()
                throw CancellationError()
            }
            self.innerPort = inner
            self.activeHardwareAddress = macBytes
            self.isOpen = true
            #if !os(WASI)
            let localPortDesc = activeBoundLocalPort.map { " localUDP=\($0)" } ?? ""
            #else
            let localPortDesc = ""
            #endif
            udpEthPortLogger.info(
                "UDP Ethernet router port '\(id)' opened at \(acquired.network).\(acquired.node)\(localPortDesc)"
            )
            return acquired
        } catch {
            // Note: `EtherTalkRouterPort.open` invokes `await inner.close()` on every failure path
            // after taking ownership of `dev`, which cancels `RawFrameSource` (closing `dev` strictly
            // inside `setCancelHandler`) or closes `dev` directly if no `RawFrameSource` was started.
            // Do NOT call `dev.close()` synchronously here, as that races `RawFrameSource`'s async
            // cancel handler and risks closing a reused FD.
            self.innerPort = nil
            self.activeHardwareAddress = nil
            #if !os(WASI)
            self.activeBoundLocalPort = nil
            #endif
            self.isOpen = false
            throw error
        }
    }

    /// Re-acquires an AppleTalk address in the learned network range after a `.nonSeed` or
    /// `.softSeed` port discovers an existing seed router via RTMP / ZIP `GetNetInfo`
    /// (*Inside AppleTalk, Second Edition*, Ch. 2 p. 2-14; Ch. 8 p. 8-17).
    public func updateAddress(network: UInt16, node: UInt8) async throws {
        guard isOpen, let innerPort else { throw AppleTalkIOError.deviceNotOpen }
        try await innerPort.updateAddress(network: network, node: node)
    }

    /// Returns the port's currently acquired AppleTalk `(network, node, 0)` address.
    public func currentAddress() async -> AppleTalkAddress {
        guard let innerPort else { return AppleTalkAddress(network: 0, node: 0, socket: 0) }
        return await innerPort.currentAddress()
    }

    /// Encapsulates `datagram` in an IEEE 802.3 + 802.2 LLC/SNAP frame (or Phase 1 Ethernet II
    /// frame for `.phase1Broadcast` / `.phase1DirectLink` when transition routing is enabled)
    /// and transmits it over the UDP Ethernet link.
    ///
    /// - Parameters:
    ///   - datagram: Long-header DDP datagram to transmit (*Inside AppleTalk*, Ch. 4 pp. 4-11–4-14).
    ///   - target: Unicast (AARP-resolved), cable broadcast (`09:00:07:FF:FF:FF`), zone multicast
    ///     (`09:00:07:00:00:xx`, Ch. 8 pp. 8-20–8-22), or direct link-layer MAC reply.
    public func sendDDP(_ datagram: DDPDatagram, target: RouterPortDeliveryTarget) async throws {
        guard isOpen, let innerPort else { throw AppleTalkIOError.deviceNotOpen }
        try await innerPort.sendDDP(datagram, target: target)
    }

    public func repeatDDP(_ datagram: DDPDatagram, to station: AppleTalkAddress) async throws -> Bool {
        guard isOpen, let innerPort else { throw AppleTalkIOError.deviceNotOpen }
        return try await innerPort.repeatDDP(datagram, to: station)
    }

    /// Closes the underlying `RawFrameSource` / `UDPEthernetDevice` (sending `AFTL2BYE` to any
    /// attached `l2_hub.py` switch), cancels AARP waiters, and releases all socket descriptors.
    public func close() async {
        openGeneration &+= 1
        isOpening = false
        isOpen = false
        let inner = innerPort
        innerPort = nil
        activeHardwareAddress = nil
        #if !os(WASI)
        activeBoundLocalPort = nil
        #endif
        if let inner {
            await inner.close()
        }
    }

    /// Returns the 6-byte locally administered Ethernet MAC address active on this port, if open.
    public func hardwareAddress() async -> [UInt8]? {
        activeHardwareAddress
    }

    #if !os(WASI)
    /// Returns the OS-assigned local IPv4 UDP port number bound by ``UDPEthernetDevice``, if open.
    public func boundLocalPort() async -> UInt16? {
        activeBoundLocalPort
    }
    #endif

    // MARK: - Helpers

    /// Derives a deterministic, unicast, locally administered IEEE 802.3 MAC (`02:AF:7A:...`)
    /// when an injected `RawFrameDevice` does not supply a hardware address.
    private static func deriveFallbackMAC(for interfaceSpec: String) -> [UInt8] {
        if let parsed = UDPEthernetSpec.resolve(interfaceSpec) {
            return UDPEthernetSpec.fallbackMAC(for: parsed, processID: 0x4146_5452)
        }
        // Deterministic locally administered unicast MAC for non-URI injected test port names.
        var hash: UInt32 = 2_166_136_261
        for byte in interfaceSpec.utf8 {
            hash ^= UInt32(byte)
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
}
