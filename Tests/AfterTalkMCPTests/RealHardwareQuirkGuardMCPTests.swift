// RealHardwareQuirkGuardMCPTests.swift
// AfterTalkMCPTests
//
// Tests covering MCP configuration parsing and service lifecycle parity for
// Issue #353 real-hardware AppleTalk & AFP quirk guards.

#if !os(WASI)
import Foundation
import Testing
import MCP
import AfterTalkDaemon
@testable import AfterTalkMCP
import AFPServer
import AppleTalkCore
import AppleTalkRouter
import Shared
import Utilities

@Suite("MCP Parity for Real-Hardware AppleTalk & AFP Quirk Guards (#353)")
struct RealHardwareQuirkGuardMCPTests {

    @Test("MCPServiceConfigParser.parseAFPServer parses legacy caps, UAM policy, encoding, normalization, and Fix-a-Fork")
    func parseAFPServerQuirkGuards() throws {
        let parsed = try MCPServiceConfigParser.parseAFPServer([
            "server_name": .string("RetroHost"),
            "enable_tcp": .bool(true),
            "enable_appletalk": .bool(true),
            "auth_user": .string("mac"),
            "auth_pass": .string("secret"),
            "legacy_volume_cap": .string("4gb"),
            "fix_a_fork": .bool(true),
            "uam_policy": .string("strict-tcp"),
            "mac_encoding": .string("shift-jis"),
            "unicode_normalization": .string("nfd"),
            "volumes": .array([
                .object([
                    "local_path": .string("/tmp/sys7"),
                    "name": .string("Sys7"),
                    "legacy_volume_cap": .string("2gb"),
                ]),
                .object([
                    "local_path": .string("/tmp/os9"),
                    "name": .string("OS9"),
                    "fix_a_fork": .bool(false),
                ]),
            ]),
        ])

        #expect(parsed.config.macEncoding == .shiftJIS)
        #expect(parsed.config.unicodeNormalization == .nfd)
        #expect(parsed.config.transportUAMPolicy == .strictTCP)
        #expect(parsed.config.advertisedUAMs(for: .localLAN, transport: .tcp) == [AFPServerUAM.dhx2.rawValue])
        #expect(parsed.config.advertisedUAMs(for: .localLAN, transport: .localTalk).contains(AFPServerUAM.guest.rawValue))

        #expect(parsed.volumes.count == 2)
        #expect(parsed.volumes[0].legacyVolumeSizeCap == .cap2GB)
        #expect(parsed.volumes[0].autoRestoreTypeCreator == true)
        #expect(parsed.volumes[1].legacyVolumeSizeCap == .cap4GB)
        #expect(parsed.volumes[1].autoRestoreTypeCreator == false)

        // Invalid quirk guard values throw structured invalidArgument errors
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseAFPServer([
                "legacy_volume_cap": .string("99tb"),
                "volumes": .array([.object(["local_path": .string("/tmp"), "name": .string("V")])]),
            ])
        }
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseAFPServer([
                "mac_encoding": .string("ebcdic"),
                "volumes": .array([.object(["local_path": .string("/tmp"), "name": .string("V")])]),
            ])
        }
    }

    @Test("MCPServiceConfigParser.parseRouter & TransportSpec support TashTalk auto discovery and hotplug toggle")
    func parseRouterAndTransportSpecTashTalk() throws {
        let routerCfg = try MCPServiceConfigParser.parseRouter([
            "ports": .array([.string("tashtalk:300:LocalTalk")]),
            "tashtalk_hotplug": .bool(false),
        ])
        #expect(routerCfg.ports.count == 1)
        #expect(routerCfg.ports[0].kind == .tashTalk)
        #expect(routerCfg.ports[0].interface == "auto")
        #expect(routerCfg.ports[0].tashTalkHotplugEnabled == false)

        let txSpec = TransportSpec(type: "tashtalk")
        let resolved = try txSpec.resolveNetworkTransport()
        #expect(resolved.transport == .appleTalk(TashTalkLink(device: "auto")))
        // The address form of a device is accepted here and in daemon.json.
        let device = try TransportSpec(type: "tashtalk", serialDevice: "tashtalk:///dev/ttyUSB0").resolveNetworkTransport()
        #expect(device.transport == .appleTalk(TashTalkLink(device: "/dev/ttyUSB0")))
    }

    @Test("StandaloneMCPBackend afp_server start/list_volumes/update_volume exposes quirk guard metadata")
    func standaloneMCPBackendAFPQuirkGuards() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-mcp-quirk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = StandaloneMCPBackend()
        let started = try await backend.startService(
            kind: "afp_server",
            config: [
                "server_name": .string("MCPQuirkSrv"),
                "enable_tcp": .bool(true),
                "enable_appletalk": .bool(false),
                "tcp_host": .string("127.0.0.1"),
                "tcp_port": .int(0),
                "enable_bonjour": .bool(false),
                "enable_slp": .bool(false),
                "auth_user": .string("tester"),
                "auth_pass": .string("pw123456"),
                "uam_policy": .string("strict-tcp"),
                "mac_encoding": .string("shift-jis"),
                "unicode_normalization": .string("preserve"),
                "volumes": .array([
                    .object([
                        "local_path": .string(dir.path),
                        "name": .string("TestVol"),
                        "legacy_volume_cap": .string("2gb"),
                        "fix_a_fork": .bool(true),
                    ]),
                ]),
            ],
            serviceID: "afp_quirk_test"
        )
        defer {
            Task { _ = try? await backend.stopService(serviceID: "afp_quirk_test", graceSeconds: nil, message: nil) }
        }

        let cfgObj = started.objectValue?["config"]?.objectValue
        #expect(cfgObj?["mac_encoding"]?.stringValue == "shift-jis")
        #expect(cfgObj?["unicode_normalization"]?.stringValue == "preserve")
        #expect(cfgObj?["tcp_uams"]?.arrayValue?.compactMap(\.stringValue) == [AFPServerUAM.dhx2.rawValue])

        let listed = try await backend.serviceAction(serviceID: "afp_quirk_test", action: "list_volumes", params: nil)
        let firstVol = listed.objectValue?["volumes"]?.arrayValue?.first?.objectValue
        #expect(firstVol?["legacy_volume_cap"]?.stringValue == "2gb")
        #expect(firstVol?["fix_a_fork"]?.boolValue == true)

        // Update legacy cap and Fix-a-Fork live via service_action
        let updated = try await backend.serviceAction(
            serviceID: "afp_quirk_test",
            action: "update_volume",
            params: [
                "name": .string("TestVol"),
                "legacy_volume_cap": .string("4gb"),
                "fix_a_fork": .bool(false),
            ]
        )
        #expect(updated.objectValue?["ok"]?.boolValue == true)

        let listedAfter = try await backend.serviceAction(serviceID: "afp_quirk_test", action: "list_volumes", params: nil)
        let afterVol = listedAfter.objectValue?["volumes"]?.arrayValue?.first?.objectValue
        #expect(afterVol?["legacy_volume_cap"]?.stringValue == "4gb")
        #expect(afterVol?["fix_a_fork"]?.boolValue == false)

        _ = try await backend.stopService(serviceID: "afp_quirk_test", graceSeconds: nil, message: nil)
    }
}
#endif
