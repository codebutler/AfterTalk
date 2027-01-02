// WASIMCPBridge.swift
// AfterTalkGUI
//
// Pure-Swift WebMCP (document.modelContext) tool registry and async dispatcher
// running inside WebAssembly against AfterTalk's live virtual EtherTalk Phase 2
// AppleTalkNode, AFPClient/AFPSession, Apple Network Assistant (ANAClient/ANASession),
// AEPPingClient, AppleTalkPacketDecoder, AppleScriptEngine, and Platinum GUI state.
//
// Architecture:
// - Strictly confined to `Sources/AfterTalkGUI/WASI/` so native macOS/Linux targets
//   remain 100% free of `#if os(WASI)` guards.
// - Uses `Codable` (`JSONEncoder`/`JSONDecoder`) with a recursive `WASIJSONValue`
//   compatible with WASI `FoundationEssentials` (zero regex hacks, zero Objective-C
//   `JSONSerialization` dependence).
// - Exports pollable async tool invocation (`startCall` -> `pollCall`) across the
//   WASI C-ABI (`WASIBrowserBridge.swift`) so JS never re-enters WASM synchronously
//   and arbitrarily large payloads (such as base64 PNG screenshots from `ana_screenshot`)
//   transfer cleanly with exact byte sizing.

#if os(WASI)

import Foundation
import AfterTalkClient
import AFPProtocol
import AFPSession
import AppleNetworkAssistant
import AppleScriptEngine
import AppleTalkCore
import PPCToolbox
import Shared
import Utilities

// MARK: - Live WASI MCP Bridge

/// Answers AI assistants in the browser build.
///
/// Live in-browser MCP backend wired directly to AfterTalk's WASI virtual EtherTalk Phase 2
/// stack (`WASIVirtualEnvironment.node`), `AFPSession`, `ANAClient`/`ANASession`,
/// `AEPPingClient`, `AppleTalkPacketDecoder`, `AppleScriptInterpreter`, and `AppState`.
@MainActor
final class WASIMCPBridge {
    static let shared = WASIMCPBridge()

    /// Who makes a tool call.
    enum Caller {
        /// An AI agent of the browser, through WebMCP. Can be turned off and limited to reading in
        /// Settings > MCP.
        case agent
        /// The demo itself, for the desktop's mounted volumes and the Terminal. Those work in every
        /// browser, so the WebMCP settings don't apply to them.
        case page
    }

    struct ManagedAFPSession {
        let id: String
        let serverName: String
        let address: AppleTalkAddress
        let session: AFPSession
        let readOnly: Bool
        var openedVolumes: [String]
        /// By volume name in lower case, for opening a volume again after another one.
        var volumePasswords: [String: String] = [:]
        /// Who opened it. An agent can't use the sessions of the page, which may have the user's password.
        var caller = Caller.agent
    }

    struct ManagedANASession {
        let id: String
        let target: String
        let endpoint: ANAClientEndpoint
        let session: ANASession
    }

    enum CallState {
        case pending
        case completed(Data)
    }

    weak var boundAppState: AppState?
    var nextCallID: Int32 = 1
    var calls: [Int32: CallState] = [:]

    var nextAFPSessionNum: Int = 1
    var afpSessions: [String: ManagedAFPSession] = [:]

    /// AFP and Network Assistant sessions that a tool call is using now, with the calls that wait for their turn.
    private var busySessions: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Running calls whose caller has given up, see ``abandonCall(id:)``.
    private var abandonedCalls: Set<Int32> = []

    var nextANASessionNum: Int = 1
    var anaSessions: [String: ManagedANASession] = [:]

    init() {}

    /// Binds the live `AppState` during `wasi_gui_init` and refreshes the status line on `MCPBridgeService`.
    func attach(appState: AppState) {
        boundAppState = appState
        appState.mcpService.updateStatusLine()
    }

    // MARK: - Tool Catalog

    /// Ordered list of all AfterTalk MCP tools available inside the browser virtual AppleTalk LAN.
    var toolDescriptors: [WASIMCPToolDescriptor] {
        Self.catalog
    }

    /// Encodes `toolDescriptors` as UTF-8 JSON for `aftertalk_mcp_tools_json`.
    func toolsJSONData() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(Self.catalog)) ?? Data("[]".utf8)
    }

    // MARK: - Pollable Async Call Lifecycle

    /// Begins an asynchronous tool invocation and returns a positive `callId` handle.
    func startCall(toolName: String, argsJSON: String, clientName: String, caller: Caller) -> Int32 {
        let callID = nextCallID
        nextCallID = nextCallID == Int32.max ? 1 : (nextCallID + 1)
        calls[callID] = .pending

        let effectiveClient = clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "WebMCP"
            : clientName.trimmingCharacters(in: .whitespacesAndNewlines)

        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.executeTool(
                name: toolName,
                argsJSON: argsJSON,
                clientName: effectiveClient,
                caller: caller,
                callID: callID
            )
            // Nobody will ask for this result.
            guard self.abandonedCalls.remove(callID) == nil else {
                self.calls[callID] = nil
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = (try? encoder.encode(result))
                ?? Data("{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"error\\\":\\\"Failed to encode MCP result\\\"}\"}],\"isError\":true}".utf8)
            self.calls[callID] = .completed(data)
        }

        return callID
    }

    /// Queries call completion status:
    /// - `nil`: unknown `callId`
    /// - `.some(nil)`: still running
    /// - `.some(.some(data))`: ready (`takeResult` removes it once copied)
    func peekCall(id: Int32) -> Data?? {
        guard let state = calls[id] else { return nil }
        switch state {
        case .pending: return .some(nil)
        case .completed(let data): return .some(data)
        }
    }

    /// Consumes and removes a completed call result after copying into caller memory.
    func consumeCall(id: Int32) -> Data? {
        guard case .completed(let data) = calls[id] else { return nil }
        calls.removeValue(forKey: id)
        return data
    }

    /// The caller has given up on this call. If it still waits for its session it never starts, so
    /// that nothing changes on the server after the caller was told that the call failed. A call that has
    /// started runs to its end, because stopping halfway could leave half a file.
    func abandonCall(id: Int32) {
        switch calls[id] {
        case .pending: abandonedCalls.insert(id)
        case .completed: calls[id] = nil
        case nil: break
        }
    }

    // MARK: - Core Tool Dispatcher

    func executeTool(
        name: String, argsJSON: String, clientName: String, caller: Caller, callID: Int32? = nil
    ) async -> WASIMCPCallResult {
        // MCP Activity shows what agents do, not the demo's own calls.
        let activityLog = caller == .agent ? boundAppState?.mcpService : nil
        let parsedArgs: [String: WASIJSONValue]
        if argsJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parsedArgs = [:]
        } else if let data = argsJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(WASIJSONValue.self, from: data),
                  let obj = decoded.objectValue {
            parsedArgs = obj
        } else {
            let err = "Invalid JSON arguments object for tool '\(name)'."
            activityLog?.recordActivity(
                clientName: clientName,
                operation: name,
                detail: err,
                succeeded: false
            )
            return .failure(err)
        }

        let summary = Self.summarizeArgs(parsedArgs)

        do {
            try checkAllowed(name, args: parsedArgs, caller: caller)
            let result: WASIMCPCallResult
            if let sessionID = Self.exclusiveSessionID(tool: name, args: parsedArgs) {
                await waitForSession(sessionID)
                defer { releaseSession(sessionID) }
                if let callID, abandonedCalls.contains(callID) { throw CancellationError() }
                // The user may have turned this off while the call waited.
                try checkAllowed(name, args: parsedArgs, caller: caller)
                result = try await dispatch(name: name, args: parsedArgs, caller: caller)
            } else {
                result = try await dispatch(name: name, args: parsedArgs, caller: caller)
            }
            activityLog?.recordActivity(
                clientName: clientName,
                operation: name,
                detail: summary.isEmpty ? "OK" : summary,
                succeeded: !result.isError
            )
            return result
        } catch {
            let msg = error.localizedDescription
            activityLog?.recordActivity(
                clientName: clientName,
                operation: name,
                detail: summary.isEmpty ? msg : "\(summary) — \(msg)",
                succeeded: false
            )
            return .failure(msg)
        }
    }

    /// Throws when the settings don't let an agent make this call, or when it names a session of the page.
    private func checkAllowed(_ tool: String, args: [String: WASIJSONValue], caller: Caller) throws {
        guard caller == .agent, let mcp = boundAppState?.mcpService else { return }
        guard mcp.isListening else { throw WASIMCPError.disabled }
        if let id = Self.afpSessionIDs(args).first(where: { afpSessions[$0]?.caller == .page }) {
            throw WASIMCPError.sessionNotFound(id)
        }
        if mcp.readOnly && Self.isMutatingCall(tool: tool, args: args) { throw WASIMCPError.readOnlyMode(tool) }
    }

    // MARK: - One Call at a Time per Session

    /// The session that a call needs for itself. An `AFPSession` has one current volume and folder, so a
    /// second call on it must not switch the volume while the first one is waiting for the server. An
    /// `ANASession` shows one screen, so a call must not start it again during another one's picture.
    /// Disconnecting does not wait, so that it can end a call that hangs.
    private static func exclusiveSessionID(tool: String, args: [String: WASIJSONValue]) -> String? {
        if ["ana_command", "ana_screenshot", "ana_input"].contains(tool) {
            let isDisconnect = tool == "ana_command" && args["action"]?.stringValue?.lowercased() == "disconnect"
            guard !isDisconnect, let id = args["ana_session_id"]?.stringValue, !id.isEmpty else { return nil }
            return id
        }
        guard tool.hasPrefix("afp_"), tool != "afp_connect", tool != "afp_disconnect" else { return nil }
        let id = afpSessionIDs(args).first
        return id?.isEmpty == false ? id : nil
    }

    /// Every AFP session that a call names. Some tools read only the second place, so check both.
    private static func afpSessionIDs(_ args: [String: WASIJSONValue]) -> [String] {
        [args["target"]?.objectValue?["session_id"]?.stringValue, args["session_id"]?.stringValue].compactMap { $0 }
    }

    private func waitForSession(_ id: String) async {
        guard busySessions[id] != nil else {
            busySessions[id] = []
            return
        }
        await withCheckedContinuation { busySessions[id]?.append($0) }
    }

    /// Hands the session to the call that has waited longest.
    private func releaseSession(_ id: String) {
        guard var waiting = busySessions[id], !waiting.isEmpty else {
            busySessions[id] = nil
            return
        }
        let next = waiting.removeFirst()
        busySessions[id] = waiting
        next.resume()
    }

    func dispatch(name: String, args: [String: WASIJSONValue], caller: Caller) async throws -> WASIMCPCallResult {
        switch name {
        case "talk_list_interfaces":
            return await handleTalkListInterfaces()
        case "talk_discover":
            return try await handleTalkDiscover(args: args)
        case "talk_probe":
            return try await handleTalkProbe(args: args)
        case "talk_decode_packet":
            return try handleTalkDecodePacket(args: args)
        case "afp_connect":
            return try await handleAFPConnect(args: args, caller: caller)
        case "afp_disconnect":
            return try await handleAFPDisconnect(args: args)
        case "afp_volumes":
            return try await handleAFPVolumes(args: args)
        case "afp_ls":
            return try await handleAFPLs(args: args)
        case "afp_stat":
            return try await handleAFPStat(args: args)
        case "afp_read_file":
            return try await handleAFPReadFile(args: args)
        case "afp_write_file":
            return try await handleAFPWriteFile(args: args)
        case "afp_manage_entry":
            return try await handleAFPManageEntry(args: args)
        case "ana_discover":
            return try await handleANADiscover(args: args)
        case "ana_command":
            return try await handleANACommand(args: args)
        case "ana_screenshot":
            return try await handleANAScreenshot(args: args)
        case "ana_input":
            return try await handleANAInput(args: args)
        case "ppc_list_ports":
            return try await handlePPCListPorts(args: args)
        case "applescript_run":
            return try await handleAppleScriptRun(args: args)
        case "gui_state":
            return handleGUIState(caller: caller)
        case "gui_action":
            return try handleGUIAction(args: args)
        default:
            throw WASIMCPError.unknownTool(name)
        }
    }
}

#endif
