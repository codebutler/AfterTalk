// StandaloneMCPBackend+Services.swift
// AfterTalkMCP
//
// Thin adapter delegating unified managed service lifecycle (`service_list`,
// `service_start`, `service_stop`, `service_status`, `service_action`) to
// `AfterTalkDaemon.DaemonSupervisor` (the single source of truth shared with
// `aft daemon`).

#if !os(WASI)
import Foundation
public import MCP
import AfterTalkDaemon
import AppleTalkP2P

extension StandaloneMCPBackend {

    // MARK: - Unified Service Lifecycle (`service_*`)

    /// The rules for settings that the client sends. A client of the daemon is on another computer.
    private var secretSource: ServiceSecretSource {
        get async {
            configuration.isRemoteTunnel ? .remoteClient : .mcpClient(credentialStore: await daemonSupervisor.credentialStore)
        }
    }

    public func listServices(kind: String?) async -> Value {
        await daemonSupervisor.listServices(kind: kind).toMCPValue()
    }

    public func startService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value {
        guard !isShuttingDown else {
            throw AfterTalkMCPError.operationFailed("Backend is shutting down.")
        }
        let daemonCfg = config?.mapValues(DaemonValue.fromMCPValue)
        do {
            let started = try await daemonSupervisor.startService(
                kind: kind,
                config: daemonCfg,
                serviceID: serviceID,
                secrets: await secretSource
            )
            if isShuttingDown {
                if let sid = started["service_id"]?.stringValue {
                    _ = try? await daemonSupervisor.stopService(serviceID: sid, graceSeconds: 0, message: nil)
                }
                throw AfterTalkMCPError.operationFailed("Backend is shutting down.")
            }
            if kind == "p2p", p2pStarted {
                // The service has a node of its own. Nobody could stop this one any more.
                p2pDesiredEnabled = false
                p2pStarted = false
                await p2pManager?.stop()
            }
            return started.toMCPValue()
        } catch {
            throw mapDaemonErrorToMCP(error)
        }
    }

    public func stopService(serviceID: String, graceSeconds: Int?, message: String?) async throws -> Value {
        do {
            return try await daemonSupervisor.stopService(
                serviceID: serviceID,
                graceSeconds: graceSeconds,
                message: message
            ).toMCPValue()
        } catch {
            throw mapDaemonErrorToMCP(error)
        }
    }

    public func serviceStatus(serviceID: String) async throws -> Value {
        do {
            return try await daemonSupervisor.serviceStatus(serviceID: serviceID).toMCPValue()
        } catch {
            throw mapDaemonErrorToMCP(error)
        }
    }

    public func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value {
        let daemonParams = params?.mapValues(DaemonValue.fromMCPValue)
        do {
            return try await daemonSupervisor.serviceAction(
                serviceID: serviceID,
                action: action,
                params: daemonParams,
                secrets: await secretSource
            ).toMCPValue()
        } catch {
            throw mapDaemonErrorToMCP(error)
        }
    }
}
#endif
