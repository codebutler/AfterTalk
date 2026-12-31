// RemoteAFPProxyMCPTests.swift
// AfterTalkMCPTests
//
// Tests MCP parser & runtime parity for bridged AFP-over-TCP proxy volumes
// (`proxy_volumes` in `service_start`, `service_status`, and `service_action`
// for `afp_server` / `file_sharing`).

#if !os(WASI)

import Foundation
import Testing
import MCP
import AfterTalkDaemon
@testable import AfterTalkMCP
import AFPProtocol
import AFPServer

@Suite("Remote AFP Proxy Volume MCP Tests (Issue #400)", .serialized)
struct RemoteAFPProxyMCPTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-mcp-proxy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("MCPServiceConfigParser parses proxy_volumes objects, afp:// URLs, and rejects invalid specs")
    func parseMCPProxyVolumes() throws {
        let parsed = try MCPServiceConfigParser.parseAFPServer([
            "server_name": .string("BridgeServer"),
            "enable_tcp": .bool(true),
            "proxy_volumes": .array([
                .object([
                    "host": .string("snowleopard.local"),
                    "port": .int(5480),
                    "volume": .string("Macintosh HD"),
                    "display_name": .string("Snow HD"),
                    "username": .string("alex"),
                    "password": .string("topsecret"),
                    "read_only": .bool(true),
                ]),
                .string("afp://192.168.1.20/Archive?name=NAS+Archive"),
            ]),
        ])

        #expect(parsed.volumes.count == 2)

        #expect(parsed.volumes[0].isRemoteAFP == true)
        #expect(parsed.volumes[0].name == "Snow HD")
        #expect(parsed.volumes[0].readOnly == true)
        #expect(parsed.volumes[0].remoteAFPConfig?.host == "snowleopard.local")
        #expect(parsed.volumes[0].remoteAFPConfig?.port == 5480)
        #expect(parsed.volumes[0].remoteAFPConfig?.remoteVolume == "Macintosh HD")
        #expect(parsed.volumes[0].remoteAFPConfig?.username == "alex")
        #expect(parsed.volumes[0].remoteAFPConfig?.password == "topsecret")
        #expect(parsed.volumes[0].remoteAFPConfig?.isGuest == false)

        #expect(parsed.volumes[1].isRemoteAFP == true)
        #expect(parsed.volumes[1].name == "NAS Archive")
        #expect(parsed.volumes[1].readOnly == false)
        #expect(parsed.volumes[1].remoteAFPConfig?.host == "192.168.1.20")
        #expect(parsed.volumes[1].remoteAFPConfig?.port == 548)
        #expect(parsed.volumes[1].remoteAFPConfig?.isGuest == true)

        // Invalid proxy volume (missing host) throws
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseAFPServer([
                "proxy_volumes": .array([
                    .object(["volume": .string("MissingHost")]),
                ]),
            ])
        }
    }

    @Test("StandaloneMCPBackend starts file_sharing with proxy_volumes, redacts secrets in status, and bridges live AFP reads")
    func liveMCPProxyVolumeEndToEnd() async throws {
        let upstreamRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: upstreamRoot) }
        try Data("Bridged through MCP!".utf8).write(to: upstreamRoot.appendingPathComponent("Hello.txt"))

        // Start real upstream TCP/DSI AFP server
        let upstreamVol = LocalFilesystemVolume(name: "UpstreamData", volumeID: 1, rootPath: upstreamRoot, readOnly: false)
        let upstreamCfg = AFPServerConfig.build(
            serverName: "UpstreamMCP",
            enableAppleTalk: false,
            enableTCP: true,
            tcpHost: "127.0.0.1",
            tcpPort: 0,
            enableBonjour: false,
            enableSLP: false,
            allowGuest: false,
            users: [AFPServerUser(username: "bridge", password: "secret99")]
        )
        let upstreamServer = try await AFPServerCore(config: upstreamCfg, volumes: [upstreamVol])
        let upstreamTask = Task { try? await upstreamServer.start() }
        await upstreamServer.waitUntilListening()
        let upstreamPort = try #require(await upstreamServer.boundTCPPort)

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration())
        defer {
            Task {
                await backend.shutdown()
                await upstreamServer.stop()
                upstreamTask.cancel()
            }
        }

        // Start downstream bridged AFP server via MCP service_start using `file_sharing` alias & `proxy_volumes`
        let startResult = try await backend.startService(
            kind: "file_sharing",
            config: [
                "server_name": .string("MCP Bridge"),
                "enable_appletalk": .bool(false),
                "enable_tcp": .bool(true),
                "tcp_host": .string("127.0.0.1"),
                "tcp_port": .int(0),
                "enable_bonjour": .bool(false),
                "enable_slp": .bool(false),
                "allow_guest": .bool(true),
                "proxy_volumes": .array([
                    .object([
                        "host": .string("127.0.0.1"),
                        "port": .int(Int(upstreamPort)),
                        "volume": .string("UpstreamData"),
                        "display_name": .string("Bridged Share"),
                        "username": .string("bridge"),
                        "password": .string("secret99"),
                        "read_only": .bool(false),
                    ]),
                ]),
            ],
            serviceID: "bridge_svc"
        )
        #expect(startResult.objectValue?["service_id"]?.stringValue == "bridge_svc")

        // Verify service_status exposes proxy_volumes and NEVER leaks password
        let status = try await backend.serviceStatus(serviceID: "bridge_svc")
        let statusText = "\(status)"
        #expect(!statusText.contains("secret99"))
        let proxyArr = try #require(status.objectValue?["proxy_volumes"]?.arrayValue)
        #expect(proxyArr.count == 1)
        #expect(proxyArr[0].objectValue?["display_name"]?.stringValue == "Bridged Share")
        #expect(proxyArr[0].objectValue?["host"]?.stringValue == "127.0.0.1")
        #expect(proxyArr[0].objectValue?["volume"]?.stringValue == "UpstreamData")

        // Verify service_action("list_volumes") reports kind == "remote_afp"
        let listRes = try await backend.serviceAction(serviceID: "bridge_svc", action: "list_volumes", params: nil)
        let listedVols = try #require(listRes.objectValue?["volumes"]?.arrayValue)
        #expect(listedVols.count == 1)
        #expect(listedVols[0].objectValue?["kind"]?.stringValue == "remote_afp")
        #expect(listedVols[0].objectValue?["is_remote_afp"]?.boolValue == true)

        // Connect a real AFP client to the MCP-started bridge server and read the file from upstream!
        let bridgePort = try #require(status.objectValue?["config"]?.objectValue?["tcp_port"]?.intValue)
        let client = AFPClient(host: "127.0.0.1", port: UInt16(bridgePort))
        try await client.connect()
        try await client.loginGuest()
        let volID = try await client.openVolume(name: "Bridged Share")
        let items = try await client.enumerate(volumeID: volID, directoryID: 2)
        #expect(items.map(\.name) == ["Hello.txt"])

        let fork = try await client.openFork(volumeID: volID, directoryID: 2, path: "Hello.txt", accessMode: .readOnly)
        let data = try await client.readExt(forkRefNum: fork, offset: 0, length: 1024)
        #expect(data == Data("Bridged through MCP!".utf8))
        try await client.closeFork(fork)
        await client.disconnect()

        // Verify live service_action("add_volume") adds a second bridged read-only proxy volume
        let addRes = try await backend.serviceAction(
            serviceID: "bridge_svc",
            action: "add_volume",
            params: [
                "kind": .string("remote_afp"),
                "host": .string("127.0.0.1"),
                "port": .int(Int(upstreamPort)),
                "volume": .string("UpstreamData"),
                "display_name": .string("Bridged RO"),
                "username": .string("bridge"),
                "password": .string("secret99"),
                "read_only": .bool(true),
            ]
        )
        #expect(addRes.objectValue?["ok"]?.boolValue == true)
        #expect(addRes.objectValue?["kind"]?.stringValue == "remote_afp")
        #expect(addRes.objectValue?["is_read_only"]?.boolValue == true)

        _ = try await backend.stopService(serviceID: "bridge_svc", graceSeconds: nil, message: nil)
        await upstreamServer.stop()
        upstreamTask.cancel()
    }
}

#endif // !os(WASI)
