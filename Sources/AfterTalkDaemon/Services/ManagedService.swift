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
    let params: [String: DaemonValue]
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

/// What a service needs to start.
struct ServiceStart: Sendable {
    let id: String
    /// The name that the client asked for, in lower case: ``ManagedService/kind`` or one of
    /// ``ManagedService/otherNames``.
    let name: String
    let config: [String: DaemonValue]
    let secrets: ServiceSecretSource
    let options: DaemonSupervisorOptions
    let defaultInterface: String?
    let defaultTransportType: String?
    let defaultReceiveInterface: String?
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
        let isNamed = spec.map { $0 != DaemonTransportSpec() } ?? false
        guard isNamed || defaultInterface != nil || defaultTransportType != nil
            || defaultReceiveInterface != nil else {
            return try daemonNetworks.networks(nil, receiveInterface: nil)
        }
        let transport = try (spec ?? DaemonTransportSpec()).resolveNetworkTransport(
            defaultInterface: defaultInterface, defaultTransportType: defaultTransportType
        ).transport
        return try daemonNetworks.networks(transport, receiveInterface: defaultReceiveInterface)
    }

    /// Opens the AppleTalk network that `spec` names, or the daemon's default one, and adds it to
    /// `parts`.
    func openAppleTalk(
        _ spec: DaemonTransportSpec?, socket: UInt8, isServerNode: Bool = false, parts: inout ServiceParts
    ) async throws -> OpenedAppleTalkIO {
        let transport = try (spec ?? DaemonTransportSpec()).resolveNetworkTransport(
            defaultInterface: defaultInterface,
            defaultTransportType: defaultTransportType
        ).transport
        let network = try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: options.useXPC ? .xpc : .standalone,
            replySocket: socket,
            receiveInterface: defaultReceiveInterface,
            isServerNode: isServerNode,
            preferredNode: nil,
            promiscuous: true
        )
        parts.add { await network.io.close() }
        return network
    }
}

#endif
