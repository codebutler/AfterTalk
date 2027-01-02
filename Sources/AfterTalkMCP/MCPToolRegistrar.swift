// MCPToolRegistrar.swift
// AfterTalkMCP
//
// Registers the tools of all profiles, and checks and records every call. The tools themselves are in `Tools/`.

#if !os(WASI)
import AfterTalkDaemon
import Foundation
import Utilities
public import MCP

/// Registers all enabled MCP tools on an official `MCP.Server` instance.
public enum MCPToolRegistrar {
    /// Context passed to each profile registrar helper so authorization, read-only
    /// enforcement, and activity logging stay completely uniform across all tools.
    struct Context: Sendable {
        let server: Server
        let standalone: StandaloneMCPBackend
        let approvalStore: MCPApprovalStore?
        let defaultClientName: String
        let resolveClientName: (@Sendable (Server.HandlerContext) async -> String)?

        /// Whether a tool does its work without connecting to another computer. The file tools reach other
        /// computers only through a session that `afp_connect` opened.
        private static func staysOnThisComputer(_ tool: Tool) -> Bool {
            tool.annotations.openWorldHint == false || [
                "afp_ls", "afp_stat", "afp_read_file", "mac_metadata", "mac_list_resources", "mac_read_resource",
                "mac_get_icon", "mac_unpack_archive", "mac_decode_media", "p2p_status", "p2p_lobby_messages",
            ].contains(tool.name)
        }

        /// Whether a tool shows packets that others sent. Like the daemon's Packet Monitor tunnel, such tools are
        /// for administrators when the client is on another computer.
        private static func showsTraffic(_ tool: Tool) -> Bool {
            ["talk_sniff", "talk_packets"].contains(tool.name)
        }

        func add(_ handlers: [any MCPToolHandler]) async {
            for handler in handlers {
                await add(handler)
            }
        }

        func add(_ handler: any MCPToolHandler) async {
            let tool = handler.definition
            let unrecorded = handler.unrecorded
            let readOnly = standalone.configuration.readOnly
            let isTrafficRefused = !standalone.configuration.allowsConnections && Self.showsTraffic(tool)
            let isAllowed = standalone.configuration.allowsConnections || Self.staysOnThisComputer(tool)
            let approvalStore = self.approvalStore
            let defaultClientName = self.defaultClientName
            let resolveClientName = self.resolveClientName

            await server.addTool(tool) { args, ctx in
                let resolvedClientName: String
                if let resolveClientName {
                    resolvedClientName = await resolveClientName(ctx)
                } else {
                    let raw = ctx.clientInfo?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let base = raw.isEmpty ? defaultClientName : raw
                    resolvedClientName = await approvalStore?.displayName(for: base) ?? base
                }

                let isMutating = handler.isMutating(args)
                let clientReadOnly = await approvalStore?.isClientReadOnly(resolvedClientName) ?? false
                let isReadOnly = readOnly || clientReadOnly
                let summary = MCPToolRegistrar.summarizeArgs(args.filter { !unrecorded.contains($0.key) })
                do {
                    if isMutating && isReadOnly {
                        throw AfterTalkMCPError.readOnlyMode(tool.name)
                    }
                    guard !isTrafficRefused else {
                        throw AfterTalkMCPError.trafficNotAllowed(tool.name)
                    }
                    guard isAllowed || handler.staysOnThisComputer(args) else {
                        throw AfterTalkMCPError.connectionsNotAllowed(tool.name)
                    }
                    let result = try await MCPStoredSecrets.$areAllowed.withValue(!isReadOnly) {
                        try await handler.call(args, context: ctx)
                    }
                    await approvalStore?.recordActivity(
                        clientName: resolvedClientName,
                        operation: tool.name,
                        detail: summary,
                        succeeded: !result.isError
                    )
                    return result
                } catch {
                    let error = MCPToolRegistrar.withText(mapDaemonErrorToMCP(error))
                    await approvalStore?.recordActivity(
                        clientName: resolvedClientName,
                        operation: tool.name,
                        detail: [summary, ToolCallSummary.line(error.localizedDescription, limit: 300)]
                            .filter { !$0.isEmpty }.joined(separator: ": "),
                        succeeded: false
                    )
                    throw error
                }
            }
        }
    }

    /// An error whose text comes from its description.
    struct DescribedError: LocalizedError {
        let errorDescription: String?
    }

    /// `error` with a text that the client gets to see: the MCP library sends only that of a `LocalizedError`, and
    /// "The tool failed." for others. Many of ours, such as an AppleTalk request without an answer, have a description.
    static func withText(_ error: any Error) -> any Error {
        if error is any LocalizedError || error is MCPError || error is CancellationError { return error }
        let text = type(of: error) is NSError.Type ? error.localizedDescription : String(describing: error)
        return DescribedError(errorDescription: text)
    }

    public static func registerAll(
        on server: Server,
        backend: any AfterTalkMCPBackend,
        approvalStore: MCPApprovalStore?,
        defaultClientName: String,
        resolveClientName: (@Sendable (Server.HandlerContext) async -> String)? = nil
    ) async {
        let standalone = backend.standalone
        let profiles = standalone.configuration.enabledProfiles
        let ctx = Context(
            server: server,
            standalone: standalone,
            approvalStore: approvalStore,
            defaultClientName: defaultClientName,
            resolveClientName: resolveClientName
        )

        if profiles.contains(.core) {
            await ctx.add(networkTools(backend))
            await ctx.add(fileTools(backend))
            await ctx.add(printingTools(standalone))
        }
        if profiles.contains(.services) {
            await ctx.add(serviceTools(backend))
        }
        if profiles.contains(.p2p) {
            await ctx.add(peerTools(backend))
        }
        if profiles.contains(.mounts) {
            await ctx.add(mountTools(backend))
        }
        if profiles.contains(.remote) {
            await ctx.add(remoteControlTools(standalone))
        }
        if profiles.contains(.gui) {
            await ctx.add(desktopAppTools(backend))
        }
    }

    // MARK: - Tools by profile

    private static func networkTools(_ backend: any AfterTalkMCPBackend) -> [any MCPToolHandler] {
        let standalone = backend.standalone
        return [
            TalkListInterfacesTool(standalone: standalone),
            TalkZonesTool(standalone: standalone),
            TalkDiscoverTool(standalone: standalone),
            TalkProbeTool(standalone: standalone),
            TimeQueryTool(standalone: standalone),
            TalkSniffTool(standalone: standalone),
            TalkPacketsTool(backend: backend),
            TalkDecodePacketTool(standalone: standalone),
            AppUpdateCheckTool(standalone: standalone),
        ]
    }

    private static func fileTools(_ backend: any AfterTalkMCPBackend) -> [any MCPToolHandler] {
        let standalone = backend.standalone
        return [
            AFPConnectTool(backend: backend),
            AFPChangePasswordTool(standalone: standalone),
            AFPDisconnectTool(standalone: standalone),
            AFPVolumesTool(standalone: standalone),
            AFPListTool(standalone: standalone),
            AFPStatTool(standalone: standalone),
            AFPReadFileTool(standalone: standalone),
            AFPWriteFileTool(standalone: standalone),
            AFPTransferTool(standalone: standalone),
            AFPManageEntryTool(standalone: standalone),
            MacMetadataTool(standalone: standalone),
            MacListResourcesTool(standalone: standalone),
            MacReadResourceTool(standalone: standalone),
            MacGetIconTool(standalone: standalone),
            MacEncodeArchiveTool(standalone: standalone),
            MacUnpackArchiveTool(standalone: standalone),
            MacDecodeMediaTool(standalone: standalone),
        ]
    }

    private static func printingTools(_ standalone: StandaloneMCPBackend) -> [any MCPToolHandler] {
        [
            PrintPrintersTool(standalone: standalone),
            PrintSendTool(standalone: standalone),
            PrintUtilityTool(standalone: standalone),
        ]
    }

    private static func serviceTools(_ backend: any AfterTalkMCPBackend) -> [any MCPToolHandler] {
        [
            ServiceListTool(backend: backend),
            ServiceStartTool(backend: backend),
            ServiceStopTool(backend: backend),
            ServiceStatusTool(backend: backend),
            ServiceActionTool(backend: backend),
        ]
    }

    private static func peerTools(_ backend: any AfterTalkMCPBackend) -> [any MCPToolHandler] {
        [
            P2PStatusTool(backend: backend),
            P2PConfigureTool(backend: backend),
            P2PLobbyMessagesTool(backend: backend),
            P2PLobbySendTool(backend: backend),
            P2PLobbyFileTool(backend: backend),
            P2PLobbyRequestTrustTool(backend: backend),
            P2PLobbyBlockTool(backend: backend),
            P2PPeerTool(backend: backend),
        ]
    }

    private static func mountTools(_ backend: any AfterTalkMCPBackend) -> [any MCPToolHandler] {
        [
            MountListTool(backend: backend),
            MountVolumeTool(standalone: backend.standalone),
            UnmountVolumeTool(standalone: backend.standalone),
        ]
    }

    private static func remoteControlTools(_ standalone: StandaloneMCPBackend) -> [any MCPToolHandler] {
        [
            PPCListPortsTool(standalone: standalone),
            PPCGetDictionaryTool(standalone: standalone),
            PPCSendEventTool(standalone: standalone),
            PPCClipboardGetTool(standalone: standalone),
            PPCClipboardSetTool(standalone: standalone),
            AppleScriptRunTool(standalone: standalone),
            ANADiscoverTool(standalone: standalone),
            ANACommandTool(standalone: standalone),
            ANAScreenshotTool(standalone: standalone),
            ANAInputTool(standalone: standalone),
            ANAShareScreenTool(standalone: standalone),
            ANACopyItemsTool(standalone: standalone),
            ANAQuitAppsTool(standalone: standalone),
            ANAAnnounceAudioTool(standalone: standalone),
            ANAChatTool(standalone: standalone),
            TimbuktuDiscoverTool(standalone: standalone),
            TimbuktuInfoTool(standalone: standalone),
            TimbuktuScreenshotTool(standalone: standalone),
            TimbuktuInputTool(standalone: standalone),
            TimbuktuFlashNoteTool(standalone: standalone),
            TimbuktuClipboardGetTool(standalone: standalone),
            TimbuktuClipboardSetTool(standalone: standalone),
        ]
    }

    private static func desktopAppTools(_ backend: any AfterTalkMCPBackend) -> [any MCPToolHandler] {
        [
            GUIGetStateTool(backend: backend),
            GUIDispatchTool(backend: backend),
            GUIScreenshotTool(backend: backend),
        ]
    }

    // MARK: - Recent calls

    /// What the list of recent calls shows of a call's arguments.
    static func summarizeArgs(_ args: [String: Value]) -> String {
        ToolCallSummary.text(ToolCallSummary.shownNames(args.keys).compactMap { name in
            args[name].flatMap(shownValue).map { (name, $0) }
        })
    }

    /// A plain value, or a ``FileTarget`` as text. Other objects are left out: they can hold passwords.
    private static func shownValue(_ value: Value) -> String? {
        if let text = value.stringValue { return text }
        if let number = value.intValue { return String(number) }
        if let number = value.doubleValue { return String(number) }
        if let flag = value.boolValue { return String(flag) }
        guard let target = value.objectValue, let kind = target["kind"]?.stringValue else { return nil }
        let place = [target["source"].flatMap(shownValue), target["volume"]?.stringValue, target["path"]?.stringValue]
        return ([kind] + place.compactMap { $0 }).joined(separator: ":")
    }
}
#endif
