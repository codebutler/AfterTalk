// PlatformBridgeTransports+Native.swift
// AfterTalkGUI
//
// Native AppleTalk transport factories (matched by `WASI/Backends/PlatformBridgeTransports+WASI.swift`).

#if !os(WASI)

import Foundation
import AFPProtocol
import AFPSession
import AfterTalkClient
import AfterTalkMCP
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import AppleTalkRouter
import Logging
import PPCToolbox
import TimbuktuProtocol
import Utilities

extension RuntimeMode {
    /// The macOS helper when `useXPC` asks for it. Other systems have no helper.
    init(useXPC: Bool) {
        #if os(macOS)
        self = useXPC ? .xpc : .standalone
        #else
        self = .standalone
        #endif
    }
}

// MARK: - PlatformBridge Transport Helpers (Native)

extension PlatformBridge {
    nonisolated static func evaluateTCPServerUAMCompatibility(
        supportedUAMs: [String]
    ) -> (compatible: Bool, reason: String?) {
        AFPServerProber.evaluateUAMCompatibility(supportedUAMs, transportKind: .tcp)
    }

    /// Creates the connection to the AppleTalk network that `interface` names, without opening it.
    nonisolated static func makeAppleTalkIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8,
        isServerNode: Bool = false
    ) throws -> ConstructedAppleTalkIO {
        try AppleTalkDatagramOpener.make(
            transport: AppleTalkDatagramOpener.resolveTransport(interface: interface),
            mode: RuntimeMode(useXPC: useXPC),
            replySocket: replySocket,
            isServerNode: isServerNode
        )
    }

    /// Opens the AppleTalk network that `interface` names, with an address for this computer.
    private nonisolated static func openAppleTalkNode(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        let (opened, address) = try await AppleTalkDatagramOpener.openNode(
            transport: AppleTalkDatagramOpener.resolveTransport(interface: interface),
            mode: RuntimeMode(useXPC: useXPC),
            replySocket: replySocket
        )
        return (opened.io, address)
    }

    nonisolated static func makeOptionalAppleTalkDatagramIO(
        interface: String,
        replySocket: UInt8,
        useXPC: Bool
    ) -> (any AppleTalkDatagramIO)? {
        try? makeAppleTalkIO(interface: interface, useXPC: useXPC, replySocket: replySocket).io
    }

    nonisolated static func makeAppleTalkToolDatagramIO(
        spec: AppleTalkToolTransportSpec,
        socket: UInt8,
        preferredNode: UInt8? = nil
    ) -> any AppleTalkDatagramIO {
        let useXPC = if case .etherTalk(_, true) = spec { true } else { false }
        return (try? AppleTalkDatagramOpener.make(
            transport: spec.networkTransport,
            mode: RuntimeMode(useXPC: useXPC),
            replySocket: socket,
            preferredNode: preferredNode
        ).io) ?? LocalAppleTalkService()
    }

    nonisolated static func openRemoteAppleScriptDatagramIO(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8
    ) async throws -> (io: any AppleTalkDatagramIO, localAddress: AppleTalkAddress) {
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "(none)" else {
            throw AppleScriptError.transportError(message: "No active AppleTalk interface is configured in Settings -> Network.")
        }
        return try await openAppleTalkNode(interface: trimmed, useXPC: useXPC, replySocket: replySocket)
    }

    nonisolated static func loadLocalANACopyItem(
        fromLocalPath path: String,
        unwrapArchives: Bool
    ) async throws -> ANACopyItem {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let loaded = try ANACopyItemLoader.load(
                        fromLocalPath: path,
                        unwrapArchives: unwrapArchives
                    )
                    cont.resume(returning: loaded)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    nonisolated static func discoverANAUDPClients(timeout: Duration) async -> [ANAClientEndpoint]? {
        guard let udpFound = try? await ANAClient.discoverUDPClients(timeout: timeout) else {
            return nil
        }
        return udpFound.map(\.endpoint)
    }

    nonisolated static func pollANAUDPStatus(
        host: String,
        port: UInt16,
        timeout: Duration
    ) async -> ANAWorkstationStatus? {
        try? await ANAClient.pollStatusUDP(host: host, port: port, timeout: timeout)
    }

    nonisolated static func connectANAUDP(
        host: String,
        port: UInt16,
        name: String,
        username: String,
        password: String,
        adminName: String,
        requestTimeout: Duration
    ) async throws -> ANASession {
        try await ANAClient.connectUDP(
            host: host,
            port: port,
            name: name,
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
        let built = try makeAppleTalkIO(interface: interface, useXPC: useHelper, replySocket: localSocket)
        return (built.io, built.openSpec, built.interface)
    }

    nonisolated static func openEPPCByteStream(
        host: String,
        port: UInt16
    ) async throws -> any EPPCByteStream {
        try await EPPCClient.openStream(host: host, port: port)
    }

    nonisolated static func makeCustomRouterPorts(
        for configs: [RouterPortConfig]
    ) -> [any RouterPort]? {
        _ = configs
        return nil
    }

    nonisolated static func listEPPCPorts(host: String, port: UInt16) async throws -> [PortInfoRec] {
        let client = try await EPPCClient.connect(host: host, port: port)
        return try await withCleanup({ await client.close() }) {
            return try await client.listPorts()
        }
    }

    nonisolated static func fetchEPPCAETEDictionaries(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth
    ) async throws -> [AETEDictionary] {
        let client = try await EPPCClient.connect(host: host, port: port)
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

    nonisolated static func sendEPPCAppleEvent(
        host: String,
        port: UInt16,
        targetPort: PPCPortRec,
        auth: PPCAuth,
        event: PPCToolbox.AppleEvent
    ) async throws -> PPCToolbox.AppleEvent? {
        let client = try await EPPCClient.connect(host: host, port: port)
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
        let client = try await EPPCClient.connect(host: host, port: port)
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
        let client = try await EPPCClient.connect(host: host, port: port)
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
        let trimmed = interface.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "(none)" else {
            throw PPCError.protocolError("No active AppleTalk interface is configured in Settings.")
        }
        return try await openAppleTalkNode(interface: trimmed, useXPC: useXPC, replySocket: replySocket)
    }

    nonisolated static func discoverTimbuktuAppleTalkHosts(
        interfaces: [String],
        zone: String
    ) async -> [TimbuktuEndpoint] {
        var found: [TimbuktuEndpoint] = []
        for iface in interfaces {
            guard !Task.isCancelled else { break }
            do {
                let device = try await PlatformFactory.createRawEthernetDeviceAsync(
                    interface: iface,
                    promiscuous: true,
                    enableSNAPFilter: true
                )
                let mac = try PlatformFactory.macAddress(for: iface)
                let node = AppleTalkNode(device: device, mac: mac)
                defer {
                    node.close()
                    device.close()
                }
                _ = try await node.start()
                let discovered = try await TimbuktuClient.discoverHosts(
                    on: node,
                    zone: zone,
                    interface: iface,
                    timeout: .seconds(2)
                )
                found.append(contentsOf: discovered)
            } catch {
                // Continue scanning remaining interfaces
            }
        }
        return found
    }

    nonisolated static func makeTimbuktuTransportProvider(
        for endpoint: TimbuktuEndpoint
    ) async throws -> (any TimbuktuTransportProvider, @Sendable () async -> Void) {
        switch endpoint.address {
        case .ip(let host, let port):
            return (TimbuktuTCPIPTransportProvider(host: host, udpPort: port), {})
        case .appleTalk(let addr):
            let iface = endpoint.interface.isEmpty ? PlatformFactory.defaultEthernetInterface() ?? "en0" : endpoint.interface
            let device = try await PlatformFactory.createRawEthernetDeviceAsync(
                interface: iface,
                promiscuous: true,
                enableSNAPFilter: true
            )
            let mac = try PlatformFactory.macAddress(for: iface)
            let node = AppleTalkNode(device: device, mac: mac)
            do {
                _ = try await node.start()
                let provider = TimbuktuAppleTalkTransportProvider(node: node, hostAddress: addr)
                return (provider, {
                    node.close()
                    device.close()
                })
            } catch {
                node.close()
                device.close()
                throw error
            }
        }
    }
}

#endif
