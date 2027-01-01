// MCPToolRegistrar.swift
// AfterTalkMCP
//
// Entry point, unified registration / authorization / activity-logging helper,
// and shared JSON schema & argument helpers for all AfterTalkMCP tool profiles.
//
// Per-profile registrations live in cohesive sibling extension files:
// - `MCPToolRegistrar+TalkAndPackets.swift`
// - `MCPToolRegistrar+AFPAndMac.swift`
// - `MCPToolRegistrar+PrintAndServices.swift`
// - `MCPToolRegistrar+P2PAndMounts.swift`
// - `MCPToolRegistrar+RemoteAndGUI.swift`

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
        /// For the tools whose answer depends on the desktop app.
        let backend: any AfterTalkMCPBackend
        /// For all other tools.
        let standalone: StandaloneMCPBackend
        let approvalStore: MCPApprovalStore?
        let defaultClientName: String
        let resolveClient: (@Sendable (Server.HandlerContext) async -> SessionClient)?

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

        /// - Parameter unrecorded: Arguments that the list of recent calls leaves out, such as private messages.
        func add(
            _ tool: Tool,
            mutating: Bool = false,
            unrecorded: Set<String> = [],
            isMutating: (@Sendable ([String: Value]) -> Bool)? = nil,
            staysOnThisComputer: (@Sendable ([String: Value]) -> Bool)? = nil,
            handler: @escaping @Sendable ([String: Value], Server.HandlerContext) async throws -> CallTool.Result
        ) async {
            let readOnly = standalone.configuration.readOnly
            let isTrafficRefused = !standalone.configuration.allowsConnections && Self.showsTraffic(tool)
            let isAllowed = standalone.configuration.allowsConnections || Self.staysOnThisComputer(tool)
            let approvalStore = self.approvalStore
            let defaultClientName = self.defaultClientName
            let resolveClient = self.resolveClient

            await server.addTool(tool) { args, ctx in
                let resolvedClientName: String
                let clientReadOnly: Bool
                if let approvalStore {
                    // The approval the session was admitted with; a session without one may change nothing.
                    let client = await resolveClient?(ctx)
                    resolvedClientName = client?.name ?? defaultClientName
                    if let approvalID = client?.approvalID {
                        clientReadOnly = await approvalStore.isClientReadOnly(clientID: approvalID)
                    } else {
                        clientReadOnly = true
                    }
                } else {
                    let raw = ctx.clientInfo?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    resolvedClientName = raw.isEmpty ? defaultClientName : raw
                    clientReadOnly = false
                }

                let effectiveMutating = isMutating?(args) ?? mutating
                let isReadOnly = readOnly || clientReadOnly
                let summary = MCPToolRegistrar.summarizeArgs(args.filter { !unrecorded.contains($0.key) })
                do {
                    if effectiveMutating && isReadOnly {
                        throw AfterTalkMCPError.readOnlyMode(tool.name)
                    }
                    guard !isTrafficRefused else {
                        throw AfterTalkMCPError.trafficNotAllowed(tool.name)
                    }
                    guard isAllowed || staysOnThisComputer?(args) == true else {
                        throw AfterTalkMCPError.connectionsNotAllowed(tool.name)
                    }
                    let result = try await MCPStoredSecrets.$areAllowed.withValue(!isReadOnly) {
                        try await handler(args, ctx)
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

    /// The approval a server session was admitted with, and the name its calls are recorded under.
    public struct SessionClient: Sendable, Equatable {
        public let approvalID: String?
        public let name: String
    }

    public static func registerAll(
        on server: Server,
        backend: any AfterTalkMCPBackend,
        approvalStore: MCPApprovalStore?,
        defaultClientName: String,
        resolveClient: (@Sendable (Server.HandlerContext) async -> SessionClient)? = nil
    ) async {
        let standalone = backend.standalone
        let profiles = standalone.configuration.enabledProfiles
        let ctx = Context(
            server: server,
            backend: backend,
            standalone: standalone,
            approvalStore: approvalStore,
            defaultClientName: defaultClientName,
            resolveClient: resolveClient
        )

        if profiles.contains(.core) {
            await registerTalkAndPackets(ctx)
            await registerAFPAndMac(ctx)
            await registerPrinting(ctx)
        }
        if profiles.contains(.services) {
            await registerServices(ctx)
        }
        if profiles.contains(.p2p) {
            await registerP2P(ctx)
        }
        if profiles.contains(.mounts) {
            await registerMounts(ctx)
        }
        if profiles.contains(.remote) {
            await registerRemote(ctx)
        }
        if profiles.contains(.gui) {
            await registerGUI(ctx)
        }
    }

    // MARK: - Shared Schema & Argument Helpers

    static func objSchema(properties: [String: Value], required: [String] = []) -> Value {
        var dict: [String: Value] = [
            "type": "object",
            "properties": .object(properties),
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return .object(dict)
    }

    static func transportSchema() -> Value {
        .object([
            "type": "object",
            "description": "Optional TransportSpec: {type: 'tcp'|'udp'|'ethertalk'|'ltoudp'|'aurp'|'tashtalk'|'p2p'|'bonjour'|'slp', host?, port?, interface?, ltoudp_group?, aurp_peer?, serial_device?, peer_id?, local_node?}.",
        ])
    }

    static func credentialSchema() -> Value {
        .object([
            "type": "object",
            "description": "Optional CredentialRef: {mode: 'guest'|'saved'|'env'|'keychain'|'password', username?, password_env?, password?, volume_password_env?, allow_cleartext_password?}. allow_cleartext_password (default false) lets an AFP or Timbuktu login send the password in a form others can read if the server accepts nothing else. Prefer password_env over an inline password; mode 'env' without password_env uses AFTERTALK_PASSWORD. Environment variable names must begin with AFTERTALK_. Read-only clients cannot use stored passwords (password_env, 'env', 'saved', 'keychain'): they pass password or mode 'guest'.",
        ])
    }

    static func fileTargetSchema() -> Value {
        .object([
            "type": "object",
            "description": "Unified FileTarget: {kind:'afp', session_id, volume?, path} | {kind:'local', path} | {kind:'disk_image', source, path} | {kind:'archive', source, path?}.",
        ])
    }

    /// A string that must be there. It may be empty only when `allowingEmpty` is set.
    static func reqString(_ args: [String: Value], _ key: String, allowingEmpty: Bool = false) throws -> String {
        guard let str = args[key]?.stringValue, allowingEmpty || !str.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("Missing required string parameter '\(key)'.")
        }
        return str
    }

    /// Decodes an optional object argument. Returns `nil` only when it was omitted or `null`.
    ///
    /// A malformed object is an error: ignoring it would, for example, sign in as guest or use the
    /// default network instead of the requested one.
    static func decodeOpt<T: Decodable>(_ type: T.Type, _ value: Value?) throws -> T? {
        guard let value, !value.isNull else { return nil }
        let decoded: T
        do {
            decoded = try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
        } catch {
            let name = T.self == TransportSpec.self ? "TransportSpec" : "\(T.self)"
            throw AfterTalkMCPError.invalidArgument("Malformed \(name) object: \(describeDecodingError(error))")
        }
        if let credentials = decoded as? CredentialRef {
            try credentials.validatePasswordSources()
        }
        return decoded
    }

    private static func describeDecodingError(_ error: any Error) -> String {
        guard let error = error as? DecodingError else { return error.localizedDescription }
        switch error {
        case .keyNotFound(let key, _):
            return "missing '\(key.stringValue)'."
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            return path.isEmpty ? context.debugDescription : "'\(path)': \(context.debugDescription)"
        @unknown default:
            return error.localizedDescription
        }
    }

    static func resolveFileTargetArg(_ args: [String: Value], allowRootDefault: Bool = false) throws -> FileTarget {
        if let tVal = args["target"], let target = try decodeOpt(FileTarget.self, tVal) {
            return target
        }
        if let sid = args["session_id"]?.stringValue, !sid.isEmpty {
            let path = args["path"]?.stringValue ?? "/"
            return .afp(sessionID: sid, volume: args["volume"]?.stringValue, path: path)
        }
        if let path = args["path"]?.stringValue, !path.isEmpty {
            return .local(path: path)
        }
        if allowRootDefault {
            throw AfterTalkMCPError.invalidArgument("Provide 'target' or 'session_id'.")
        }
        throw AfterTalkMCPError.invalidArgument("Provide 'target' (FileTarget), 'session_id' (+ optional 'path'), or local 'path'.")
    }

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

extension Value {
    /// Coerce any JSON numeric value (`.double` or `.int`) to `Double`.
    ///
    /// `JSONEncoder` serializes whole-number `Double` values such as `10.0` as `10`,
    /// which `MCP.Value.init(from:)` decodes as `.int(10)`. Reading `.doubleValue`
    /// directly returns `nil` for `.int`, silently discarding caller-supplied numeric
    /// arguments (e.g. `timeout_seconds: 10.0` falling back to `3.0`).
    var numericDoubleValue: Double? {
        if let d = doubleValue { return d }
        if let i = intValue { return Double(i) }
        return nil
    }
}
#endif
