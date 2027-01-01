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
        clientNameOverride: String? = nil,
        sessionClientToken: (@Sendable () async -> String?)? = nil
    ) async -> (server: Server, eventTask: Task<Void, Never>) {
        let config = backend.standalone.configuration
        let capabilities = Server.Capabilities(
            logging: .init(),
            prompts: .init(listChanged: true),
            resources: .init(subscribe: true, listChanged: true),
            tools: .init(listChanged: true)
        )

        let instructions = """
        AfterTalk MCP Server (\(config.mode.rawValue)) for Classic Macintosh (System 6-9) and Mac OS X networking, \
        file sharing, remote automation, printing, routing, and live AfterTalk desktop app control. \
        Path arguments accept both Unix '/' and Classic Mac HFS ':' separators.

        Remote Classic Mac capability & bootstrap ladder (what must be enabled/installed on the remote Mac):
        1. Discovery (`talk_discover` with `nbp_type='='`, `talk_zones`, `talk_probe`): no extra guest software required beyond AppleTalk/TCP networking; shows each Mac's live capabilities (`AFPServer`, `PPCToolBox`, `MLS 2.0`, `LaserWriter`, etc.).
        2. File Transfer (`afp_*`, `mac_*`): requires built-in **File Sharing** (Control Panels -> Sharing Setup / File Sharing; Mac OS 9 also supports TCP/IP) or **AppleShare / AppleShare IP** (no third-party install). `afp_transfer` copies dual-fork + FinderInfo files directly from local files, `.sit`/`.bin`/`.hqx` archives, or HFS/NDIF `.img`/`.iso` images and reports live progress via `notifications/progress` and `aftertalk://transfers`.
        3. Program Linking (`ppc_list_ports`, `ppc_get_dictionary`, `ppc_send_event`): built into **System 7.0-Mac OS 9.2.2** (no third-party install). Ask the user to enable **Program Linking** in Control Panels -> Sharing Setup / File Sharing (and "Enable Program Linking clients to connect over TCP/IP" on Mac OS 9 for `eppc://` TCP 3031) and allow Program Linking for the user in Users & Groups. Once File Sharing + Program Linking are enabled, you can autonomously deploy files/apps (`afp_transfer`), inspect running apps (`ppc_list_ports`), read live Apple Event dictionaries (`ppc_get_dictionary`), and drive `Finder` / `Apple System Profiler` / scriptable apps (`ppc_send_event`) from there onward.
        4. Full Remote GUI Screen & Input (`ana_discover`, `ana_command`, `ana_screenshot`, `ana_input`): requires **Apple Network Assistant 3.6-4.0 Client** (advertises NBP `MLS 2.0` on AppleTalk DDP `0x27` / UDP `3283`; classic default password is often `xyzzy`) or **Apple Remote Desktop 1.0-1.2 Client** (UDP `3283`) installed and enabled on the remote Mac. Use this for full visual screenshots and mouse/keyboard control of non-scriptable Classic Mac installers, Control Panels, and modal dialogs. Note: `gui_screenshot`/`gui_dispatch` control the *host* AfterTalk desktop app, not a remote Classic Mac.
        5. Host-Side Services (`service_*`): starts AfterTalk daemons (`afp_server`, `print_server`, `router`, `macip`, `time_server`, `chat`, `netboot`, `retro_proxy`, `arap`, `packet_monitor`) that Classic Macs connect *to* using built-in OS features (no third-party guest software needed, except the free GlobalTalk Chat for `chat`).

        Inspect `aftertalk://capabilities` for active profiles, `aftertalk://transfers` for transfer status, and `aftertalk://gui/state` when GUI-attached.
        """

        let sessionIdentity = SessionClientIdentity()

        // Enforce approval when hosted inside AfterTalkGUI. A client is identified only by the client token
        // issued for its approval (the HTTP bearer token, or the `aft mcp` preamble) or by the session it was
        // approved in, never by the `clientInfo` it reports. Handshake `initialize` is gated in the Initialize
        // handler below; stateless (2026-07-28) requests without an initialized session run here.
        let subscribedURIs = SubscriptionURISet()
        let admissionCheck: Server.AdmissionCheck
        if let approvalStore {
            admissionCheck = { context in
                guard context.method != Initialize.name else { return await subscribedURIs.startHandshakeSession() }
                // Over HTTP, all stateless clients share one server, so nothing about this server identifies one.
                let sharedServer = context.isStateless && context.httpRequest != nil
                if !sharedServer, let bound = await sessionIdentity.bound {
                    guard await approvalStore.isApproved(clientID: bound.clientID) else {
                        throw MCPError.invalidRequest("MCP client '\(bound.displayName)' is no longer approved in AfterTalk.")
                    }
                    return
                }
                let bearer = LocalMCPHTTPServer.bearerCredential(context.httpRequest?.value(forHeader: "Authorization"))
                let clientToken = if let bearer { bearer } else { await sessionClientToken?() }
                let reportedName = context.clientInfo?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let promptName = reportedName.isEmpty ? (clientNameOverride ?? "MCP Client") : reportedName
                let version = context.clientInfo?.version ?? ""
                guard let identity = await approvalStore.admitClient(
                    name: promptName,
                    version: version,
                    transportDescription: transportDescription,
                    clientToken: clientToken,
                    sessionKey: sharedServer ? nil : sessionIdentity.sessionKey
                ) else {
                    throw MCPError.invalidRequest("MCP client '\(promptName)' was not approved in AfterTalk.")
                }
                if sharedServer {
                    // A request with its client's token is identified by it again in the tool handler. One
                    // approved without a token is remembered for this request only.
                    let identifiedByToken = if let clientToken {
                        await approvalStore.identity(forClientToken: clientToken) == identity
                    } else { false }
                    if !identifiedByToken, context.method == CallTool.name {
                        guard await sessionIdentity.remember(identity, forRequest: context.requestID) else {
                            throw MCPError.invalidRequest("Another request with this id is in progress. Retry with a new id.")
                        }
                    }
                    return
                }
                await sessionIdentity.bind(identity)
                // Clients that speak MCP 2026-07-28 never send `initialize`, so the first request
                // registers them. Over HTTP many of them share one server, which revoking a single
                // client must not stop: there the check above refuses its next request.
                if context.isStateless {
                    await sessionIdentity.registerConnection(
                        clientID: identity.clientID,
                        clientName: identity.displayName,
                        version: version,
                        transportDescription: transportDescription,
                        in: approvalStore
                    )
                }
            }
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

        // Gate `initialize` when approvalStore is present. `params.clientInfo` only names the client in the
        // approval prompt; the session is bound to the client the user approved or whose token it sent.
        if let approvalStore {
            await sessionIdentity.attach(server)
            await server.setHandler(for: Initialize.self) { params, ctx in
                let trimmedName = params.clientInfo.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = trimmedName.isEmpty ? (clientNameOverride ?? "MCP Client") : trimmedName
                let version = params.clientInfo.version
                let bearer = LocalMCPHTTPServer.bearerCredential(ctx.httpRequest?.value(forHeader: "Authorization"))
                let clientToken = if let bearer { bearer } else { await sessionClientToken?() }
                guard let identity = await approvalStore.admitClient(
                    name: name,
                    version: version,
                    transportDescription: transportDescription,
                    clientToken: clientToken,
                    sessionKey: sessionIdentity.sessionKey
                ) else {
                    throw MCPError.invalidRequest("Connection from '\(name)' was denied in AfterTalk MCP Activity.")
                }
                await sessionIdentity.bind(identity)
                let displayName = identity.displayName
                let negotiated = Server.Configuration.default.protocolVersions.contains(params.protocolVersion)
                    ? params.protocolVersion
                    : Version.latestHandshake
                // Revoking the client closes this session through the registered callback.
                await sessionIdentity.registerConnection(
                    clientID: identity.clientID,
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
            resolveClient: { ctx in
                guard let approvalStore else { return nil }
                if ctx.isStateless, ctx.httpRequest != nil {
                    if let token = LocalMCPHTTPServer.bearerCredential(ctx.httpRequest?.value(forHeader: "Authorization")),
                       let identity = await approvalStore.identity(forClientToken: token) {
                        return identity
                    }
                    return await sessionIdentity.takeIdentity(forRequest: ctx.requestID)
                }
                return await sessionIdentity.bound
            }
        )
        await MCPResourceRegistrar.registerAll(on: server, backend: backend)
        await MCPPromptRegistrar.registerAll(on: server)

        // Fan out live MCPEventBus notifications to this MCP server session.
        let eventBus = backend.standalone.eventBus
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

/// Actor tracking which approved client a single server session was admitted as, so tools enforce its
/// read-only setting and `MCPActivityScreen` records its name.
private actor SessionClientIdentity {
    /// Groups this session's concurrent approval prompts into one.
    nonisolated let sessionKey = UUID()
    private(set) var bound: MCPClientIdentity?
    /// Tool calls on the shared stateless HTTP server that were approved without a client token.
    private var requestIdentities: [String: (identity: MCPClientIdentity, admittedAt: ContinuousClock.Instant)] = [:]
    private weak var server: Server?
    private var isRegistered = false

    func bind(_ identity: MCPClientIdentity) {
        bound = identity
    }

    /// Remembers the client a tool call was admitted as until its handler takes it. Returns `false` when a
    /// call with the same id is already waiting, since the handler could not tell the two apart.
    func remember(_ identity: MCPClientIdentity, forRequest id: ID) -> Bool {
        let now = ContinuousClock.now
        requestIdentities = requestIdentities.filter { now - $0.value.admittedAt < .seconds(300) }
        let key = String(describing: id)
        guard requestIdentities[key] == nil else { return false }
        requestIdentities[key] = (identity, now)
        return true
    }

    func takeIdentity(forRequest id: ID) -> MCPClientIdentity? {
        requestIdentities.removeValue(forKey: String(describing: id))?.identity
    }

    func attach(_ server: Server) {
        self.server = server
    }

    /// Lists this session in `store` until its server finishes. Revoking the client there stops the
    /// server. Later calls for the same session do nothing.
    func registerConnection(
        clientID: String,
        clientName: String,
        version: String,
        transportDescription: String,
        in store: MCPApprovalStore
    ) async {
        guard !isRegistered, let server else { return }
        isRegistered = true
        let id = await store.registerConnection(
            clientID: clientID,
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
