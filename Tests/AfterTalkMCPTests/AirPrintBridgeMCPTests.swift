// AirPrintBridgeMCPTests.swift
// AfterTalkMCPTests
//
// Verifies MCP parity for AfterTalk's AirPrint / IPP 2.0-to-AppleTalk printer bridge
// through `MCPServiceConfigParser` and `StandaloneMCPBackend` (`service_start`,
// `service_list`, `service_status`, `service_action`, `service_stop`).

#if !os(WASI)
import Foundation
import Testing
import MCP
import AirPrintBridge
import PAPProtocol
import AfterTalkDaemon
import AfterTalkMCP

@Suite("AirPrint Bridge MCP Service Parity")
struct AirPrintBridgeMCPTests {
    @Test("MCPServiceConfigParser parses airprint_bridge config with library defaults and validation")
    func parseAirPrintConfig() throws {
        let cfg: [String: Value] = [
            "bind_host": .string("127.0.0.1"),
            "port": .int(0),
            "enable_bonjour": .bool(false),
            "zone": .string("Design"),
            "printers": .array([
                .object([
                    "name": .string("Studio LaserWriter"),
                    "target": .string("Studio LW:LaserWriter"),
                    "type": .string("laserwriter"),
                    "color": .bool(false),
                ]),
                .object([
                    "name": .string("Color ImageWriter II"),
                    "target": .string("65280.55.250"),
                    "type": .string("imagewriter"),
                    "color": .bool(true),
                ]),
                .object(["name": .string("Upstairs"), "address": .string("65280.50.251")]),
                .object(["name": .string("Downstairs"), "address": .string(" ")]),
                .object(["name": .string("Shared Stylus COLOR 880"), "type": .string("sc880")]),
            ]),
        ]

        let parsed = try MCPServiceConfigParser.parseAirPrintBridge(cfg)
        #expect(parsed.config.bindHost == "127.0.0.1")
        #expect(parsed.config.port == 0)
        #expect(parsed.config.enableBonjour == false)
        #expect(parsed.config.zone == "Design")
        #expect(parsed.config.activePrinters.count == 5)
        #expect(parsed.config.activePrinters[4].printerType == .epsonShared)
        #expect(parsed.config.activePrinters[0].id == "studio-laserwriter")
        #expect(parsed.config.activePrinters[1].printerType == .imageWriterII)
        #expect(parsed.config.activePrinters[1].colorSupported == true)
        // Without a target the address is used, not the name that people see.
        #expect(parsed.config.activePrinters[2].displayName == "Upstairs")
        #expect(parsed.config.activePrinters[2].appleTalkTarget == "65280.50.251")
        #expect(parsed.config.activePrinters[3].appleTalkTarget == "Downstairs")
    }

    @Test("StandaloneMCPBackend starts, inspects, lists printers/jobs, and stops airprint_bridge cleanly")
    func standaloneAirPrintLifecycle() async throws {
        let backend = StandaloneMCPBackend()
        let startResult = try await backend.startService(
            kind: "airprint_bridge",
            config: [
                "bind_host": .string("127.0.0.1"),
                "port": .int(0),
                "enable_bonjour": .bool(false),
                "attach_appletalk": .bool(false),
                "printers": .array([
                    .object([
                        "name": .string("Lab LaserWriter"),
                        "target": .string("Lab LaserWriter:LaserWriter"),
                        "type": .string("laserwriter"),
                    ]),
                ]),
            ],
            serviceID: "airprint_test"
        )

        let startObj = try #require(startResult.objectValue)
        #expect(startObj["kind"]?.stringValue == "airprint_bridge")
        #expect(startObj["is_running"]?.boolValue == true)
        let port = try #require(startObj["port"]?.intValue)
        #expect(port > 0)

        let listed = await backend.listServices(kind: "airprint_bridge")
        #expect(listed.objectValue?["count"]?.intValue == 1)

        let printersRes = try await backend.serviceAction(serviceID: "airprint_test", action: "list_printers", params: nil)
        #expect(printersRes.objectValue?["count"]?.intValue == 1)

        let jobsRes = try await backend.serviceAction(serviceID: "airprint_test", action: "list_jobs", params: nil)
        #expect(jobsRes.objectValue?["count"]?.intValue == 0)

        let stopRes = try await backend.stopService(serviceID: "airprint_test", graceSeconds: nil, message: nil)
        #expect(stopRes.objectValue?["stopped"]?.boolValue == true)
    }
}
#endif
