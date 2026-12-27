// AppleScriptMCPTests.swift
// AfterTalkMCPTests
//
// Tests for the `applescript_run` MCP tool registration, read-only gating, syntax
// checking (`check_only`), local AppleScript evaluation, structured result/log/event_log
// output, and line/column error diagnostics.

#if !os(WASI)
import Foundation
import Testing
import MCP
@testable import AfterTalkMCP

@Suite("AppleScript MCP Tool Tests")
struct AppleScriptMCPTests {

    @Test("applescript_run executes AppleScript and returns structured result, logs, and event_log")
    func executeLocalScript() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration())
        let value = try await backend.applescriptRun(
            script: """
            set total to 0
            repeat with i from 1 to 5
                set total to total + i
            end repeat
            log "sum=" & total
            return {sum:total, items:{"a", "b"}}
            """,
            defaultTarget: nil,
            zone: nil,
            checkOnly: false,
            timeoutSeconds: 10,
            transport: nil,
            credentials: nil
        )

        let obj = try #require(value.objectValue)
        #expect(obj["ok"]?.boolValue == true)
        #expect(obj["check_only"]?.boolValue == false)
        #expect(obj["result"]?.stringValue == "{sum:15, items:{\"a\", \"b\"}}")
        let prettyResult = try #require(obj["pretty_result"]?.stringValue)
        #expect(prettyResult.contains("sum: 15"))
        #expect(prettyResult.contains("items: {\"a\", \"b\"}"))
        let resultVal = try #require(obj["result_value"]?.objectValue)
        #expect(resultVal["sum"]?.intValue == 15)
        let logs = try #require(obj["logs"]?.arrayValue)
        #expect(logs.compactMap(\.stringValue) == ["sum=15"])
        let eventLog = try #require(obj["event_log"]?.arrayValue)
        #expect(!eventLog.isEmpty)
    }

    @Test("applescript_run check_only validates syntax and returns line/column on error")
    func syntaxCheckAndErrorReporting() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration())

        let valid = try await backend.applescriptRun(
            script: "tell application \"Finder\" to empty trash",
            defaultTarget: nil,
            zone: nil,
            checkOnly: true,
            timeoutSeconds: 5,
            transport: nil,
            credentials: nil
        )
        #expect(valid.objectValue?["ok"]?.boolValue == true)
        #expect(valid.objectValue?["check_only"]?.boolValue == true)
        #expect(valid.objectValue?["statement_count"]?.intValue == 1)

        let invalid = try await backend.applescriptRun(
            script: "set x to 1\nset y to \"unterminated",
            defaultTarget: nil,
            zone: nil,
            checkOnly: true,
            timeoutSeconds: 5,
            transport: nil,
            credentials: nil
        )
        #expect(invalid.objectValue?["ok"]?.boolValue == false)
        let err = try #require(invalid.objectValue?["error"]?.objectValue)
        #expect(err["line"]?.intValue == 2)
        #expect(err["number"]?.intValue == -2741)
    }

    @Test("applescript_run is registered in the remote MCP profile and respects read-only gating")
    func toolRegistrationAndReadOnlyGating() async throws {
        let rwConfig = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.remote],
            readOnly: false
        )
        let rwBackend = StandaloneMCPBackend(configuration: rwConfig)
        let (rwServer, rwEvents) = await MCPServerFactory.makeServer(backend: rwBackend)
        let (rwClientTx, rwServerTx) = InMemoryTransport.makePair()
        try await rwServer.start(transport: rwServerTx)
        let rwClient = Client(name: "AppleScriptRWTest", version: "1.0.0")
        _ = try await rwClient.connect(transport: rwClientTx)

        let rwTools = Set(try await rwClient.listTools().tools.map(\.name))
        #expect(rwTools.contains("applescript_run"))
        #expect(rwTools.contains("ppc_list_ports"))

        let callRes = try await rwClient.callTool(
            name: "applescript_run",
            arguments: ["script": .string("return 6 * 7")]
        )
        #expect(callRes.isError != true)
        #expect(callRes.structuredContent?.objectValue?["result"]?.stringValue == "42")

        await rwClient.disconnect()
        await rwServer.stop()
        rwEvents.cancel()

        // Read-only mode allows check_only=true, rejects mutating script execution
        let roConfig = MCPConfiguration(
            mode: .standalone,
            enabledProfiles: [.remote],
            readOnly: true
        )
        let roBackend = StandaloneMCPBackend(configuration: roConfig)
        let (roServer, roEvents) = await MCPServerFactory.makeServer(backend: roBackend)
        let (roClientTx, roServerTx) = InMemoryTransport.makePair()
        try await roServer.start(transport: roServerTx)
        let roClient = Client(name: "AppleScriptROTest", version: "1.0.0")
        _ = try await roClient.connect(transport: roClientTx)

        let checkRes = try await roClient.callTool(
            name: "applescript_run",
            arguments: ["script": .string("return 1 + 1"), "check_only": .bool(true)]
        )
        #expect(checkRes.isError != true)

        let execRes = try await roClient.callTool(
            name: "applescript_run",
            arguments: ["script": .string("return 1 + 1"), "check_only": .bool(false)]
        )
        #expect(execRes.isError == true)

        await roClient.disconnect()
        await roServer.stop()
        roEvents.cancel()
    }
}
#endif
