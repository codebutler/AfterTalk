// MCPServerFactory.swift
// AfterTalkMCP
//
// Constructs fully configured official `modelcontextprotocol/swift-sdk` `Server`
// instances wired to an `AfterTalkMCPBackend`, optional `MCPApprovalStore`
// admission check, `MCPEventBus` resource subscriptions, tools, resources, and prompts.

#if !os(WASI)
import Foundation
import Logging
import MCP

/// Factory for creating configured `MCP.Server` instances backed by either
/// ``StandaloneMCPBackend`` or `AfterTalkGUI`'s `GUIMCPBackend`.
public enum MCPServerFactory {
    /// Creates an `MCP.Server` with all tools, resources, URI templates, prompts,
    /// subscription handlers, and optional trust-once-approved `MCPApprovalStore`.
    public static func makeServer(
        backend: any AfterTalkMCPBackend,
        approvalStore: MCPApprovalStore? = nil,
        transportDescription: String = "stdio",
        clientNameOverride: String? = nil
    ) async -> (server: Server, eventTask: Task<Void, Never>) {
        let config = backend.configuration
        let capabilities = Server.Capabilities(
            logging: .init(),
            prompts: .init(listChanged: true),
            resources: .init(subscribe: true, listChanged: true),
            tools: .init(listChanged: true)
        )

        let instructions = """
        AfterTalk MCP Server (\(config.mode.rawValue)) for Classic Macintosh (System 6-9) networking, \
        AFP file sharing, AppleTalk routing/discovery/packet inspection, Classic Mac archives & resource forks, \
        AppleTalk/LPR printing, P2P Trusted Peers, Program Linking (Remote Apple Events), and live AfterTalkGUI control. \
        Path arguments accept both Unix '/' and Classic Mac HFS ':' separators. \
        Inspect `aftertalk://capabilities` for active profiles and `aftertalk://gui/state` when GUI-attached.
        """

        let sessionIdentity = SessionClientIdentity(fallbackName: clientNameOverride ?? "MCP Client")

        // Enforce trust-once-approved admission when hosted inside AfterTalkGUI.
        // Handshake `initialize` carries `params.clientInfo` and is gated in the Initialize
        // handler below; stateless (2026-07-28) requests without an initialized session run here.
        let admissionCheck: Server.AdmissionCheck?
        if let approvalStore {
            admissionCheck = { context in
                guard context.method != Initialize.name else { return }
                if let info = context.clientInfo {
                    let trimmed = info.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        await sessionIdentity.update(name: trimmed, version: info.version)
                    }
                }
                let clientName = await sessionIdentity.resolvedDisplayName(
                    context: context,
                    override: clientNameOverride,
                    approvalStore: approvalStore
                )
                let storedVersion = await sessionIdentity.version
                let clientVersion = context.clientInfo?.version ?? storedVersion
                let allowed = await approvalStore.authorizeClient(
                    name: clientName,
                    version: clientVersion,
                    transportDescription: transportDescription
                )
                guard allowed else {
                    throw MCPError.invalidRequest("MCP client '\(clientName)' was not approved in AfterTalkGUI.")
                }
                if let approvedName = await approvalStore.displayName(for: clientName) {
                    await sessionIdentity.update(name: approvedName, version: clientVersion)
                }
            }
        } else {
            admissionCheck = nil
        }

        let server = Server(
            info: Implementation(
                name: config.serverName,
                version: config.serverVersion,
                title: "AfterTalk MCP Server",
                description: "Classic Mac OS AppleTalk, AFP, Printing, Archives, P2P, Program Linking, and Platinum GUI MCP Server"
            ),
            instructions: instructions,
            capabilities: capabilities,
            configuration: .default,
            admissionCheck: admissionCheck
        )

        // Register Initialize handler when approvalStore is present so we capture the real
        // `params.clientInfo.name` and `params.clientInfo.version` for the Platinum approval UI.
        if let approvalStore {
            await server.setHandler(for: Initialize.self) { [weak server] params, _ in
                let trimmedName = params.clientInfo.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = trimmedName.isEmpty ? (clientNameOverride ?? "MCP Client") : trimmedName
                let version = params.clientInfo.version
                let allowed = await approvalStore.authorizeClient(
                    name: name,
                    version: version,
                    transportDescription: transportDescription
                )
                guard allowed else {
                    throw MCPError.invalidRequest("Connection from '\(name)' was denied in AfterTalkGUI MCP Activity.")
                }
                let displayName = await approvalStore.displayName(for: name) ?? name
                await sessionIdentity.update(name: displayName, version: version)
                let negotiated = Server.Configuration.default.protocolVersions.contains(params.protocolVersion)
                    ? params.protocolVersion
                    : Version.latestHandshake
                _ = server
                return Initialize.Result(
                    protocolVersion: negotiated,
                    capabilities: capabilities,
                    serverInfo: Implementation(
                        name: config.serverName,
                        version: config.serverVersion,
                        title: "AfterTalk MCP Server"
                    ),
                    instructions: instructions
                )
            }
        }

        // Register 2025-11-25 handshake subscription handlers alongside 2026-07-28 `subscriptions/listen`.
        let subscribedURIs = SubscriptionURISet()
        await server.setHandler(for: SubscribeToResource.self) { params, _ in
            await subscribedURIs.insert(params.uri)
            return SubscribeToResource.Result()
        }
        await server.setHandler(for: UnsubscribeFromResource.self) { params, _ in
            await subscribedURIs.remove(params.uri)
            return UnsubscribeFromResource.Result()
        }

        // Register all enabled tool profiles, resources, URI templates, and prompts.
        await MCPToolRegistrar.registerAll(
            on: server,
            backend: backend,
            approvalStore: approvalStore,
            defaultClientName: clientNameOverride ?? "MCP Client",
            resolveClientName: { ctx in
                await sessionIdentity.resolvedDisplayName(
                    context: ctx,
                    override: clientNameOverride,
                    approvalStore: approvalStore
                )
            }
        )
        await MCPResourceRegistrar.registerAll(on: server, backend: backend)
        await MCPPromptRegistrar.registerAll(on: server, backend: backend)

        // Fan out live MCPEventBus notifications to this MCP server session.
        let eventBus = backend.eventBus
        let eventTask = Task { [weak server] in
            let (_, stream) = await eventBus.subscribe()
            for await event in stream {
                guard let server else { break }
                switch event {
                case .resourceUpdated(let uri):
                    if await subscribedURIs.shouldNotify(uri) {
                        try? await server.notify(ResourceUpdatedNotification.message(uri: uri))
                    }
                case .logMessage(let level, let loggerName, let msg):
                    let mcpLevel = LogLevel(rawValue: level) ?? .notice
                    try? await server.notify(
                        LogMessageNotification.message(.init(
                            level: mcpLevel,
                            logger: loggerName,
                            data: .string(msg)
                        ))
                    )
                }
            }
        }

        return (server, eventTask)
    }
}

/// Actor tracking the initialized MCP client identity (`clientInfo.name` / `version`)
/// for a single server session so `MCPActivityScreen` records the real approved client
/// display name instead of a generic `"MCP Client"` placeholder.
private actor SessionClientIdentity {
    private let fallbackName: String
    private var storedName: String?
    private(set) var version: String = ""

    init(fallbackName: String) {
        self.fallbackName = fallbackName
    }

    func update(name: String, version: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            self.storedName = trimmed
        }
        if !version.isEmpty {
            self.version = version
        }
    }

    func resolvedDisplayName(
        context: Server.HandlerContext,
        override: String?,
        approvalStore: MCPApprovalStore?
    ) async -> String {
        let candidate: String
        if let stored = storedName, !stored.isEmpty {
            candidate = stored
        } else if let ctxName = context.clientInfo?.name.trimmingCharacters(in: .whitespacesAndNewlines), !ctxName.isEmpty {
            candidate = ctxName
        } else if let ov = override?.trimmingCharacters(in: .whitespacesAndNewlines), !ov.isEmpty {
            candidate = ov
        } else {
            candidate = fallbackName
        }
        if let approvalStore, let approvedDisplay = await approvalStore.displayName(for: candidate) {
            return approvedDisplay
        }
        return candidate
    }
}

/// Actor tracking handshake-era `resources/subscribe` URIs for a single server session.
private actor SubscriptionURISet {
    private var uris: Set<String> = []

    func insert(_ uri: String) { uris.insert(uri) }
    func remove(_ uri: String) { uris.remove(uri) }

    func shouldNotify(_ uri: String) -> Bool {
        if uris.isEmpty { return true }
        if uris.contains(uri) { return true }
        // Prefix match for hierarchical URIs such as aftertalk://gui/state/...
        return uris.contains { uri.hasPrefix($0) || $0.hasPrefix(uri) }
    }
}
#endif
