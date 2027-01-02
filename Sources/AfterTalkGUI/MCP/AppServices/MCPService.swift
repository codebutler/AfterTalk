// MCPService.swift
// AfterTalkGUI
//
// The services of the app that AI assistants can see, start, stop and use. To add one, let its class conform to
// `MCPService` in a file of this folder.

import AfterTalkDaemon
import AfterTalkMCP
import MCP

/// A service that AI assistants can use with `service_start`, `service_status`, `service_action` and `service_stop`.
/// The answers have the same keys as the daemon's.
@MainActor
protocol MCPService: AnyObject, Sendable {
    /// The end of its service ID, such as "time_server".
    var mcpName: String { get }

    /// The kind of service that it is for the daemon, and for `service_start`.
    var mcpKind: String { get }

    /// Other names of its kind.
    var otherMCPKinds: [String] { get }

    /// Its name in `aftertalk://gui/state/services`.
    var mcpStateName: String { get }

    var isRunning: Bool { get }
    var errorMessage: String { get }

    /// Whether `service_start` has nothing left to do.
    var isOnForMCP: Bool { get }

    /// Whether `service_start` has to wait for it.
    var isStartingForMCP: Bool { get }

    /// Starts the service with the settings of the app.
    func startForMCP(in app: AppState)

    /// - Returns: Whether it stopped.
    func stopForMCP(graceSeconds: Int?, message: String?) async -> Bool

    /// What the daemon would answer for this service. Nil while it is off.
    func mcpStatus() async -> DaemonValue?

    /// Does what `service_action` asks for. Not on the main actor, because some actions read files.
    ///
    /// - Returns: The answer. Nil if the service has no such action.
    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value?
}

extension MCPService {
    var mcpID: String { "gui:\(mcpName)" }
    var otherMCPKinds: [String] { [] }
    var mcpStateName: String { mcpName }
    var isOnForMCP: Bool { isRunning }
    nonisolated func performMCPAction(_ call: MCPServiceCall) async throws -> MCP.Value? { nil }
}

extension MCPService where Self: AppService {
    var isStartingForMCP: Bool { isStarting }
}

extension MCPService where Self: ToolbarService {
    func startForMCP(in app: AppState) { start(in: app) }
    func stopForMCP(graceSeconds: Int?, message: String?) async -> Bool {
        stop(persistStop: true)
        return true
    }
}

/// One `service_action` for a service of the app.
struct MCPServiceCall: Sendable {
    let backend: GUIMCPBackend
    /// The ID that the assistant used, which can be one of its own.
    let serviceID: String
    /// The daemon's ID of the same kind of service.
    let kind: String
    let action: String
    let params: [String: MCP.Value]

    /// A text that the action can't do without.
    func text(_ field: String) throws -> String {
        guard let text = params[field]?.stringValue, !text.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'\(field)' is required for \(action).")
        }
        return text
    }

    func status() async throws -> MCP.Value { try await backend.serviceStatus(serviceID: serviceID) }

    /// Does the action without the app, for those that need no running service and so are the same everywhere.
    func performStandalone(with params: [String: MCP.Value]? = nil) async throws -> MCP.Value {
        try await backend.standalone.serviceAction(serviceID: kind, action: action, params: params ?? self.params)
    }
}

extension AppState {
    /// The services that AI assistants can use.
    var mcpServices: [any MCPService] { services.compactMap { $0 as? any MCPService } }
}
