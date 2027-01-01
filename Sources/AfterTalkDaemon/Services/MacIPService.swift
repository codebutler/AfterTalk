// MacIPService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPSession
import MacIPGateway

/// The gateway that gives AppleTalk-only Macs TCP/IP.
final class MacIPService: ManagedService {
    static let kind = DaemonServiceKind.macip

    let id: String
    private let gateway: MacIPGateways

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parseMacIP(
            start.config, serviceHostPorts: await start.supervisor.macServicePorts()
        )
        let mode: RuntimeMode = start.options.useXPC ? .xpc : .standalone
        let gateway = MacIPGateways(
            on: try start.networks(parsed.transportSpec), configuration: parsed.config,
            openPort: { try await LANPorts.open($0, mode: mode) }
        )
        parts.add { await gateway.stop() }
        try await gateway.start()
        id = start.id
        self.gateway = gateway
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeMacIPSnapshot(await gateway.snapshot(), serviceID: id)
    }
}

#endif
