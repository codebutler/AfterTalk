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
    ///
    /// - Parameter peer: The program on the other end of the connection. With an `approvalStore`, the session gets the
    ///   approval of this program, whatever client name its requests report; without a peer it is refused.
    public static func makeServer(
        backend: any AfterTalkMCPBackend,
        approvalStore: MCPApprovalStore? = nil,
        transportDescription: String = "stdio",
        clientNameOverride: String? = nil,
        peer: MCPLocalPeer? = nil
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

        let sessionIdentity = SessionClientIdentity(fallbackName: clientNameOverride ?? "MCP Client")

        // Enforce trust-once-approved admission when hosted inside AfterTalkGUI.
        // Handshake `initialize` carries `params.clientInfo` and is gated in the Initialize
        // handler below; stateless (2026-07-28) requests without an initialized session run here.
        // The first admitted request binds the session to the approval of `peer`. Later requests keep it: the
        // `clientInfo` a request carries in `_meta` is only a name to show.
        let subscribedURIs = SubscriptionURISet()
        let admissionCheck: Server.AdmissionCheck
        if let approvalStore {
            admissionCheck = { context in
                guard context.method != Initialize.name else { return await subscribedURIs.startHandshakeSession() }
                if let approvalID = await sessionIdentity.approvalID {
                    guard await approvalStore.isApproved(clientID: approvalID) else {
                        throw MCPError.invalidRequest("This MCP client's approval was revoked in AfterTalk.")
                    }
                    return
                }
                let reported = context.clientInfo?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let clientName = reported.isEmpty ? (clientNameOverride ?? "MCP Client") : reported
                let clientVersion = context.clientInfo?.version ?? ""
                guard let approvalID = await approvalStore.authorizeClient(
                    name: clientName,
                    version: clientVersion,
                    transportDescription: transportDescription,
                    approvalKey: peer?.approvalKey,
                    program: peer?.launcherPath ?? ""
                ) else {
                    throw MCPError.invalidRequest("MCP client '\(clientName)' was not approved in AfterTalk.")
                }
                let displayName = await approvalStore.activityName(clientID: approvalID) ?? clientName
                await sessionIdentity.bind(approvalID: approvalID, name: displayName, version: clientVersion)
                // Clients that speak MCP 2026-07-28 never send `initialize`, so the first request
                // registers them.
                if context.isStateless {
                    await sessionIdentity.registerConnection(transportDescription: transportDescription, in: approvalStore)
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

        // Register Initialize handler when approvalStore is present so we capture the real
        // `params.clientInfo.name` and `params.clientInfo.version` for the Platinum approval UI.
        if let approvalStore {
            await sessionIdentity.attach(server)
            await server.setHandler(for: Initialize.self) { params, _ in
                let trimmedName = params.clientInfo.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = trimmedName.isEmpty ? (clientNameOverride ?? "MCP Client") : trimmedName
                let version = params.clientInfo.version
                let approvalID: String
                if let bound = await sessionIdentity.approvalID {
                    approvalID = bound
                } else if let admitted = await approvalStore.authorizeClient(
                    name: name,
                    version: version,
                    transportDescription: transportDescription,
                    approvalKey: peer?.approvalKey,
                    program: peer?.launcherPath ?? ""
                ) {
                    approvalID = admitted
                } else {
                    throw MCPError.invalidRequest("Connection from '\(name)' was denied in AfterTalk MCP Activity.")
                }
                guard await approvalStore.isApproved(clientID: approvalID) else {
                    throw MCPError.invalidRequest("This MCP client's approval was revoked in AfterTalk.")
                }
                let displayName = await approvalStore.activityName(clientID: approvalID) ?? name
                await sessionIdentity.bind(approvalID: approvalID, name: displayName, version: version)
                let negotiated = Server.Configuration.default.protocolVersions.contains(params.protocolVersion)
                    ? params.protocolVersion
                    : Version.latestHandshake
                // Revoking the client closes this session through the registered callback.
                await sessionIdentity.registerConnection(transportDescription: transportDescription, in: approvalStore)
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
            resolveClient: { _ in await sessionIdentity.client }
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

/// Actor holding the approval a single server session was admitted with, so tools check that approval's read-only
/// setting and `MCPActivityScreen` records its name, whatever client name later requests report.
private actor SessionClientIdentity {
    private let fallbackName: String
    private(set) var approvalID: String?
    private var name: String?
    private var version: String = ""
    private weak var server: Server?
    private var isRegistered = false

    init(fallbackName: String) {
        self.fallbackName = fallbackName
    }

    func attach(_ server: Server) {
        self.server = server
    }

    /// The approval and the name to record for this session's calls; no approval before the session is admitted.
    var client: MCPToolRegistrar.SessionClient {
        MCPToolRegistrar.SessionClient(approvalID: approvalID, name: name ?? fallbackName)
    }

    /// Binds the session to `approvalID`. A session keeps the approval it was first admitted with.
    func bind(approvalID: String, name: String, version: String) {
        guard self.approvalID == nil || self.approvalID == approvalID else { return }
        self.approvalID = approvalID
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { self.name = trimmed }
        if !version.isEmpty { self.version = version }
    }

    /// Lists this session in `store` until its server finishes. Revoking the approval there stops the
    /// server. Later calls for the same session do nothing.
    func registerConnection(transportDescription: String, in store: MCPApprovalStore) async {
        guard !isRegistered, let server, let approvalID else { return }
        isRegistered = true
        let id = await store.registerConnection(
            clientID: approvalID,
            clientName: name ?? fallbackName,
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
