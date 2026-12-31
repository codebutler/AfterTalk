// ARAPService.swift
// AfterTalkDaemon

#if !os(WASI)

import AppleTalkCore
import AppleTalkRouter
import ARAPServer

/// The dial-in server for Apple Remote Access and PPP.
final class ARAPService: ManagedService {
    static let kind = DaemonServiceKind.arap

    let id: String
    private let server: ARAPServer

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parseARAP(
            start.config, secrets: start.secrets, serviceHostPorts: await start.supervisor.macServicePorts()
        )
        let server: ARAPServer
        if let routerID = parsed.routerServiceID,
           let router = await start.supervisor.runningService(routerID) as? RouterService {
            server = ARAPServer(configuration: parsed.config, router: router.router)
        } else if !parsed.bridgePortSpecs.isEmpty {
            server = ARAPServer(
                configuration: parsed.config, bridgePorts: try parsed.bridgePortSpecs.map(Self.makeBridgePort)
            )
        } else {
            server = ARAPServer(configuration: parsed.config)
        }
        parts.add { await server.stop() }
        try await server.start()
        id = start.id
        self.server = server
    }

    private static func makeBridgePort(_ spec: String) throws -> any RouterPort {
        let config = try RouterPortConfig.parseCLISpec(spec)
        switch config.kind {
        case .etherTalk: return EtherTalkRouterPort(config: config)
        case .udpEthernet: return UDPEthernetRouterPort(config: config)
        case .ltoUDP: return LToUDPRouterPort(config: config)
        case .tashTalk: return TashTalkRouterPort(config: config)
        case .aurp: return AURPRouterPort(config: config, passiveOnly: config.passiveOnly)
        case .p2p, .arap:
            throw DaemonError.invalidArgument(
                "ARAP bridge_ports entry '\(spec)' must be an EtherTalk, UDP Ethernet, LToUDP, TashTalk, or AURP port."
            )
        }
    }

    func status() async -> DaemonValue {
        DaemonServiceSnapshots.encodeARAPSnapshot(await server.snapshot(), serviceID: id)
    }

    func perform(_ action: ServiceAction) async throws -> DaemonValue? {
        guard action.name == "disconnect_client" else { return nil }
        guard let clientID = action.params["client_id"]?.stringValue, !clientID.isEmpty else {
            throw DaemonError.invalidArgument("'client_id' is required for ARAP disconnect_client.")
        }
        let message = action.params["message"]?.stringValue ?? "Disconnected by administrator."
        let disconnected = await server.disconnectClient(id: clientID, message: message)
        return answer(["client_id": .string(clientID), "disconnected": .bool(disconnected)])
    }

    static func performWithoutService(_ action: ServiceAction) async throws -> DaemonValue? {
        guard action.name == "list_serial_ports" else { return nil }
        let ports = SerialPortDiscovery.availableDevices().map { port -> DaemonValue in
            .object(["path": .string(port.path), "name": .string(port.name), "kind": .string(port.kind.rawValue)])
        }
        return .object(["count": .int(ports.count), "serial_ports": .array(ports)])
    }
}

#endif
