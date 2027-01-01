// ANAClient.swift
// AppleNetworkAssistant
//
// High-level async/await authentic `NetCommander` administrator client supporting BOTH:
// 1. Native AppleTalk **DDP** on static socket `0x27` (39) with DDP protocol type `0xAF` (175)
//    and NBP entity lookup for `"MLS 2.0"` (`PROC_600.bin` `FUN_100027a0`, `FUN_100032dc`).
// 2. IPv4 **UDP port `3283`** (`0x0CD3`, max 1450 B payload; `ARD Agent` `FUN_00006374`).
//
// Authoritative reverse-engineered specifications (`docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`):
// - Transport & Framing: `PROC_600.bin` `FUN_10001888`, `FUN_100027a0`, `FUN_100032dc`, `FUN_10004a6c`;
//   `ARD Agent` `FUN_0000584c`, `FUN_00006374`.
// - 4-Tier Auth (`0x7D01` -> `0x7D00` / `0x7D02`): `Remote Desktop` `FUN_0000b08c`.
// - Unauthenticated Beacons: `0x15` -> `0x06` (`FUN_0000e7a8`), `0x14` -> `0x01` (`FUN_000072fc`).

import Foundation
import Logging
public import AppleTalkCore

// MARK: - High-Level Authentic NetCommander Client

/// Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2) `NetCommander`
/// administrator client supporting:
/// - **AppleTalk DDP** on static socket `0x27` (39) with DDP type `0xAF` (175) & NBP `"MLS 2.0"`
/// - **IPv4 UDP** on port `3283` (`0x0CD3`) with subnet discovery (`0x15` → `0x06`)
/// - Unauthenticated workstation status beacons (`0x14` → `0x01`, 226 B)
/// - 4-tier `0x7D01` → `0x7D00` authentication (`"DHEX"` DH+AES-128-ECB, `0x006E`, Classic `Hash32`+`"Mike"`, ANA 3.x `Hash32`)
public enum ANAClient {

    // MARK: - AppleTalk NBP Discovery ("MLS 2.0")

    /// Discover Classic Macs advertising `"MLS 2.0"` over an `AppleTalkNode` via NBP lookup
    /// (`PROC_600.bin` `STR# 160` = `"MLS 2.0"`, *Inside AppleTalk* Ch. 7 pp. 7-9–7-17).
    public static func discoverClients(
        on node: AppleTalkNode,
        zone: String = ANAConstants.defaultNBPZone,
        nbpTypes: [String] = ANAConstants.knownNBPTypes,
        interface: String = "",
        timeout: Duration = .seconds(2),
        interval: Duration = .milliseconds(250)
    ) async throws -> [ANAClientEndpoint] {
        var byAddress: [AppleTalkAddress: ANAClientEndpoint] = [:]
        for nbpType in nbpTypes {
            let tuples = try await node.lookup(
                object: "=",
                type: nbpType,
                zone: zone,
                timeout: timeout,
                interval: interval
            )
            for tuple in tuples {
                let entity = NBPZoneEntity(tuple: tuple, resolvedZone: zone, interface: interface)
                let endpoint = ANAClientEndpoint(entity: entity)
                byAddress[entity.address] = endpoint
            }
        }
        return byAddress.values.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// Discover ANA/ARD workstations advertising `"MLS 2.0"` across AppleTalk zones over any
    /// `AppleTalkDatagramIO` (EtherTalk, LToUDP, TashTalk, AURP, XPC Helper).
    public static func discoverClients(
        io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        replySocket: UInt8,
        router: AppleTalkRouterInfo?,
        zones: [String] = [],
        targetZone: String? = nil,
        nbpTypes: [String] = ANAConstants.knownNBPTypes,
        interface: String = "",
        timeout: Duration = .seconds(2)
    ) async throws -> [ANAClientEndpoint] {
        var byAddress: [AppleTalkAddress: ANAClientEndpoint] = [:]
        for nbpType in nbpTypes {
            let entities = try await AppleTalkZoneDiscovery.nbpLookupAcrossZones(
                io: io,
                localAddress: localAddress,
                replySocket: replySocket,
                router: router,
                zones: zones,
                object: "=",
                type: nbpType,
                targetZone: targetZone,
                interface: interface,
                timeout: timeout
            )
            for entity in entities {
                let endpoint = ANAClientEndpoint(entity: entity)
                byAddress[entity.address] = endpoint
            }
        }
        return byAddress.values.sorted { lhs, rhs in
            if lhs.zone != rhs.zone { return lhs.zone.lowercased() < rhs.zone.lowercased() }
            return lhs.name.lowercased() < rhs.name.lowercased()
        }
    }

    // MARK: - Unauthenticated UDP Subnet Discovery (`0x15` → `0x06`) & Status Polling (`0x14` → `0x01`)

    #if !os(WASI)
    /// Discover ANA 4.0 / ARD 1.0–1.2 workstations on an IPv4 subnet or target IP via
    /// unauthenticated `0x15` → `0x06` UDP port 3283 probes (`ARD Agent` `Handler_0x15 @ 0x0003a0f4`).
    public static func discoverUDPClients(
        targetHost: String = "255.255.255.255",
        port: UInt16 = ANAConstants.udpPort,
        immediate: Bool = true,
        timeout: Duration = .seconds(2)
    ) async throws -> [(endpoint: ANAClientEndpoint, discovery: ANADiscoveryReply)] {
        let targetIP = try await ANAUDPSocket.resolveIPv4Async(targetHost)
        // Classic Mac `PROC 600` (`FUN_10004a6c`) sends 0x06 discovery replies back to static UDP 3283.
        let sock = try ANAUDPSocket.openClientSocket(
            remoteIPv4: targetIP,
            remotePort: port,
            allowBroadcast: true
        )
        defer { sock.closeSync() }
        let probe = ANADatagram(
            handlerID: ANAOpcodes.discoveryProbe,
            payload: ANAWireCodec.encodeDiscoveryProbe(immediate: immediate)
        )
        let wire = try ANAWireCodec.encodeDatagram(probe, maxPayloadSize: ANAConstants.maxUDPPayloadSize)
        try sock.send(wire, toIPv4: targetIP, port: port)
        let probeInterval: Duration = .milliseconds(400)
        var lastProbeSent = ContinuousClock.now

        var resultsByKey: [String: (ANAClientEndpoint, ANADiscoveryReply)] = [:]
        var didTargetAnswer = false

        // Decode a single UDP reply (`0x06` unsolicited or `0x0000` RPC echoing `0x15`) and
        // return `true` if a targeted unicast probe has been satisfied and can exit early.
        func consumeReply(_ raw: Data, srcIP: UInt32, srcPort: UInt16) -> Bool {
            guard let dgram = try? ANAWireCodec.decodeDatagram(raw) else { return false }

            let replyPayload: Data?
            if dgram.handlerID == ANAOpcodes.discoveryReply {
                replyPayload = dgram.payload
            } else if dgram.handlerID == ANAOpcodes.rpcReply,
                      let rpc = try? ANAWireCodec.decodeRPCReply(dgram.payload),
                      rpc.echoedOpcode == ANAOpcodes.discoveryProbe {
                replyPayload = rpc.body
            } else {
                replyPayload = nil
            }

            if let body = replyPayload, let disc = try? ANAWireCodec.decodeDiscoveryReply(body) {
                let hostStr = ANANetAddress.formatIPv4(srcIP)
                let ep = ANAClientEndpoint(
                    name: disc.computerName.isEmpty ? hostStr : disc.computerName,
                    host: hostStr,
                    port: srcPort
                )
                resultsByKey["\(hostStr):\(srcPort)"] = (ep, disc)
                // Nobody else will answer if the target is one computer. Its address doesn't tell whether it is: in
                // a network with the mask 255.255.255.128, 192.168.1.127 stands for everybody.
                if srcIP == targetIP {
                    didTargetAnswer = true
                    return true
                }
            }
            return false
        }

        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !Task.isCancelled {
            let now = ContinuousClock.now
            guard now < deadline else { break }

            // Avoid 100ms wakeup thrashing under strict cooperative-pool contention:
            // stay parked in `sock` until the next 400ms probe retransmit boundary while
            // awaiting an initial reply, or for the full remaining window once collecting
            // additional broadcast replies.
            let waitTimeout: Duration
            if resultsByKey.isEmpty {
                let nextProbeAt = lastProbeSent.advanced(by: probeInterval)
                if now >= nextProbeAt {
                    try? sock.send(wire, toIPv4: targetIP, port: port)
                    lastProbeSent = now
                    waitTimeout = min(deadline - now, probeInterval)
                } else {
                    waitTimeout = min(deadline - now, nextProbeAt - now)
                }
            } else {
                waitTimeout = deadline - now
            }

            let received = try await sock.receiveOnceAsync(maxBytes: 2048, timeout: waitTimeout)
            guard let (raw, srcIP, srcPort) = received else {
                // Re-send the UDP discovery probe every 400 ms while waiting for an initial reply
                // so transient packet loss or listener startup jitter never stalls discovery.
                let afterWait = ContinuousClock.now
                if resultsByKey.isEmpty, afterWait < deadline, afterWait - lastProbeSent >= probeInterval {
                    try? sock.send(wire, toIPv4: targetIP, port: port)
                    lastProbeSent = afterWait
                }
                continue
            }
            if consumeReply(raw, srcIP: srcIP, srcPort: srcPort) {
                break
            }
        }

        // Always drain any already-buffered datagrams that arrived on `ANAUDPSocket.ioQueue`
        // while this task was waiting to resume on Swift's cooperative pool as the deadline elapsed.
        if !Task.isCancelled && !didTargetAnswer {
            while let (raw, srcIP, srcPort) = try sock.receiveOnce(maxBytes: 2048) {
                if consumeReply(raw, srcIP: srcIP, srcPort: srcPort) {
                    break
                }
            }
        }

        return resultsByKey.values.sorted { $0.0.name.lowercased() < $1.0.name.lowercased() }
    }

    /// Perform an unauthenticated `0x14` → `0x01` (226 B) workstation status poll over UDP port 3283
    /// (`ARD Agent` `Handler_0x14 @ 0x00009f88`, `FUN_000072fc @ 0x000072fc`).
    public static func pollStatusUDP(
        host: String,
        port: UInt16 = ANAConstants.udpPort,
        priority: UInt8 = 3,
        timeout: Duration = .seconds(3)
    ) async throws -> ANAWorkstationStatus {
        let remoteIP = try await ANAUDPSocket.resolveIPv4Async(host)
        let transport = try ANAUDPTransport(remoteIPv4: remoteIP, remotePort: port)
        defer { transport.closeSync() }
        return try await pollStatus(over: transport, priority: priority, timeout: timeout)
    }

    /// Perform an unauthenticated `0x23 sub=9` (`542` B) display geometry & color-depth query
    /// over UDP port 3283 (`ARD Agent` `Handler_0x23 @ 0x000124cc`, registered with unauth-capable
    /// handler flags `f=3`, `docs/reverse-engineering/01-ana-ard.md` §3 & §5.1).
    public static func queryDisplayInfoUDP(
        host: String,
        port: UInt16 = ANAConstants.udpPort,
        timeout: Duration = .seconds(3)
    ) async throws -> ANAScreenShareControl {
        let remoteIP = try await ANAUDPSocket.resolveIPv4Async(host)
        let transport = try ANAUDPTransport(remoteIPv4: remoteIP, remotePort: port)
        defer { transport.closeSync() }
        return try await queryDisplayInfo(over: transport, timeout: timeout)
    }

    /// Send an authentic `0x1388` (`5000`) Wake-on-LAN Magic Packet (`106` bytes) over UDP port 3283
    /// (`Remote Desktop` `FUN_000145f4`).
    public static func sendWakeOnLAN(
        macAddress: [UInt8],
        broadcastHost: String = "255.255.255.255",
        port: UInt16 = ANAConstants.udpPort
    ) async throws {
        let payload = try ANAWireCodec.encodeWakeOnLAN(macAddress: macAddress)
        let dgram = ANADatagram(handlerID: ANAOpcodes.wakeOnLAN, payload: payload)
        let wire = try ANAWireCodec.encodeDatagram(dgram, maxPayloadSize: ANAConstants.maxUDPPayloadSize)
        let sock = try ANAUDPSocket(bindPort: 0, allowBroadcast: true)
        defer { sock.closeSync() }
        let ip = try await ANAUDPSocket.resolveIPv4Async(broadcastHost)
        // Remote Desktop sends the 106B WoL packet twice per `ard12_admin_send_summary.txt`.
        try sock.send(wire, toIPv4: ip, port: port)
        try sock.send(wire, toIPv4: ip, port: port)
    }
    #endif

    /// Perform an unauthenticated `0x14` → `0x01` (226 B) workstation status poll over AppleTalk DDP
    /// (`AppleTalkNode`, static socket `0x27`, DDP protocol type `0xAF`).
    public static func pollStatus(
        endpoint: ANAClientEndpoint,
        using node: AppleTalkNode,
        priority: UInt8 = 3,
        timeout: Duration = .seconds(3)
    ) async throws -> ANAWorkstationStatus {
        guard let targetAddr = endpoint.appleTalkAddress else {
            throw ANAClientError.transportError("Endpoint \(endpoint.name) is not an AppleTalk endpoint")
        }
        let socket = try await openDDPSocket(on: node)
        let transport = ANADDPTransport(
            io: socket,
            localAddress: socket.boundAddress,
            remoteAddress: targetAddr,
            closeIOOnTeardown: true
        )
        do {
            let status = try await pollStatus(over: transport, priority: priority, timeout: timeout)
            await transport.close()
            return status
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Perform an unauthenticated `0x14` → `0x01` (226 B) workstation status poll over an arbitrary
    /// `AppleTalkDatagramIO` (EtherTalk, LToUDP, TashTalk, AURP, XPC Helper, or WASI virtual node).
    public static func pollStatus(
        to remoteAddress: AppleTalkAddress,
        over io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        priority: UInt8 = 3,
        timeout: Duration = .seconds(3),
        closeIOOnTeardown: Bool = false
    ) async throws -> ANAWorkstationStatus {
        let transport = ANADDPTransport(
            io: io,
            localAddress: localAddress,
            remoteAddress: remoteAddress,
            closeIOOnTeardown: closeIOOnTeardown
        )
        do {
            let status = try await pollStatus(over: transport, priority: priority, timeout: timeout)
            await transport.close()
            return status
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Perform an unauthenticated `0x23 sub=9` (`542` B) display status & geometry query over an
    /// arbitrary `AppleTalkDatagramIO` (`ARD Agent` `Handler_0x23 @ 0x000124cc`, flags `f=3`).
    public static func queryDisplayInfo(
        to remoteAddress: AppleTalkAddress,
        over io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        timeout: Duration = .seconds(3),
        closeIOOnTeardown: Bool = false
    ) async throws -> ANAScreenShareControl {
        let transport = ANADDPTransport(
            io: io,
            localAddress: localAddress,
            remoteAddress: remoteAddress,
            closeIOOnTeardown: closeIOOnTeardown
        )
        do {
            let screen = try await queryDisplayInfo(over: transport, timeout: timeout)
            await transport.close()
            return screen
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Perform an unauthenticated `0x14` → `0x01` status poll over any `ANADatagramTransport`.
    ///
    /// Periodically retransmits the stateless, idempotent `0x14` status poll beacon across
    /// `timeout` (matching `discoverUDPClients` and `sendHandshakeRPC`) so transient UDP/DDP
    /// packet loss or scheduling jitter never stalls for the full timeout window.
    public static func pollStatus(
        over transport: any ANADatagramTransport,
        priority: UInt8 = 3,
        timeout: Duration = .seconds(3)
    ) async throws -> ANAWorkstationStatus {
        let req = ANADatagram(
            handlerID: ANAOpcodes.statusPoll,
            payload: ANAWireCodec.encodeStatusPoll(priority: priority)
        )
        let retryInterval: Duration = .milliseconds(400)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var lastSent: ContinuousClock.Instant? = nil

        while !Task.isCancelled {
            let now = ContinuousClock.now
            guard now < deadline else { break }

            if lastSent == nil || now - lastSent! >= retryInterval {
                try await transport.send(req)
                lastSent = now
            }

            let nextRetryAt = lastSent!.advanced(by: retryInterval)
            let waitTimeout = min(deadline - now, max(.milliseconds(1), nextRetryAt - now))
            do {
                let received = try await receiveWithTimeout(
                    from: transport,
                    timeout: waitTimeout,
                    operation: "0x01 workstation status"
                )
                guard let dgram = received else { throw ANAClientError.sessionClosed }
                if dgram.handlerID == ANAOpcodes.statusReply {
                    do {
                        return try ANAWireCodec.decodeWorkstationStatus(dgram.payload)
                    } catch let wire as ANAWireError {
                        throw ANAClientError.wireError(wire)
                    }
                }
            } catch ANAClientError.timeout {
                // Retry the idempotent 0x14 status beacon on the next iteration until deadline.
                continue
            }
        }
        throw ANAClientError.timeout("0x01 workstation status")
    }

    /// Perform an unauthenticated `0x23 sub=9` (`542` B) display status & geometry query over
    /// any `ANADatagramTransport` (`ARD Agent` `Handler_0x23 @ 0x000124cc`, flags `f=3`;
    /// `docs/reverse-engineering/01-ana-ard.md` §3 & §5.1).
    ///
    /// Agents that require authentication for `0x23` reply with a 2-byte error status (`-6409`
    /// or `0x0012`) on `0x0000`, in which case this method throws `ANAClientError.remoteError`.
    public static func queryDisplayInfo(
        over transport: any ANADatagramTransport,
        timeout: Duration = .seconds(3)
    ) async throws -> ANAScreenShareControl {
        let req = ANADatagram(
            handlerID: ANAOpcodes.screenControl,
            payload: ANAWireCodec.encodeScreenControl(.queryDisplay())
        )
        try await transport.send(req)
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let remaining = deadline - ContinuousClock.now
            let received = try await receiveWithTimeout(from: transport, timeout: remaining, operation: "0x23 display info")
            guard let dgram = received else { throw ANAClientError.sessionClosed }
            let body: Data?
            if dgram.handlerID == ANAOpcodes.rpcReply,
               let rpc = try? ANAWireCodec.decodeRPCReply(dgram.payload),
               rpc.echoedOpcode == ANAOpcodes.screenControl {
                body = rpc.body
            } else if dgram.handlerID == ANAOpcodes.screenControl {
                body = dgram.payload
            } else {
                body = nil
            }
            guard let body else { continue }
            // Short 2-byte reply indicates an error status code (e.g. unauthenticated -6409 / 0x0012).
            if body.count == 2 {
                let raw = Int16(bitPattern: ANAWireCodec.readBE16(body, at: 0))
                let code = ANAStatusCode(rawValue: raw)
                throw ANAClientError.remoteError(code, "0x23 display info rejected")
            }
            do {
                return try ANAWireCodec.decodeScreenControl(body)
            } catch let wire as ANAWireError {
                throw ANAClientError.wireError(wire)
            }
        }
        throw ANAClientError.timeout("0x23 display info")
    }

    // MARK: - Authenticated Session Establishment (DDP & UDP)

    /// Connect and authenticate to a Classic Mac ANA/ARD workstation over an `AppleTalkNode`
    /// using raw DDP on static socket `0x27` (39) and DDP protocol type `0xAF` (175).
    public static func connect(
        to endpoint: ANAClientEndpoint,
        using node: AppleTalkNode,
        username: String = "",
        password: String = ANAConstants.defaultClassicPassword,
        adminName: String = "Administrator",
        preferredTier: ANAAuthTier? = nil,
        requestTimeout: Duration = .seconds(6)
    ) async throws -> ANASession {
        guard let targetAddr = endpoint.appleTalkAddress else {
            throw ANAClientError.transportError("Endpoint \(endpoint.name) is not an AppleTalk DDP endpoint")
        }
        let socket = try await openDDPSocket(on: node)
        let transport = ANADDPTransport(
            io: socket,
            localAddress: socket.boundAddress,
            remoteAddress: targetAddr,
            closeIOOnTeardown: true
        )
        return try await authenticate(
            transport: transport,
            endpoint: endpoint,
            username: username,
            password: password,
            adminName: adminName,
            preferredTier: preferredTier,
            requestTimeout: requestTimeout
        )
    }

    /// Connect and authenticate over an arbitrary `AppleTalkDatagramIO` (EtherTalk, LToUDP,
    /// TashTalk, AURP, or XPC Helper) using raw DDP (`protocolType = 0xAF`).
    public static func connect(
        to endpoint: ANAClientEndpoint,
        over io: any AppleTalkDatagramIO,
        localAddress: AppleTalkAddress,
        username: String = "",
        password: String = ANAConstants.defaultClassicPassword,
        adminName: String = "Administrator",
        preferredTier: ANAAuthTier? = nil,
        requestTimeout: Duration = .seconds(6),
        closeIOOnTeardown: Bool = false
    ) async throws -> ANASession {
        guard let targetAddr = endpoint.appleTalkAddress else {
            throw ANAClientError.transportError("Endpoint \(endpoint.name) is not an AppleTalk DDP endpoint")
        }
        let transport = ANADDPTransport(
            io: io,
            localAddress: localAddress,
            remoteAddress: targetAddr,
            closeIOOnTeardown: closeIOOnTeardown
        )
        return try await authenticate(
            transport: transport,
            endpoint: endpoint,
            username: username,
            password: password,
            adminName: adminName,
            preferredTier: preferredTier,
            requestTimeout: requestTimeout
        )
    }

    /// Connect and authenticate to an ANA/ARD workstation over an arbitrary caller-supplied
    /// ``ANADatagramTransport`` (for example, a WASI virtual UDP socket or custom test transport).
    public static func connect(
        to endpoint: ANAClientEndpoint,
        over transport: any ANADatagramTransport,
        username: String = "",
        password: String = ANAConstants.defaultClassicPassword,
        adminName: String = "Administrator",
        preferredTier: ANAAuthTier? = nil,
        requestTimeout: Duration = .seconds(6)
    ) async throws -> ANASession {
        try await authenticate(
            transport: transport,
            endpoint: endpoint,
            username: username,
            password: password,
            adminName: adminName,
            preferredTier: preferredTier,
            requestTimeout: requestTimeout
        )
    }

    #if !os(WASI)
    /// Connect and authenticate to an ANA 4.0 or ARD 1.0–1.2 workstation over IPv4 **UDP port `3283`**.
    public static func connectUDP(
        host: String,
        port: UInt16 = ANAConstants.udpPort,
        name: String? = nil,
        username: String = "",
        password: String = ANAConstants.defaultClassicPassword,
        adminName: String = "Administrator",
        preferredTier: ANAAuthTier? = nil,
        requestTimeout: Duration = .seconds(6)
    ) async throws -> ANASession {
        let remoteIP = try await ANAUDPSocket.resolveIPv4Async(host)
        let transport = try ANAUDPTransport(remoteIPv4: remoteIP, remotePort: port)
        let endpoint = ANAClientEndpoint(name: name ?? host, host: host, port: port)
        return try await authenticate(
            transport: transport,
            endpoint: endpoint,
            username: username,
            password: password,
            adminName: adminName,
            preferredTier: preferredTier,
            requestTimeout: requestTimeout
        )
    }
    #endif

    /// Open authentic static DDP socket `0x27` (39) on `node`, falling back to a dynamic socket
    /// only if another local session on the same `AppleTalkNode` already holds `0x27`.
    internal static func openDDPSocket(on node: AppleTalkNode) async throws -> AppleTalkSocket {
        do {
            return try await node.openSocket(ANAConstants.ddpSocket)
        } catch AppleTalkNodeError.socketInUse {
            return try await node.openSocket()
        }
    }

    // MARK: - 4-Tier `0x7D01` → `0x7D00` Authentication Handshake

    /// Execute authentic `NetCommander` authentication (`0x7D01` → `0x7D00`) over `transport`
    /// (`Remote Desktop` `FUN_0000b08c @ 0x0000b08c`).
    ///
    /// Automatic fallback order when `preferredTier == nil`:
    /// - Over UDP/IPv4: `0x012D` (`"DHEX"`) → `0x006E` (ARD 1.0 `crypt`+SHA-1, if username non-empty) → `0x0001` (Classic ANA 4.0 / 3.x, only if username empty).
    ///   Classic sign-in has no user name (`01-ana-ard.md` §4.3), so a caller that gives one expects a
    ///   Mac OS X workstation. The `-6411` reply that starts the fallback is not authenticated, and
    ///   the 32-bit classic hash would let whoever forged it recover the password.
    /// - Over AppleTalk DDP: `0x0001` (Classic ANA 4.0 / 3.x) → `0x012D` (`"DHEX"`).
    internal static func authenticate(
        transport: any ANADatagramTransport,
        endpoint: ANAClientEndpoint,
        username: String,
        password: String,
        adminName: String,
        preferredTier: ANAAuthTier?,
        requestTimeout: Duration
    ) async throws -> ANASession {
        do {
            let tiersToTry: [ANAAuthTier]
            if let explicit = preferredTier {
                tiersToTry = [explicit]
            } else if transport.transportKind == .udpIPv4 {
                tiersToTry = username.isEmpty ? [.ard12DHEX, .classicANA4] : [.ard12DHEX, .ard10CryptSHA1]
            } else {
                tiersToTry = [.classicANA4, .ard12DHEX]
            }

            var lastError: any Error = ANAClientError.authenticationFailed("No supported authentication tier negotiated.")

            for tier in tiersToTry {
                let challengeReq: ANAAuthChallengeRequest
                switch tier {
                case .ard12DHEX:
                    challengeReq = .dhex
                case .ard10CryptSHA1:
                    guard !username.isEmpty else { continue }
                    challengeReq = .ard10(username: username)
                case .classicANA4, .classicANA3:
                    challengeReq = .classic
                }

                // Step 1: Send 0x7D01 challenge/negotiation request and await 0x0000 reply echoing 0x7D01.
                let challengeDgram = ANADatagram(
                    handlerID: ANAOpcodes.authChallenge,
                    payload: ANAWireCodec.encodeAuthChallengeRequest(challengeReq)
                )
                let challengeReplyBody = try await sendHandshakeRPC(
                    challengeDgram,
                    expectOpcode: ANAOpcodes.authChallenge,
                    over: transport,
                    timeout: requestTimeout
                )
                let challengeReply = try ANAWireCodec.decodeAuthChallengeReply(challengeReplyBody, requested: challengeReq)

                // Step 2: Construct 0x7D00 login request & optional AES-128-ECB session cipher.
                let loginReq: ANAAuthLoginRequest
                let negotiatedTier: ANAAuthTier
                var sessionCipher: ANACrypto.AES128ECB? = nil

                switch challengeReply {
                case .error(let code):
                    if code == .unsupportedVersion {
                        lastError = ANAClientError.remoteError(
                            code,
                            tier == tiersToTry.last && !username.isEmpty
                                ? "The workstation offers no sign-in that takes a user name. For a classic Mac, connect without one"
                                : "Auth tier \(tier) not supported by workstation"
                        )
                        continue // Fall back to next tier!
                    } else if code == .lockedOut {
                        throw ANAClientError.authenticationFailed("Workstation has no password set or is locked out (-6410).")
                    } else {
                        throw ANAClientError.authenticationFailed("Challenge rejected: \(code)")
                    }

                case .dhex(let generator, let serverPub):
                    let kp = ANACrypto.DiffieHellman.generateKeyPair(generator: generator)
                    let aesKey = ANACrypto.DiffieHellman.deriveAES128Key(peerPublicKey: serverPub, privateKey: kp.privateKey)
                    guard let cipher = ANACrypto.AES128ECB(key: aesKey) else {
                        throw ANAClientError.wireError(.cryptoError("Invalid derived AES-128 key"))
                    }
                    let encCreds = try ANAWireCodec.encryptDHEXCredentials(
                        username: username.isEmpty ? adminName : username,
                        password: password,
                        cipher: cipher
                    )
                    loginReq = .dhex(clientPublicKey: kp.publicKey, encryptedCredentials: encCreds, adminName: adminName)
                    negotiatedTier = .ard12DHEX
                    sessionCipher = cipher

                case .ard10(let salt, let challenge8):
                    guard let shaDigest = ANACrypto.ard10ChallengeResponse(
                        password: password,
                        salt2: salt,
                        challenge8: challenge8
                    ) else {
                        lastError = ANAClientError.authenticationFailed("UNIX crypt() unavailable on this platform for ARD 1.0 auth.")
                        continue
                    }
                    let (atU32, ipU32) = packedLocalAddresses(from: transport.localNetAddress)
                    loginReq = .ard10(
                        username: username,
                        sha1Digest: shaDigest,
                        adminName: adminName,
                        adminAppleTalk: atU32,
                        adminIPv4: ipU32
                    )
                    negotiatedTier = .ard10CryptSHA1

                case .classic(let version, let challenge):
                    // Authentic Classic Mac OS `Network Assistant Security` uppercases passwords before
                    // computing `Hash32` (verified live on Mac OS 8.1 ANA 4.0.3 `Network Assistant Preferences`
                    // `'mcp ' 1000` `+0x118`: `Hash32("AFTPASS1") == 0xF145BF53`). Populate slot 0 with the
                    // Classic uppercased hash and slot 1 with the exact-case hash so both real Classic ANA
                    // workstations and case-sensitive test/mock agents authenticate seamlessly.
                    let upperResponse = ANACrypto.classicChallengeResponse(
                        challenge: challenge,
                        password: password.uppercased()
                    )
                    let exactResponse = ANACrypto.classicChallengeResponse(
                        challenge: challenge,
                        password: password
                    )
                    let secondSlot = (exactResponse == upperResponse) ? 0 : exactResponse
                    let (atU32, ipU32) = packedLocalAddresses(from: transport.localNetAddress)
                    let useMike = (version == 100) && (preferredTier != .classicANA3)
                    loginReq = .classic(
                        candidateHashes: [upperResponse, secondSlot, 0, 0],
                        adminName: adminName,
                        adminAppleTalk: atU32,
                        adminIPv4: ipU32,
                        hasMikeTrailer: useMike
                    )
                    negotiatedTier = useMike ? .classicANA4 : .classicANA3
                }

                // Step 3: Send 0x7D00 login request and await 0x0000 reply echoing 0x7D00 (56 B body).
                let loginDgram = ANADatagram(
                    handlerID: ANAOpcodes.authLogin,
                    payload: ANAWireCodec.encodeAuthLoginRequest(loginReq)
                )
                let loginReplyBody = try await sendHandshakeRPC(
                    loginDgram,
                    expectOpcode: ANAOpcodes.authLogin,
                    over: transport,
                    timeout: requestTimeout
                )
                let loginReply = try ANAWireCodec.decodeLoginReply(loginReplyBody)
                guard loginReply.status == .ok else {
                    throw ANAClientError.authenticationFailed("Login rejected by workstation (\(loginReply.status)).")
                }

                let session = ANASession(
                    endpoint: endpoint,
                    transport: transport,
                    authTier: negotiatedTier,
                    loginReply: loginReply,
                    sessionCipher: sessionCipher,
                    requestTimeout: requestTimeout
                )
                await session.startReaderLoop()
                return session
            }

            await transport.close()
            throw lastError
        } catch let err as ANAWireError {
            await transport.close()
            throw ANAClientError.wireError(err)
        } catch {
            await transport.close()
            throw error
        }
    }

    /// Send a handshake datagram with automatic datagram retransmission (3 attempts) and await
    /// the matching `0x0000` RPC reply echoing `expectOpcode`.
    private static func sendHandshakeRPC(
        _ datagram: ANADatagram,
        expectOpcode: UInt16,
        over transport: any ANADatagramTransport,
        timeout: Duration
    ) async throws -> Data {
        let attempts = 3
        let perAttempt = timeout / attempts
        let overallDeadline = ContinuousClock.now.advanced(by: timeout)

        for attempt in 0..<attempts {
            try await transport.send(datagram)
            let attemptDeadline = min(overallDeadline, ContinuousClock.now.advanced(by: perAttempt))
            while ContinuousClock.now < attemptDeadline {
                let remaining = attemptDeadline - ContinuousClock.now
                do {
                    guard let incoming = try await receiveWithTimeout(
                        from: transport,
                        timeout: remaining,
                        operation: "0x\(String(expectOpcode, radix: 16)) reply"
                    ) else {
                        throw ANAClientError.sessionClosed
                    }
                    if incoming.handlerID == ANAOpcodes.rpcReply,
                       let rpc = try? ANAWireCodec.decodeRPCReply(incoming.payload),
                       rpc.echoedOpcode == expectOpcode {
                        return rpc.body
                    }
                } catch ANAClientError.timeout {
                    break // Retry on next attempt
                }
            }
            if attempt == attempts - 1 {
                throw ANAClientError.timeout("0x\(String(expectOpcode, radix: 16)) reply")
            }
        }
        throw ANAClientError.timeout("0x\(String(expectOpcode, radix: 16)) reply")
    }

    private static func receiveWithTimeout(
        from transport: any ANADatagramTransport,
        timeout: Duration,
        operation: String
    ) async throws -> ANADatagram? {
        guard timeout > .zero else { throw ANAClientError.timeout(operation) }
        return try await withThrowingTaskGroup(of: ANADatagram?.self) { group in
            group.addTask {
                try await transport.receive()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ANAClientError.timeout(operation)
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private static func packedLocalAddresses(from addr: ANANetAddress) -> (appleTalk: UInt32, ipv4: UInt32) {
        switch addr {
        case .appleTalk(let at):
            let packed = (UInt32(at.network) << 16) | (UInt32(at.node) << 8) | UInt32(at.socket)
            return (packed, 0)
        case .ipv4(let ip, _):
            return (0, ip)
        default:
            return (0, 0)
        }
    }
}
