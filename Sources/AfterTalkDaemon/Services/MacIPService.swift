// MacIPService.swift
// AfterTalkDaemon

#if !os(WASI)

import AFPSession
import MacIPGateway

/// The gateway that gives AppleTalk-only Macs TCP/IP.
final class MacIPService: ManagedService {
    static let kind = DaemonServiceKind.macip

    let id: String
    private let gateway: MacIPGateway

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parseMacIP(
            start.config, serviceHostPorts: await start.supervisor.macServicePorts()
        )
        let network = try await start.openAppleTalk(
            parsed.transportSpec, socket: parsed.config.socket, isServerNode: true, parts: &parts
        )
        let gateway = MacIPGateway(
            io: network.io, interface: network.interface, ownsIO: false, configuration: parsed.config
        )
        parts.add { await gateway.stop() }
        _ = try await gateway.start()
        id = start.id
        self.gateway = gateway
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeMacIPSnapshot(await gateway.snapshot(), serviceID: id)
    }
}

#endif
