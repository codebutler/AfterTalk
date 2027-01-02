// MCPToolHandler.swift
// AfterTalkMCP

#if !os(WASI)
import MCP

/// One tool that AI assistants can call: what it is called, which arguments it takes and what it does.
///
/// The tools are in `Tools/`. ``MCPToolRegistrar`` lists them and checks every call before it reaches them.
protocol MCPToolHandler: Sendable {
    /// What a client gets to see: name, description and the schema of the arguments.
    var definition: Tool { get }

    /// Arguments that the list of recent calls leaves out, such as private messages.
    var unrecorded: Set<String> { get }

    /// Whether a call with these arguments changes anything. Read-only clients can't make such calls.
    func isMutating(_ args: [String: Value]) -> Bool

    /// Whether a call with these arguments does its work without connecting to another computer, although the tool
    /// can also do things that do. Clients that may not connect anywhere can still make such calls.
    func staysOnThisComputer(_ args: [String: Value]) -> Bool

    func call(_ args: [String: Value], context: Server.HandlerContext) async throws -> CallTool.Result
}

extension MCPToolHandler {
    var unrecorded: Set<String> { [] }

    func staysOnThisComputer(_ args: [String: Value]) -> Bool { false }
}
#endif
