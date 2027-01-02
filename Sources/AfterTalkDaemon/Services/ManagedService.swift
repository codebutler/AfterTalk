// ManagedService.swift
// AfterTalkDaemon
//
// What every service of the daemon has in common. To add a service, write a type that conforms to
// `ManagedService` in a file of this folder and add it to `managedServiceTypes`.

#if !os(WASI)

import AFPSession
import AppleTalkCore
import Foundation
import Shared
import Utilities

/// Every kind of service that ``DaemonSupervisor`` runs.
let managedServiceTypes: [any ManagedService.Type] = [
    AFPServerService.self,
    PrintServerService.self,
    AirPrintBridgeService.self,
    RouterService.self,
    P2PService.self,
    BackupService.self,
    NetBootService.self,
    RetroProxyService.self,
    MacIPService.self,
    ARAPService.self,
    TimeServerService.self,
    ChatService.self,
    PacketMonitorService.self,
]

/// A running service.
///
/// Nothing here stops one: `init` tells ``ServiceParts`` how to stop each part of it, and the
/// supervisor runs these steps when the service is stopped and when `init` fails halfway.
protocol ManagedService: AnyObject, Sendable {
    static var kind: DaemonServiceKind { get }
    /// Names besides ``kind`` that a client may start this service with.
    static var otherNames: [String] { get }

    /// The ports that a service with this configuration listens on for classic Macs. Empty for a
    /// port that is chosen at start and for a configuration that is not valid.
    static func macPorts(in config: [String: DaemonValue]) -> [UInt16]

    /// The parameters of an action that name a file to send or a folder to save in. For a client on another computer
    /// they must be in a folder that it may use.
    static var fileParameters: [String] { get }

    /// The folder that an action uses when none was named, by its parameter. It must be one that the client may use too.
    static func defaultFolders(for action: String) -> [String: String]

    /// Runs an action that needs no running service, also when ``perform(_:)`` of a running one does
    /// not know it. Nil if there is no such action.
    static func performWithoutService(_ action: ServiceAction) async throws -> DaemonValue?

    /// Starts the service.
    init(_ start: ServiceStart, parts: inout ServiceParts) async throws

    var id: String { get }

    /// Settings that a restart needs besides those that the service was started with.
    var restartSettings: [String: DaemonValue] { get }

    /// The ports that the service listens on for classic Macs.
    var macPorts: [UInt16] { get async }

    func status() async -> DaemonValue

    /// Runs an action. Nil if there is no such action.
    func perform(_ action: ServiceAction) async throws -> DaemonValue?
}

extension ManagedService {
    static var otherNames: [String] { [] }
    static func macPorts(in config: [String: DaemonValue]) -> [UInt16] { [] }
    static var fileParameters: [String] { [] }
    static func defaultFolders(for action: String) -> [String: String] { [:] }
    static func performWithoutService(_ action: ServiceAction) async throws -> DaemonValue? { nil }

    var restartSettings: [String: DaemonValue] { [:] }
    var macPorts: [UInt16] { get async { [] } }
    func perform(_ action: ServiceAction) async throws -> DaemonValue? { nil }

    /// The answer to an action: `fields` and the ID of the service.
    func answer(_ fields: [String: DaemonValue]) -> DaemonValue {
        .object(fields.merging(["service_id": .string(id)]) { field, _ in field })
    }
}

/// A service that can warn its users before it stops.
protocol WarningService: ManagedService {
    /// Warns the users and stops when `grace` is over.
    ///
    /// - Returns: False if someone cancelled this meanwhile.
    func stop(grace: Duration, message: String?) async -> Bool
}

/// An action for a service, with its parameters.
struct ServiceAction: Sendable {
    /// In lower case.
    let name: String
    var params: [String: DaemonValue]
    /// Where the passwords named in ``params`` may come from.
    let secrets: ServiceSecretSource
}

/// How to stop the parts of a service, in the order in which they started.
struct ServiceParts: Sendable {
    private var steps: [@Sendable () async -> Void] = []

    /// Adds a part. Call this before the part starts if a failed start can leave something open.
    mutating func add(stop: @escaping @Sendable () async -> Void) {
        steps.append(stop)
    }

    /// Stops all parts, the last one first.
    func stop() async {
        for step in steps.reversed() { await step() }
    }
}

/// The network that services use when their settings name none: that of `daemon.json`, or of the
/// command line.
public struct NetworkDefaults: Equatable, Sendable {
    public var interface: String?
    public var transportType: String?
    public var receiveInterface: String?

    /// The network that `spec` leads to. Nil for all networks of this computer.
    func transport(for spec: DaemonTransportSpec?) throws -> NetworkTransport? {
        let isNamed = spec.map { $0 != DaemonTransportSpec() } ?? false
        guard isNamed || self != NetworkDefaults() else { return nil }
        return try oneTransport(for: spec)
    }

    /// The same, but Ethernet when nothing names a network.
    func oneTransport(for spec: DaemonTransportSpec?) throws -> NetworkTransport {
        try (spec ?? DaemonTransportSpec()).resolveNetworkTransport(
            defaultInterface: interface, defaultTransportType: transportType
        ).transport
    }
}

/// The networks that a service asked for, to tell whether other ``NetworkDefaults`` move it.
final class NetworkUse: Sendable {
    private struct State {
        var specs: [DaemonTransportSpec?] = []
        var usesReceiveInterface = false
    }

    private let state = Locked(State())

    func add(_ spec: DaemonTransportSpec?) { state.withLock { $0.specs.append(spec) } }
    /// For a service that opens its connections by itself.
    func addReceiveInterface() { state.withLock { $0.usesReceiveInterface = true } }

    func differs(between old: NetworkDefaults, and new: NetworkDefaults) -> Bool {
        guard old != new else { return false }
        let (specs, usesReceiveInterface) = state.withLock { ($0.specs, $0.usesReceiveInterface) }
        if old.receiveInterface != new.receiveInterface, usesReceiveInterface || !specs.isEmpty { return true }
        // Nil for settings that do not work, and `.some(nil)` for all networks.
        func network(_ defaults: NetworkDefaults, _ spec: DaemonTransportSpec?) -> NetworkTransport?? {
            do { return .some(try defaults.transport(for: spec)) } catch { return nil }
        }
        return specs.contains { network(old, $0) != network(new, $0) }
    }
}

/// What a service needs to start.
struct ServiceStart: Sendable {
    let id: String
    /// The name that the client asked for, in lower case: ``ManagedService/kind`` or one of
    /// ``ManagedService/otherNames``.
    let name: String
    let config: [String: DaemonValue]
    /// `host_name` in `daemon.json`, or the system's name for this computer.
    let computerName: String
    let secrets: ServiceSecretSource
    let options: DaemonSupervisorOptions
    let defaults: NetworkDefaults
    /// Remembers the networks that the service asks for.
    let networkUse: NetworkUse
    /// The files that no client may read or change (``DaemonPrivateFiles``).
    let privatePaths: @Sendable () async -> [String]
    /// For what depends on other services. A service must not keep it: the supervisor keeps the service.
    let supervisor: DaemonSupervisor
    let daemonNetworks: DaemonNetworks
    let packets: PacketBuffer
    let peers: DaemonPeers
    /// Tells clients that a service or resource changed.
    let changed: @Sendable (String) async -> Void

    /// The AppleTalk network that `spec` names, or the daemon's default one. All networks of this computer
    /// when neither names any.
    func networks(_ spec: DaemonTransportSpec?) throws -> AppleTalkNetworks {
        networkUse.add(spec)
        guard let transport = try defaults.transport(for: spec) else {
            return try daemonNetworks.networks(nil, receiveInterface: nil)
        }
        return try daemonNetworks.networks(transport, receiveInterface: defaults.receiveInterface)
    }

    /// Opens the AppleTalk network that `spec` names, or the daemon's default one, and adds it to
    /// `parts`.
    func openAppleTalk(
        _ spec: DaemonTransportSpec?, socket: UInt8, isServerNode: Bool = false, parts: inout ServiceParts
    ) async throws -> OpenedAppleTalkIO {
        // It runs on one network only, so it always needs a name for it.
        networkUse.add(spec ?? DaemonTransportSpec())
        let transport = try defaults.oneTransport(for: spec)
        let network = try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: options.useXPC ? .xpc : .standalone,
            replySocket: socket,
            receiveInterface: defaults.receiveInterface,
            isServerNode: isServerNode,
            preferredNode: nil,
            promiscuous: true
        )
        parts.add { await network.io.close() }
        return network
    }
}

#endif
