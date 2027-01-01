// PlatformBridgeTransports+WASI.swift
// AfterTalkGUI
//
// Browser/WebAssembly implementations of `PlatformBridge` transport factories
// (AppleTalk DDP/AURP, Router ports, Remote AppleScript, EPPC, ANA UDP/AppleTalk,
// PPC Toolbox, and Timbuktu) backed by `WASIVirtualEnvironment.node` (`wasm0`)
// and `WASIVNetBridge` (`10.0.2.1/24`).
//
// Isolating all browser/WASI wiring inside `Sources/AfterTalkGUI/WASI/` keeps
// every shared `Services/*.swift` class 100% free of `#if os(WASI)` guards.

#if os(WASI)

import Foundation
import AFPProtocol
import AfterTalkClient
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import AppleTalkRouter
import PPCToolbox
import TimbuktuProtocol
import Utilities

// MARK: - PlatformBridge Transport Helpers (WASI)

extension PlatformBridge {
    nonisolated static func evaluateTCPServerUAMCompatibility(
        supportedUAMs: [String]
    ) -> (compatible: Bool, reason: String?) {
        _ = supportedUAMs
        return (true, nil)
    }

    nonisolated static func makeOptionalAppleTalkDatagramIO(
        interface: String,
        replySocket: UInt8,
        useXPC: Bool
    ) -> (any AppleTalkDatagramIO)? {
        _ = useXPC
        if interface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(interface) {
            return AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort,
                link: WASIAURPUDPWireLink(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
            )
        }
        return WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: replySocket)
    }

    nonisolated static func makeAppleTalkToolDatagramIO(
        spec: AppleTalkToolTransportSpec,
        socket: UInt8,
        preferredNode: UInt8? = nil
    ) -> any AppleTalkDatagramIO {
        _ = preferredNode
        if case .aurp(let peerHost, let peerPort, let localPort) = spec {
            return AURPTunnelService(
                peerHost: peerHost,
                peerPort: peerPort,
                localPort: localPort,
                link: WASIAURPUDPWireLink(
                    peerHost: peerHost,
                    peerPort: peerPort,
                    localPort: localPort
                )
            )
        }
        return WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: socket)
    }

    /// Builds WASI-compatible router ports when `AppleTalkRouter` starts in the browser,
    /// bridging `wasm0` onto `WASIVirtualEnvironment` and `aurp://` ports onto `WASIAURPUDPWireLink`.
    nonisolated static func makeCustomRouterPorts(
        for configs: [RouterPortConfig]
    ) -> [any RouterPort]? {
        var built: [any RouterPort] = []
        for cfg in configs {
            switch cfg.kind {
            case .etherTalk:
                let routerMAC = WASIVirtualEnvironment.routerVirtualMAC
                let (_, tapDevice) = WASIVirtualEnvironment.attachRouterFrameTap(
                    mac: routerMAC,
                    capacity: 1024
                )
                built.append(EtherTalkRouterPort(
                    config: cfg,
                    device: tapDevice,
                    mac: routerMAC,
                    probeCount: 2,
                    probeInterval: .milliseconds(10),
                    aarpTimeout: .milliseconds(120)
                ))
            case .aurp:
                let parsed = AURPConstants.parseSpec(cfg.interface)
                let link = WASIAURPUDPWireLink(
                    peerHost: parsed?.peerHost ?? cfg.interface,
                    peerPort: parsed?.peerPort ?? AURPConstants.defaultPort,
                    localPort: cfg.localPort
                )
                built.append(AURPRouterPort(config: cfg, link: link, passiveOnly: cfg.passiveOnly))
            case .udpEthernet, .ltoUDP, .tashTalk:
                // `AppleTalkRouterService.start` refuses these (`routerPortProblem`).
                break
            case .p2p, .arap:
                // Attached to the running router later.
                break
            }
        }
        return built
    }

    /// Opens an AURP exterior-router tunnel over `WASIAURPUDPWireLink` and returns its
    /// `AppleTalkDatagramIO` + acquired local address.
    private nonisolated static func openWASIAURPDatagramIO(
        specString: String,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        guard let parsed = AURPConstants.parseSpec(specString) else {
            throw AURPError.resolutionFailed(specString)
        }
        try WASINetworkAddressGuard.validate(parsed.peerHost)
        let tunnel = AURPTunnelService(
            peerHost: parsed.peerHost,
            peerPort: parsed.peerPort,
            localPort: parsed.localPort,
            link: WASIAURPUDPWireLink(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
        )
        try await tunnel.open(interface: specString, promiscuous: true)
        let acquired = await tunnel.acquiredLocalAddress()
            ?? AppleTalkAddress(network: AURPConstants.defaultLocalNetwork, node: AURPConstants.defaultLocalNode, socket: replySocket)
        let effectiveSocket = acquired.socket != 0 ? acquired.socket : replySocket
        return (tunnel, AppleTalkAddress(network: acquired.network, node: acquired.node, socket: effectiveSocket))
    }

    /// Opens a live multiplexed DDP socket on `WASIVirtualEnvironment.node` (`wasm0`), ensuring
    /// the virtual EtherTalk Phase 2 node has completed AARP address acquisition and returning
    /// the dynamically bound socket address (honoring `replySocket == 0` dynamic allocation).
    private nonisolated static func openWASINodeDatagramIO(
        interface: String,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        let nodeAddr = try await WASIVirtualEnvironment.node.start()
        let preferred: UInt8? = replySocket == 0 ? nil : replySocket
        let io = WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: preferred)
        try await io.open(interface: interface, promiscuous: true)
        let localAddr: AppleTalkAddress
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            let effectiveSocket = acquired.socket != 0 ? acquired.socket : replySocket
            localAddr = AppleTalkAddress(
                network: acquired.network,
                node: acquired.node,
                socket: effectiveSocket
            )
        } else {
            localAddr = AppleTalkAddress(
                network: nodeAddr.network,
                node: nodeAddr.node,
                socket: replySocket
            )
        }
        return (io, localAddr)
    }

    nonisolated static func openRemoteAppleScriptDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        _ = useXPC
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(AURPConstants.interfacePrefix) {
            return try await openWASIAURPDatagramIO(specString: trimmed, replySocket: replySocket)
        }
        let effective = (trimmed.isEmpty || trimmed == "(none)") ? "wasm0" : trimmed
        guard effective == "wasm0" else {
            throw AppleScriptError.transportError(
                message: "Remote AppleScript over \(effective) requires the native desktop app; AppleTalk (wasm0), AURP, and eppc:// targets work directly in the browser."
            )
        }
        return try await openWASINodeDatagramIO(interface: effective, replySocket: replySocket)
    }

    nonisolated static func openEPPCByteStream(
        host: String,
        port: UInt16
    ) async throws -> any EPPCByteStream {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        return try await WASIEPPCByteStream.connect(host: host, port: port, timeout: .seconds(5))
    }

    nonisolated static func loadLocalANACopyItem(
        fromLocalPath path: String,
        unwrapArchives: Bool
    ) async throws -> ANACopyItem {
        try ANACopyItemLoader.load(fromLocalPath: path, unwrapArchives: unwrapArchives)
    }

    /// Discovers Apple Network Assistant / ARD 1.x workstations over virtual UDP port `3283`
    /// (`10.0.2.255:3283`) on the in-browser virtual TCP/IP LAN using authentic `0x15` → `0x06`
    /// NetCommander probes (`ARD Agent` `Handler_0x15 @ 0x0003a0f4`).
    nonisolated static func discoverANAUDPClients(timeout: Duration) async -> [ANAClientEndpoint]? {
        let sock: WASIVNetUDPSocket
        if let staticSock = try? WASIVNetUDPSocket.open(port: ANAConstants.udpPort) {
            sock = staticSock
        } else if let ephemeral = try? WASIVNetUDPSocket.open(port: 0) {
            sock = ephemeral
        } else {
            return nil
        }
        defer { sock.close() }

        let probe = ANADatagram(
            handlerID: ANAOpcodes.discoveryProbe,
            payload: ANAWireCodec.encodeDiscoveryProbe(immediate: true)
        )
        guard let wire = try? ANAWireCodec.encodeDatagram(
            probe,
            maxPayloadSize: ANAConstants.maxUDPPayloadSize
        ) else {
            return nil
        }
        sock.send(to: "10.0.2.255", port: ANAConstants.udpPort, data: wire)

        let deadline = ContinuousClock.now + timeout

        return await withTaskGroup(of: [ANAClientEndpoint]?.self) { group in
            group.addTask {
                var resultsByKey: [String: ANAClientEndpoint] = [:]
                for await dg in sock.incoming {
                    guard ContinuousClock.now < deadline else { break }
                    guard !dg.sourceHost.isEmpty else { continue }
                    guard let parsed = try? ANAWireCodec.decodeDatagram(dg.data) else { continue }

                    let replyPayload: Data?
                    if parsed.handlerID == ANAOpcodes.discoveryReply {
                        replyPayload = parsed.payload
                    } else if parsed.handlerID == ANAOpcodes.rpcReply,
                              let rpc = try? ANAWireCodec.decodeRPCReply(parsed.payload),
                              rpc.echoedOpcode == ANAOpcodes.discoveryProbe {
                        replyPayload = rpc.body
                    } else {
                        replyPayload = nil
                    }

                    let srcPort = dg.sourcePort == 0 ? ANAConstants.udpPort : dg.sourcePort
                    let displayName: String
                    if let body = replyPayload,
                       let disc = try? ANAWireCodec.decodeDiscoveryReply(body),
                       !disc.computerName.isEmpty {
                        displayName = disc.computerName
                    } else if replyPayload != nil {
                        displayName = dg.sourceHost
                    } else {
                        continue
                    }

                    let key = "\(dg.sourceHost):\(srcPort)"
                    resultsByKey[key] = ANAClientEndpoint(
                        name: displayName,
                        host: dg.sourceHost,
                        port: srcPort
                    )
                }
                return resultsByKey.values.sorted { $0.name.lowercased() < $1.name.lowercased() }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                sock.close()
                return nil
            }
            var collected: [ANAClientEndpoint] = []
            for await batch in group {
                if let batch { collected = batch }
            }
            return collected
        }
    }

    /// Polls an ANA UDP client's `0x14` → `0x01` (226 B) workstation status on `host:port`
    /// over `WASIANAUDPTransport` (`ARD Agent` `Handler_0x14 @ 0x00009f88`).
    nonisolated static func pollANAUDPStatus(
        host: String,
        port: UInt16,
        timeout: Duration
    ) async -> ANAWorkstationStatus? {
        guard WASINetworkAddressGuard.rejectionMessage(for: host) == nil else {
            return nil
        }
        guard let transport = try? WASIANAUDPTransport(remoteHost: host, remotePort: port) else {
            return nil
        }
        return await withCleanup({ await transport.close() }) {
            return try? await ANAClient.pollStatus(over: transport, timeout: timeout)
        }
    }

    /// Connects and authenticates to an ANA 4.0 / ARD 1.0–1.2 workstation over virtual UDP
    /// port `3283` (`10.0.2.0/24` guests or Wisp UDP) using ``WASIANAUDPTransport``.
    nonisolated static func connectANAUDP(
        host: String,
        port: UInt16,
        name: String,
        username: String,
        password: String,
        adminName: String,
        requestTimeout: Duration
    ) async throws -> ANASession {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw ANAClientError.transportError(reason)
        }
        let transport = try WASIANAUDPTransport(remoteHost: host, remotePort: port)
        let endpoint = ANAClientEndpoint(name: name.isEmpty ? host : name, host: host, port: port)
        return try await ANAClient.connect(
            to: endpoint,
            over: transport,
            username: username,
            password: password,
            adminName: adminName,
            requestTimeout: requestTimeout
        )
    }

    nonisolated static func makeANADatagramIO(
        interface: String,
        useHelper: Bool,
        localSocket: UInt8
    ) throws -> (io: any AppleTalkDatagramIO, openSpec: String, displayIface: String) {
        _ = useHelper
        if interface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(interface) {
            if let reason = WASINetworkAddressGuard.rejectionMessage(for: parsed.peerHost) {
                throw ANAClientError.transportError(reason)
            }
            let spec = AURPConstants.interfaceString(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
            let tunnel = AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort,
                link: WASIAURPUDPWireLink(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort
                )
            )
            return (tunnel, spec, spec)
        }
        let effective = interface.isEmpty ? "wasm0" : interface
        guard effective == "wasm0" else {
            throw ANAClientError.transportError("Desktop app required for \(effective).")
        }
        return (WASIVirtualEnvironment.makeNodeDatagramIO(preferredSocket: localSocket), effective, effective)
    }

    /// Lists Program Linking (`eppc://`) ports on `host:port` over virtual TCP (`TCP 3031`)
    /// using the verified ``EPPCClient`` (`'PPCT'` 12-byte handshake, COBS-ZPE + 20-byte trailer,
    /// two-message `'LPRT'` / `'LRSP'`).
    nonisolated static func listEPPCPorts(host: String, port: UInt16) async throws -> [PortInfoRec] {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        let stream = try await WASIEPPCByteStream.connect(host: host, port: port)
        let client = try await EPPCClient.connect(stream: stream)
        return try await withCleanup({ await client.close() }) {
            return try await client.listPorts()
        }
    }

    /// Fetches live `'aete'` scripting dictionaries from a remote `eppc://` application over
    /// virtual TCP (`TCP 3031`) using ``EPPCClient``.
    nonisolated static func fetchEPPCAETEDictionaries(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth
    ) async throws -> [AETEDictionary] {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        let stream = try await WASIEPPCByteStream.connect(host: host, port: port)
        let client = try await EPPCClient.connect(stream: stream)
        return try await withCleanup({ await client.close() }) {
            try await client.startSession(targetPort: targetPort, auth: auth)
            guard let reply = try await client.sendAppleEvent(.getAETE(), expectReply: true) else {
                return []
            }
            if let errn = reply.errorNumber, errn != 0 {
                throw PPCError.appleEventError(code: errn, message: reply.errorString)
            }
            return try AETEDecoder.decodeFromReply(reply)
        }
    }

    /// Executes an authenticated Mac OS 9 `eppc://` AppleEvent over virtual TCP (`TCP 3031`)
    /// using ``EPPCClient`` (12-byte `'PPCT'` handshake, PBKDF2-DES auth, chained 16-byte-inner
    /// HMAC-SHA1 COBS-ZPE framing, and `'timo'` reply gating).
    nonisolated static func sendEPPCAppleEvent(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        event: PPCToolbox.AppleEvent
    ) async throws -> PPCToolbox.AppleEvent? {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        let stream = try await WASIEPPCByteStream.connect(host: host, port: port)
        let client = try await EPPCClient.connect(stream: stream)
        return try await withCleanup({ await client.close() }) {
            try await client.startSession(targetPort: targetPort, auth: auth)
            return try await client.sendAppleEvent(event, expectReply: true)
        }
    }

    nonisolated static func pullEPPCClipboard(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        requestedType: AEFourCC? = nil
    ) async throws -> MacClipboardContent {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        let stream = try await WASIEPPCByteStream.connect(host: host, port: port)
        let client = try await EPPCClient.connect(stream: stream)
        return try await withCleanup({ await client.close() }) {
            try await client.startSession(targetPort: targetPort, auth: auth)
            return try await client.getClipboard(requestedType: requestedType)
        }
    }

    nonisolated static func pushEPPCClipboard(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        content: MacClipboardContent,
        preferImage: Bool = false
    ) async throws {
        if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
            throw PPCError.protocolError(reason)
        }
        let stream = try await WASIEPPCByteStream.connect(host: host, port: port)
        let client = try await EPPCClient.connect(stream: stream)
        try await withCleanup({ await client.close() }) {
            try await client.startSession(targetPort: targetPort, auth: auth)
            try await client.setClipboard(content, preferImage: preferImage)
        }
    }

    nonisolated static func openPPCDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (any AppleTalkDatagramIO, AppleTalkAddress) {
        _ = useXPC
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix(AURPConstants.interfacePrefix) {
            return try await openWASIAURPDatagramIO(specString: trimmed, replySocket: replySocket)
        }
        let effective = (trimmed.isEmpty || trimmed == "(none)") ? "wasm0" : trimmed
        guard effective == "wasm0" else {
            throw PPCError.protocolError("Program Linking over \(effective) requires the native desktop app.")
        }
        let opened = try await openWASINodeDatagramIO(interface: effective, replySocket: replySocket)
        return (opened.io, opened.localAddress)
    }

    nonisolated static func discoverTimbuktuAppleTalkHosts(
        interfaces: [(interface: String, useXPC: Bool)],
        zone: String
    ) async -> [TimbuktuEndpoint] {
        guard interfaces.isEmpty || interfaces.contains(where: { $0.interface == "wasm0" }) else {
            return []
        }
        let targetZone = zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : zone
        do {
            _ = try await WASIVirtualEnvironment.node.start()
            return try await TimbuktuClient.discoverHosts(
                on: WASIVirtualEnvironment.node,
                zone: targetZone,
                interface: "wasm0",
                timeout: .seconds(1)
            )
        } catch {
            return []
        }
    }

    nonisolated static func makeTimbuktuTransportProvider(
        for endpoint: TimbuktuEndpoint,
        useXPC: Bool
    ) async throws -> (any TimbuktuTransportProvider, @Sendable () async -> Void) {
        switch endpoint.address {
        case .ip(let host, let port):
            if let reason = WASINetworkAddressGuard.rejectionMessage(for: host) {
                throw NSError(
                    domain: "TimbuktuService",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: reason]
                )
            }
            return (WASITimbuktuTCPTransportProvider(host: host, udpPort: port), {})
        case .appleTalk(let addr):
            let iface = endpoint.interface.isEmpty ? "wasm0" : endpoint.interface
            if iface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
               let parsed = AURPConstants.parseSpec(iface) {
                if let reason = WASINetworkAddressGuard.rejectionMessage(for: parsed.peerHost) {
                    throw NSError(
                        domain: "TimbuktuService",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: reason]
                    )
                }
                let tunnel = AURPTunnelService(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parsed.localPort,
                    link: WASIAURPUDPWireLink(
                        peerHost: parsed.peerHost,
                        peerPort: parsed.peerPort,
                        localPort: parsed.localPort
                    )
                )
                try await tunnel.open(interface: iface, promiscuous: true)
                let provider = TimbuktuAppleTalkIOTransportProvider(
                    io: tunnel,
                    localSocket: 0x9C,
                    hostAddress: addr
                )
                return (provider, { await tunnel.close() })
            }
            guard iface == "wasm0" else {
                throw NSError(
                    domain: "TimbuktuService",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Timbuktu on \(iface) requires the native desktop app."]
                )
            }
            _ = try await WASIVirtualEnvironment.node.start()
            let provider = TimbuktuAppleTalkTransportProvider(
                node: WASIVirtualEnvironment.node,
                hostAddress: addr
            )
            // Keep the shared virtual EtherTalk Phase 2 node alive across sessions;
            // `TimbuktuAppleTalkTransportProvider` owns and closes its per-call sockets.
            return (provider, {})
        }
    }
}

#endif
