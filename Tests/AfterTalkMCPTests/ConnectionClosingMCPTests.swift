// ConnectionClosingMCPTests.swift
// AfterTalkMCPTests
//
// A tool has closed its AppleTalk connection when it answers. The MCP server runs for days, so one
// that stays open is only closed when the server ends.

#if !os(WASI)
import AfterTalkDaemon
import Foundation
import MCP
import Testing
import TestSupport
@testable import AfterTalkMCP

@Suite("MCP tools close their AppleTalk connection", .timeLimit(.minutes(2)))
struct ConnectionClosingMCPTests {
    struct Tool: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let call: @Sendable (StandaloneMCPBackend, TransportSpec) async throws -> Void

        init(_ name: String, _ call: @escaping @Sendable (StandaloneMCPBackend, TransportSpec) async throws -> Void) {
            testDescription = name
            self.call = call
        }
    }

    /// One tool of each kind, on a network where no Mac answers.
    static let tools = [
        Tool("list_zones") { _ = try await $0.listZones(transport: $1, localOnly: false, timeoutSeconds: 1) },
        Tool("network_discover") {
            _ = try await $0.discoverNetwork(
                transport: $1, nbpObject: nil, nbpType: nil, zone: nil, probeAFP: false, groupByMachine: false,
                timeoutSeconds: 1
            )
        },
        Tool("time_query") {
            _ = try await $0.queryTime(
                protocolMode: "timelord", target: nil, transport: $1, zone: nil, port: nil, ntpVersion: nil,
                localTime: false, timeoutSeconds: 1
            )
        },
        Tool("printer_query") {
            _ = try await $0.queryPrinters(printer: nil, transport: $1, zone: nil, printerTypes: nil, queryStatus: true)
        },
        Tool("laserwriter_utility") {
            _ = try await $0.laserWriterUtility(printer: "Nobody", action: "info", params: nil, transport: $1, zone: nil)
        },
        Tool("ppc_list_ports") { _ = try await $0.ppcListPorts(target: "Nobody", transport: $1, credentials: nil) },
        Tool("ppc_clipboard_get") {
            _ = try await $0.ppcClipboardGet(
                target: "Nobody", portName: nil, requestedType: nil, transport: $1, credentials: nil, timeoutSeconds: 1
            )
        },
        Tool("applescript_run") {
            _ = try await $0.applescriptRun(
                script: "tell application \"Finder\" of machine \"Nobody\" to activate", defaultTarget: nil, zone: nil,
                checkOnly: false, timeoutSeconds: 1, transport: $1, credentials: nil
            )
        },
        Tool("timbuktu_discover") { _ = try await $0.timbuktuDiscover(transport: $1, zone: nil, timeoutSeconds: 1) },
        Tool("timbuktu_info") {
            _ = try await $0.timbuktuInfo(target: "Nobody", service: nil, transport: $1, timeoutSeconds: 1)
        },
        Tool("ana_discover") {
            _ = try await $0.anaDiscover(transport: $1, host: nil, port: nil, zone: nil, timeoutSeconds: 1)
        },
    ]

    @Test("It is closed, and a second call can open it again", arguments: tools)
    func closes(tool: Tool) async throws {
        let hub = try LoopbackUDPL2Hub()
        defer { hub.stop() }
        let backend = StandaloneMCPBackend()
        let network = TransportSpec(type: "ethertalk", interface: "udp://127.0.0.1:\(hub.port)")
        for _ in 0..<2 {
            let before = hub.registrationCount
            // Tools that look for a named Mac fail here, and have to close as well.
            try? await tool.call(backend, network)
            #expect(hub.registrationCount > before, "The tool never used the network")
            #expect(await hub.waitUntilEmpty(timeout: .seconds(1)))
        }
    }
}
#endif
