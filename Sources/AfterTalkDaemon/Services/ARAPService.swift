// ARAPService.swift
// AfterTalkDaemon

#if !os(WASI)

import AppleTalkCore
import AppleTalkRouter
import ARAPServer
import Logging
import Synchronization

/// The dial-in server for Apple Remote Access and PPP.
final class ARAPService: ManagedService {
    static let kind = DaemonServiceKind.arap

    let id: String
    /// The router service whose network callers join, if any.
    let routerServiceID: String?
    private let server: ARAPServer
    private let lastMove = Mutex<Task<Void, Never>?>(nil)

    init(_ start: ServiceStart, parts: inout ServiceParts) async throws {
        let parsed = try DaemonServiceConfigParser.parseARAP(
            start.config, secrets: start.secrets, serviceHostPorts: await start.supervisor.macServicePorts()
        )
        let server: ARAPServer
        if let routerID = parsed.routerServiceID {
            // A router that does not run yet is no error: `follow(_:)` is called when it starts.
            let router = try await start.supervisor.router(routerID)
            server = ARAPServer(configuration: parsed.config, router: router?.router)
            if router == nil {
                Logger(label: "com.codebutler.aftertalk.daemon.arap").warning(
                    "Router service '\(routerID)' does not run. Until it does, callers only reach each other."
                )
            }
        } else {
            server = ARAPServer(
                configuration: parsed.config, bridgePorts: try parsed.bridgePortSpecs.map(Self.makeBridgePort)
            )
        }
        parts.add { await server.stop() }
        try await server.start()
        id = start.id
        routerServiceID = parsed.routerServiceID
        self.server = server
    }

    /// Moves the callers to `router`, which has just started, or to a network of their own when their
    /// router is about to stop. They stay connected.
    func follow(_ router: AppleTalkRouter?) async {
        // One move at a time, in the order of the calls (`ARAPServer.attachRouter`).
        let move = lastMove.withLock { last in
            let previous = last
            let new = Task { [server] in
                await previous?.value
                await server.attachRouter(router)
            }
            last = new
            return new
        }
        await move.value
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
