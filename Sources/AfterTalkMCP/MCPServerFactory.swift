// MCPServerFactory.swift
// AfterTalkMCP
//
// Constructs fully configured official `modelcontextprotocol/swift-sdk` `Server`
// instances wired to an `AfterTalkMCPBackend`, optional `MCPApprovalStore`
// admission check, `MCPEventBus` resource subscriptions, tools, resources, and prompts.

#if !os(WASI)
import Foundation
import Logging
public import MCP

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
        let config = backend.standalone.configuration
        let capabilities = Server.Capabilities(
            logging: .init(),
            prompts: .init(listChanged: true),
            resources: .init(subscribe: true, listChanged: true),
            tools: .init(listChanged: true)
        )

        let instructions = Self.instructions(mode: config.mode)
        let sessionIdentity = SessionClientIdentity(fallbackName: clientNameOverride ?? "MCP Client")

        // Enforce trust-once-approved admission when hosted inside AfterTalkGUI.
        // Handshake `initialize` carries `params.clientInfo` and is gated in the Initialize
        // handler below; stateless (2026-07-28) requests without an initialized session run here.
        let subscribedURIs = SubscriptionURISet()
        let admissionCheck: Server.AdmissionCheck
        if let approvalStore {
            admissionCheck = approvingCheck(
                approvalStore: approvalStore,
                sessionIdentity: sessionIdentity,
                subscribedURIs: subscribedURIs,
                transportDescription: transportDescription,
                clientNameOverride: clientNameOverride
            )
        } else {
            admissionCheck = { context in
                if context.method == Initialize.name { await subscribedURIs.startHandshakeSession() }
            }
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
            await sessionIdentity.attach(server)
            await server.setHandler(for: Initialize.self) { params, _ in
                let trimmedName = params.clientInfo.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = trimmedName.isEmpty ? (clientNameOverride ?? "MCP Client") : trimmedName
                let version = params.clientInfo.version
                let allowed = await approvalStore.authorizeClient(
                    name: name,
                    version: version,
                    transportDescription: transportDescription
                )
                guard allowed else {
                    throw MCPError.invalidRequest("Connection from '\(name)' was denied in AfterTalk MCP Activity.")
                }
                let displayName = await approvalStore.displayName(for: name) ?? name
                await sessionIdentity.update(name: displayName, version: version)
                let negotiated = Server.Configuration.default.protocolVersions.contains(params.protocolVersion)
                    ? params.protocolVersion
                    : Version.latestHandshake
                // Revoking the client closes this session through the registered callback.
                await sessionIdentity.registerConnection(
                    clientName: displayName,
                    version: version,
                    transportDescription: transportDescription,
                    in: approvalStore
                )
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
        await MCPPromptRegistrar.registerAll(on: server)

        let eventTask = forwardEvents(of: backend.standalone.eventBus, to: server, subscribedURIs: subscribedURIs)
        return (server, eventTask)
    }

    /// What every client is told about this server when it connects.
    private static func instructions(mode: MCPRuntimeMode) -> String {
        """
        AfterTalk MCP Server (\(mode.rawValue)) for Classic Macintosh (System 6-9) and Mac OS X networking, \
        file sharing, remote automation, printing, routing, and live AfterTalk desktop app control. \
        Path arguments accept both Unix '/' and Classic Mac HFS ':' separators.

        \(ClassicChatInstallGuide.summary)

        Remote Classic Mac capability & bootstrap ladder (what must be enabled/installed on the remote Mac):
        1. Discovery (`talk_discover` with `nbp_type='='`, `talk_zones`, `talk_probe`): no extra guest software required beyond AppleTalk/TCP networking; shows each Mac's live capabilities (`AFPServer`, `PPCToolBox`, `MLS 2.0`, `LaserWriter`, etc.).
        2. File Transfer (`afp_*`, `mac_*`): requires built-in **File Sharing** (Control Panels -> Sharing Setup / File Sharing; Mac OS 9 also supports TCP/IP) or **AppleShare / AppleShare IP** (no third-party install). `afp_transfer` copies dual-fork + FinderInfo files directly from local files, `.sit`/`.bin`/`.hqx` archives, or HFS/NDIF `.img`/`.iso` images and reports live progress via `notifications/progress` and `aftertalk://transfers`.
        3. Program Linking (`ppc_list_ports`, `ppc_get_dictionary`, `ppc_send_event`): built into **System 7.0-Mac OS 9.2.2** (no third-party install). Ask the user to enable **Program Linking** in Control Panels -> Sharing Setup / File Sharing (and "Enable Program Linking clients to connect over TCP/IP" on Mac OS 9 for `eppc://` TCP 3031) and allow Program Linking for the user in Users & Groups. Once File Sharing + Program Linking are enabled, you can autonomously deploy files/apps (`afp_transfer`), inspect running apps (`ppc_list_ports`), read live Apple Event dictionaries (`ppc_get_dictionary`), and drive `Finder` / `Apple System Profiler` / scriptable apps (`ppc_send_event`) from there onward.
        4. Full Remote GUI Screen & Input (`ana_discover`, `ana_command`, `ana_screenshot`, `ana_input`): requires **Apple Network Assistant 3.6-4.0 Client** (advertises NBP `MLS 2.0` on AppleTalk DDP `0x27` / UDP `3283`; classic default password is often `xyzzy`) or **Apple Remote Desktop 1.0-1.2 Client** (UDP `3283`) installed and enabled on the remote Mac. Use this for full visual screenshots and mouse/keyboard control of non-scriptable Classic Mac installers, Control Panels, and modal dialogs. Note: `gui_screenshot`/`gui_dispatch` control the *host* AfterTalk desktop app, not a remote Classic Mac.
        5. Host-Side Services (`service_*`): starts AfterTalk daemons (`afp_server`, `print_server`, `router`, `macip`, `time_server`, `chat`, `netboot`, `retro_proxy`, `arap`, `packet_monitor`) that Classic Macs connect *to* using built-in OS features (no guest software needed, except AfterTalk Chat or the free GlobalTalk Chat for `chat`).

        Inspect `aftertalk://capabilities` for active profiles, `aftertalk://transfers` for transfer status, and `aftertalk://gui/state` when GUI-attached.
        """
    }

    /// Lets a client in once its user approved it, and asks the user the first time.
    private static func approvingCheck(
        approvalStore: MCPApprovalStore,
        sessionIdentity: SessionClientIdentity,
        subscribedURIs: SubscriptionURISet,
        transportDescription: String,
        clientNameOverride: String?
    ) -> Server.AdmissionCheck {
        { context in
            guard context.method != Initialize.name else { return await subscribedURIs.startHandshakeSession() }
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
                throw MCPError.invalidRequest("MCP client '\(clientName)' was not approved in AfterTalk.")
            }
            if let approvedName = await approvalStore.displayName(for: clientName) {
                await sessionIdentity.update(name: approvedName, version: clientVersion)
            }
            // Clients that speak MCP 2026-07-28 never send `initialize`, so the first request
            // registers them.
            if context.isStateless {
                await sessionIdentity.registerConnection(
                    clientName: clientName,
                    version: clientVersion,
                    transportDescription: transportDescription,
                    in: approvalStore
                )
            }
        }
    }

    /// Passes on changed resources and log messages for as long as the server exists.
    private static func forwardEvents(
        of eventBus: MCPEventBus,
        to server: Server,
        subscribedURIs: SubscriptionURISet
    ) -> Task<Void, Never> {
        Task { [weak server] in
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
    }
}

/// Actor tracking the initialized MCP client identity (`clientInfo.name` / `version`)
/// for a single server session so `MCPActivityScreen` records the real approved client
/// display name instead of a generic `"MCP Client"` placeholder.
private actor SessionClientIdentity {
    private let fallbackName: String
    private var storedName: String?
    private(set) var version: String = ""
    private weak var server: Server?
    private var isRegistered = false

    init(fallbackName: String) {
        self.fallbackName = fallbackName
    }

    func attach(_ server: Server) {
        self.server = server
    }

    /// Lists this session in `store` until its server finishes. Revoking the client there stops the
    /// server. Later calls for the same session do nothing.
    func registerConnection(
        clientName: String,
        version: String,
        transportDescription: String,
        in store: MCPApprovalStore
    ) async {
        guard !isRegistered, let server else { return }
        isRegistered = true
        let id = await store.registerConnection(
            clientName: clientName,
            version: version,
            transportDescription: transportDescription,
            disconnect: { [weak server] in
                Task { await server?.stop() }
            }
        )
        Task { [weak server] in
            try? await server?.waitUntilFinished()
            await store.unregisterConnection(id: id)
        }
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
        // The request's own client comes first: stateless HTTP clients share one server, so the stored
        // name may belong to another client.
        if let ctxName = context.clientInfo?.name.trimmingCharacters(in: .whitespacesAndNewlines), !ctxName.isEmpty {
            candidate = ctxName
        } else if let stored = storedName, !stored.isEmpty {
            candidate = stored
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
    private var isHandshakeSession = false

    /// The client sent `initialize`, so it names what it wants with `resources/subscribe`. Clients that
    /// don't (MCP 2026-07-28) use `subscriptions/listen`, which the SDK filters by itself.
    func startHandshakeSession() { isHandshakeSession = true }

    func insert(_ uri: String) { uris.insert(uri) }
    func remove(_ uri: String) { uris.remove(uri) }

    func shouldNotify(_ uri: String) -> Bool {
        guard isHandshakeSession else { return true }
        if uris.contains(uri) { return true }
        // Prefix match for hierarchical URIs such as aftertalk://gui/state/...
        return uris.contains { uri.hasPrefix($0) || $0.hasPrefix(uri) }
    }
}
#endif
