// SharedConfigAndParityTests.swift
// AfterTalkMCPTests
//
// Tests covering Issue #169 shared single-source-of-truth service configuration
// builders across all 8 services, `MCPServiceConfigParser` parity, and newly
// added CLI/MCP feature-parity capabilities (`afp_change_password`, `time_query`,
// `'SIZE'` resource decoding, read-only `ana_command` gating, and `service_action`).

#if !os(WASI)
import Foundation
import Testing
import TestSupport
import MCP
import AfterTalkDaemon
import AfterTalkClient
@testable import AfterTalkMCP
import AFPProtocol
import AFPServer
import AppleNetworkAssistant
import AppleTalkCore
import AppleTalkRouter
import ARAPServer
import ClassicMacArchives
import MacIPGateway
import NetBootServer
import PAPProtocol
import RetroProxy
import TimeServer
import Utilities

@Suite("Shared Service Config Builders & MCP Feature Parity")
struct SharedConfigAndParityTests {

    // MARK: - 1. Shared Library Configuration Builders (Single Source of Truth)

    @Test("AFPServerConfig.build enforces consistent defaults, UAMs, LocalTalk network, and change-password store")
    func testAFPServerConfigBuilder() {
        let users = AFPServerConfig.makeUsers(
            username: "  alice  ",
            password: "secret",
            additional: [(username: "bob", password: "pw2")]
        )
        #expect(users.count == 2)
        #expect(users[0].username == "alice")

        let cfg = AFPServerConfig.build(
            serverName: "  ",
            interface: LToUDPConstants.interfaceString(),
            network: 0xFF00,
            enableAppleTalk: true,
            enableTCP: true,
            users: users,
            savePassword: { _, _ in },
            minimumPasswordLength: 6,
            disallowSamePassword: true,
            loginMessage: "Welcome to AfterTalk"
        )
        #expect(cfg.serverName == AFPServerConfig.Defaults.serverName)
        #expect(cfg.network == 0) // LocalTalk normalizes network to 0
        #expect(cfg.supportsPasswordChange == true)
        #expect(cfg.userStore != nil)
        #expect(cfg.supportedUAMs == AFPServerUAM.allNames)
        #expect(cfg.minimumPasswordLength == 6)
        #expect(cfg.disallowSamePassword == true)
        #expect(cfg.loginMessage == "Welcome to AfterTalk")

        let noChg = AFPServerConfig.build(users: users, allowChangePassword: false, savePassword: { _, _ in })
        #expect(noChg.supportsPasswordChange == false)
        #expect(noChg.userStore == nil)
    }

    @Test("MCPServiceConfigParser.parseAFPServer parses per-volume and default Time Machine & quota options")
    func testMCPAFPServerTimeMachineConfigParsing() throws {
        let parsed = try MCPServiceConfigParser.parseAFPServer([
            "server_name": .string("BackupHost"),
            "enable_tcp": .bool(true),
            "volumes": .array([
                .object([
                    "local_path": .string("/tmp/tm"),
                    "name": .string("Time Machine"),
                    "time_machine": .bool(true),
                    "quota_mb": .int(512_000),
                ]),
                .object([
                    "local_path": .string("/tmp/ro"),
                    "name": .string("Archive"),
                    "read_only": .bool(true),
                    "time_machine": .bool(true), // clamped to false because read_only == true
                ]),
            ]),
        ])
        #expect(parsed.volumes.count == 2)
        #expect(parsed.volumes[0].isTimeMachineTarget == true)
        #expect(parsed.volumes[0].quotaMegabytes == 512_000)
        #expect(parsed.volumes[1].isReadOnly == true)
        #expect(parsed.volumes[1].isTimeMachineTarget == false)
        #expect(parsed.volumes[1].quotaMegabytes == nil)
    }

    @Test("RetroHTTPProxyConfiguration.build & TLSBridgeRuleBuilder share 0.0.0.0 bind default and validate Wayback dates")
    func testRetroProxyConfigBuilder() throws {
        let cfg = try RetroHTTPProxyConfiguration.build(
            bindHost: "",
            transformMode: .retro,
            maxImageWidth: 512
        )
        #expect(cfg.bindHost == "0.0.0.0")
        #expect(cfg.port == 1984)
        #expect(cfg.transformMode == .retro)
        #expect(cfg.maxImageWidth == 512)
        #expect(RetroTransformMode.parse("readability") == .retro)
        #expect(RetroTransformMode.parse("archive") == .wayback)
        #expect(RetroTransformMode.parse("downgrade") == .passthrough)

        #expect(throws: RetroProxyConfigError.invalidWaybackDate("bad-date")) {
            _ = try RetroHTTPProxyConfiguration.build(transformMode: .wayback, waybackDate: "bad-date")
        }

        let rules = try TLSBridgeRuleBuilder.build(
            presets: ["irc"],
            forwardSpecs: ["1587:smtp.example.com:587:smtp"],
            localHost: "127.0.0.1"
        )
        #expect(rules.count == 2)
        #expect(rules[0].localPort == 6667)
        #expect(rules[1].localPort == 1587)
        #expect(rules[1].startTLS == .smtp)
        #expect(rules[1].localHost == "127.0.0.1")
    }

    @Test("PrintServerServiceConfiguration.build handles multi-printer sets, all, green-bar, and LPR")
    func testPrintServerConfigBuilder() throws {
        let cfg = try PrintServerServiceConfiguration.build(
            printerName: "Studio",
            printerTypeTokens: ["all"],
            zone: "Design",
            maxConcurrentJobs: 3,
            greenBarPaper: true,
            enableLPR: true,
            lprBindHost: "127.0.0.1",
            lprPort: 1515
        )
        #expect(cfg.printerTypes.count == ClassicPrinterType.hostable.count)
        #expect(cfg.processingOptions.greenBarPaper == true)

        let papConfigs = cfg.buildPAPConfigurations()
        #expect(papConfigs.count == ClassicPrinterType.hostable.count)
        #expect(papConfigs.allSatisfy { $0.zone == "Design" && $0.maxConcurrentJobs == 3 })

        let lprCfg = cfg.buildLPRConfiguration()
        #expect(lprCfg.bindHost == "127.0.0.1")
        #expect(lprCfg.port == 1515)
    }

    @Test("TimeServerServiceConfiguration.build defaults to .local and standalone socket 204")
    func testTimeServerConfigBuilder() throws {
        let cfg = try TimeServerServiceConfiguration.build()
        #expect(cfg.enableTimeLord == true)
        #expect(cfg.enableSNTP == true)
        #expect(cfg.timeZoneMode == .local)
        #expect(cfg.resolvedTimeLordSocket == TimeLordConstants.defaultStandaloneSocket)
        #expect(cfg.resolvedTimeLordSocket == 204)
        #expect(cfg.buildSNTPConfiguration().host == "0.0.0.0")
        #expect(cfg.buildSNTPConfiguration().port == 123)

        #expect(throws: TimeServerConfigError.noProtocolsEnabled) {
            _ = try TimeServerServiceConfiguration.build(enableTimeLord: false, enableSNTP: false)
        }
    }

    @Test("MacIPGatewayConfiguration, ARAPServerConfiguration, AppleTalkRouterConfig & NetBootServerConfiguration builders")
    func testRemainingServiceBuilders() throws {
        let macip = try MacIPGatewayConfiguration.build(
            gatewayName: "Lab MacIP",
            zone: "Lab",
            subnetCIDR: "10.99.0.0/24",
            poolStart: "10.99.0.50",
            poolEnd: "10.99.0.99",
            dnsServer: "8.8.8.8",
            secondaryDNSServer: "1.1.1.1",
            socket: 73,
            mtu: 576,
            leaseDuration: 1800,
            enableICMPProxy: false
        )
        #expect(macip.zone == "Lab")
        #expect(macip.socket == 73)
        #expect(macip.secondaryDNSServer?.description == "1.1.1.1")
        #expect(macip.enableICMPProxy == false)

        let arap = try ARAPServerConfiguration.build(
            serialDevicePath: "/dev/tty.test",
            serialBaudRate: 115200,
            enableTCP: true,
            tcpPort: 2324,
            modemMode: .physicalModemAnswer,
            physicalModemInit: "ATZ",
            network: 510,
            zone: "Remote",
            banner: "Hello ARAP",
            allowGuest: false,
            users: [ARAPUserAccount(username: "pb", password: "pw")],
            maxConnectTimeSeconds: 3600
        )
        #expect(arap.physicalModemInit == "ATZ\r")
        #expect(arap.network == 510)
        #expect(arap.authPolicy.allowGuest == false)
        #expect(arap.authPolicy.users.count == 1)

        let router = try AppleTalkRouterConfig.build(
            portSpecs: ["en0:100-105:Eng", "udp://127.0.0.1:15000:110-115:QEMU", "ltoudp:200:Local"],
            aurpPeers: ["router.example.com:387"],
            aurpPassiveOnly: true,
            phase1TransitionRouting: true
        )
        #expect(router.ports.count == 4)
        #expect(router.phase1TransitionRouting == true)
        #expect(router.ports[0].phase1TransitionEnabled == true)
        #expect(router.ports[1].kind == .udpEthernet)
        #expect(router.ports[1].isExtended == true)
        #expect(router.ports[1].phase1TransitionEnabled == true)
        #expect(router.ports[2].isExtended == false)
        #expect(router.ports[3].passiveOnly == true)

        let mcpRouter = try MCPServiceConfigParser.parseRouter([
            "ports": .array([
                .string("en0:100-105:Eng"),
                .string("udp-eth://127.0.0.1:15000:110-115:QEMU Lab"),
                .object([
                    "kind": .string("udp-eth"),
                    "interface": .string("127.0.0.1:15001"),
                    "seed_mode": .string("seed"),
                    "network_range": .string("120-125"),
                    "zones": .array([.string("QEMU Direct")]),
                ]),
                .string("ltoudp:200:Local"),
            ]),
            "phase1_transition_routing": .bool(true),
        ])
        #expect(mcpRouter.phase1TransitionRouting == true)
        #expect(mcpRouter.ports.count == 4)
        // Structured ports come first (additionalPorts), followed by string portSpecs:
        let structuredUDP = try #require(mcpRouter.ports.first(where: { $0.interface == "udp://127.0.0.1:15001" }))
        #expect(structuredUDP.kind == .udpEthernet)
        #expect(structuredUDP.networkRange == AppleTalkNetworkRange(start: 120, end: 125))
        #expect(structuredUDP.zones == ["QEMU Direct"])
        #expect(structuredUDP.phase1TransitionEnabled == true)

        let stringUDP = try #require(mcpRouter.ports.first(where: { $0.interface == "udp-eth://127.0.0.1:15000" }))
        #expect(stringUDP.kind == .udpEthernet)
        #expect(stringUDP.networkRange == AppleTalkNetworkRange(start: 110, end: 115))
        #expect(stringUDP.zones == ["QEMU Lab"])
        #expect(stringUDP.phase1TransitionEnabled == true)

        let stringEth = try #require(mcpRouter.ports.first(where: { $0.interface == "en0" }))
        #expect(stringEth.kind == .etherTalk)
        #expect(stringEth.phase1TransitionEnabled == true)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-nb-test-\(UUID().uuidString)")
        let clientsDir = tmpDir.appendingPathComponent("NetBootClients/NetBoot001", isDirectory: true)
        try FileManager.default.createDirectory(at: clientsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try Data(repeating: 0xAA, count: 128).write(to: clientsDir.appendingPathComponent("Shadow.img"))

        let nb = try NetBootServerConfiguration.build(
            imagesDirectoryPath: tmpDir.path,
            serverIP: "172.29.84.10",
            enableNetBoot1: true,
            netBoot1IPRange: "172.29.84.200-172.29.84.219",
            netBoot1Reservations: ["00:05:02:8a:14:c2=172.29.84.201"],
            netBoot1SubnetMask: "255.255.255.0"
        )
        #expect(nb.netBoot1.isEnabled == true)
        #expect(nb.netBoot1.reservations.count == 1)
        let shadows = NetBootClientShadowInfo.scan(clientsDirectory: tmpDir.appendingPathComponent("NetBootClients"))
        #expect(shadows.count == 1)
        #expect(shadows[0].sizeBytes == 128)

        // Apple IIgs / IIe (a2boot) standalone MCP config parsing
        let a2Parsed = try MCPServiceConfigParser.parseNetBoot([
            "server_name": .string("Apple2Lab"),
            "apple2": .object([
                "enabled": .bool(true),
                "boot_dir": .string(tmpDir.path),
                "interface": .string("ltoudp:239.192.76.84:1954"),
                "zone": .string("*"),
                "socket": .int(3),
                "enable_afp": .bool(true),
                "volume_name": .string("GSOS Boot"),
                "allow_guest": .bool(true),
            ]),
        ])
        #expect(a2Parsed.enablePowerPCNetBoot == false)
        #expect(a2Parsed.apple2.isEnabled == true)
        #expect(a2Parsed.apple2.socket == 3)
        #expect(a2Parsed.apple2.afpVolumeName == "GSOS Boot")
        #expect(a2Parsed.hasExplicitAFPCredentials == false)

        // Apple II non-guest MCP config with explicit credentials resolved via AFTERTALK_* env var
        unsafe setenv("AFTERTALK_TEST_A2_PW", "prodos88", 1)
        defer { unsafe unsetenv("AFTERTALK_TEST_A2_PW") }
        let a2AuthParsed = try MCPServiceConfigParser.parseNetBoot([
            "server_name": .string("Apple2Auth"),
            "apple2": .object([
                "enabled": .bool(true),
                "boot_dir": .string(tmpDir.path),
                "interface": .string("ltoudp:239.192.76.84:1954"),
                "enable_afp": .bool(true),
                "allow_guest": .bool(false),
                "afp_username": .string("iigsuser"),
                "afp_password_env": .string("AFTERTALK_TEST_A2_PW"),
            ]),
        ])
        #expect(a2AuthParsed.apple2.afpAllowGuest == false)
        #expect(a2AuthParsed.hasExplicitAFPCredentials == true)
        #expect(a2AuthParsed.resolvedApple2AFPCredentials?.username == "iigsuser")
        #expect(a2AuthParsed.resolvedApple2AFPCredentials?.password == "prodos88")
        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseNetBoot([
                "apple2": .object([
                    "enabled": .bool(true),
                    "boot_dir": .string(tmpDir.path),
                    "afp_username": .string("iigsuser"),
                    "afp_password_env": .string("HOME"),
                ]),
            ])
        }
    }

    // MARK: - 2. MCPServiceConfigParser Parity (No Standalone vs GUI vs CLI Drift)

    @Test("MCPServiceConfigParser applies canonical defaults across Retro Proxy, AFP, Print, Time, ARAP, and NetBoot")
    func testMCPServiceConfigParserDefaults() throws {
        // Retro Proxy defaults to 0.0.0.0 (not 127.0.0.1!) and accepts transform_mode/transform/mode aliases
        let retro = try MCPServiceConfigParser.parseRetroProxy([
            "transform_mode": .string("retro"),
            "max_image_width": .int(480),
            "tls_presets": .array([.string("irc")]),
        ])
        #expect(retro.httpConfig.bindHost == "0.0.0.0")
        #expect(retro.httpConfig.transformMode == .retro)
        #expect(retro.httpConfig.maxImageWidth == 480)
        #expect(retro.enableTLS == true)
        #expect(retro.tlsRules.count == 1)

        // A password in the configuration can't be replaced, so nobody is offered to change it
        let afp = try MCPServiceConfigParser.parseAFPServer(
            [
                "auth_user": .string("macuser"),
                "auth_pass": .string("macpass"),
                "login_message": .string("Hi Classic Mac"),
                "volumes": .array([.object(["local_path": .string("/tmp"), "name": .string("Tmp")])]),
            ]
        )
        #expect(afp.config.supportsPasswordChange == false)
        #expect(afp.config.loginMessage == "Hi Classic Mac")

        // Print Server supports all 5 types + green_bar + png output mode
        let printCfg = try MCPServiceConfigParser.parsePrintServer(
            [
                "printer_types": .array([.string("laserwriter"), .string("imagewriter")]),
                "green_bar": .bool(true),
                "output_mode": .string("png"),
            ],
            kind: "print_server"
        )
        #expect(printCfg.serviceConfig.printerTypes == [.laserWriter, .imageWriterII])
        #expect(printCfg.serviceConfig.greenBarPaper == true)
        #expect(printCfg.outputModeName == "png")

        // Time Server uses canonical standalone socket 204 & .local timezone default
        let timeCfg = try MCPServiceConfigParser.parseTimeServer([
            "enable_timelord": .bool(true),
            "enable_sntp": .bool(true),
        ])
        #expect(timeCfg.serviceConfig.resolvedTimeLordSocket == 204)
        #expect(timeCfg.serviceConfig.timeZoneMode == .local)
    }

    // MARK: - 3. Live MCP Parity Capabilities

    @Test("MCP afp_change_password updates live AFP server password and allows login with new password")
    func testMCPAFPChangePasswordLive() async throws {
        let volDir = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-chgpw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: volDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: volDir) }

        let vault = EncryptedFileCredentialStore(vaultURL: volDir.appendingPathComponent(".vault/credentials.enc"))
        try vault.setSecret("oldpass1", forKey: "afp.alice")
        let backend = StandaloneMCPBackend(
            configuration: MCPConfiguration(mode: .standalone), daemonSupervisor: DaemonSupervisor(credentialStore: vault)
        )
        defer { Task { await backend.shutdown() } }

        let started = try await backend.startService(
            kind: "afp_server",
            config: [
                "server_name": .string("ChgPwMac"),
                "volumes": .array([.object(["local_path": .string(volDir.path), "name": .string("Share")])]),
                "enable_appletalk": .bool(false),
                "enable_tcp": .bool(true),
                "tcp_port": .int(0),
                "enable_bonjour": .bool(false),
                "enable_slp": .bool(false),
                "allow_guest": .bool(false),
                "auth_user": .string("alice"),
                "auth_pass_secret": .string("afp.alice"),
            ],
            serviceID: "afp_chgpw"
        )
        let port = try #require(started.objectValue?["config"]?.objectValue?["tcp_port"]?.intValue)

        let oldKey = "AFTERTALK_TEST_OLD_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let newKey = "AFTERTALK_TEST_NEW_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        setenv(oldKey, "oldpass1", 1)
        setenv(newKey, "newpass2", 1)
        defer {
            unsetenv(oldKey)
            unsetenv(newKey)
        }

        let res = try await backend.changeAFPPassword(
            savedServer: nil,
            transport: TransportSpec(type: "tcp", host: "127.0.0.1", port: UInt16(port)),
            username: "alice",
            oldPasswordEnv: oldKey,
            newPasswordEnv: newKey,
            uam: nil
        )
        #expect(res.objectValue?["changed"]?.boolValue == true)
        // The next start uses the new password.
        #expect(try vault.getSecret(forKey: "afp.alice") == "newpass2")

        // Verify login now succeeds with the new password
        let conn = try await backend.connectAFP(
            savedServer: nil,
            transport: TransportSpec(type: "tcp", host: "127.0.0.1", port: UInt16(port)),
            credentials: CredentialRef(mode: "env", username: "alice", passwordEnv: newKey),
            volume: "Share",
            readOnly: false,
            openInGUI: false,
            uam: nil
        )
        let sid = try #require(conn.objectValue?["session_id"]?.stringValue)
        _ = try await backend.disconnectAFP(sessionID: sid)
        _ = try await backend.stopService(serviceID: "afp_chgpw", graceSeconds: nil, message: nil)
    }

    @Test("MCP time_query queries live ephemeral SNTP time_server")
    func testMCPTimeQuerySNTPLive() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        defer { Task { await backend.shutdown() } }

        let started = try await backend.startService(
            kind: "time_server",
            config: [
                "enable_timelord": .bool(false),
                "enable_sntp": .bool(true),
                "sntp_host": .string("127.0.0.1"),
                "sntp_port": .int(0),
            ],
            serviceID: "time_test"
        )
        let boundPort = try #require(started.objectValue?["sntp"]?.objectValue?["port"]?.intValue)
        #expect(boundPort > 0)

        let queried = try await backend.queryTime(
            protocolMode: "sntp",
            target: "127.0.0.1",
            transport: nil,
            zone: nil,
            port: UInt16(boundPort),
            ntpVersion: 4,
            localTime: false,
            timeoutSeconds: 2.0
        )
        #expect(queried.objectValue?["protocol"]?.stringValue == "sntp")
        #expect(queried.objectValue?["stratum"]?.intValue == 1)
        _ = try await backend.stopService(serviceID: "time_test", graceSeconds: nil, message: nil)
    }

    @Test("MCP mac_read_resource decodes Classic Mac 'SIZE' resource flags and partition sizes")
    func testMCPReadSIZEResource() async throws {
        // Build minimal ResourceFork containing SIZE ID -1: flags=0x58E0, preferred=1_048_576, min=524_288
        func be16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }
        func be32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8((v >> 24) & 0xFF)); d.append(UInt8((v >> 16) & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }

        var sizePayload = Data()
        be16(&sizePayload, 0x58E0) // suspendResume + canBackground + activateOnFG + 32bit + HLE + remoteHLE
        be32(&sizePayload, 1_048_576)
        be32(&sizePayload, 524_288)

        var resData = Data()
        be32(&resData, UInt32(sizePayload.count))
        resData.append(sizePayload)

        let typeListOffset: UInt16 = 28
        var typeList = Data()
        be16(&typeList, 0) // 1 type - 1
        typeList.append(contentsOf: "SIZE".utf8)
        be16(&typeList, 0) // 1 item - 1
        be16(&typeList, 10) // refList offset from typeList start (2 + 8)

        var refList = Data()
        be16(&refList, UInt16(bitPattern: Int16(-1)))
        be16(&refList, 0xFFFF)
        refList.append(contentsOf: [0, 0, 0, 0])
        be32(&refList, 0)

        let nameListOffset = typeListOffset + UInt16(typeList.count + refList.count)
        var map = Data(count: 24)
        be16(&map, typeListOffset)
        be16(&map, nameListOffset)
        map.append(typeList)
        map.append(refList)

        let dataOffset: UInt32 = 256
        let mapOffset: UInt32 = dataOffset + UInt32(resData.count)
        var fork = Data()
        be32(&fork, dataOffset)
        be32(&fork, mapOffset)
        be32(&fork, UInt32(resData.count))
        be32(&fork, UInt32(map.count))
        fork.append(Data(count: Int(dataOffset) - fork.count))
        fork.append(resData)
        fork.append(map)

        // Wrap in MacBinary III so it works identically on macOS and Linux
        let tmpBin = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-size-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmpBin) }
        let file = ClassicMacFile(filename: "App", fileType: FourCharCode("APPL"), creator: FourCharCode("TEST"), dataFork: Data(), resourceFork: fork)
        try MacBinary.encode(file, version: .v3).write(to: tmpBin)

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let (payload, _) = try await backend.readResource(
            target: .archive(source: .local(path: tmpBin.path), path: nil),
            resourceType: "SIZE",
            resourceID: -1,
            format: "auto"
        )
        let obj = try #require(payload.objectValue)
        #expect(obj["decoded_kind"]?.stringValue == "SIZE")
        #expect(obj["preferred_bytes"]?.intValue == 1_048_576)
        #expect(obj["minimum_bytes"]?.intValue == 524_288)
        #expect(obj["is_32bit_compatible"]?.boolValue == true)
        #expect(obj["is_high_level_event_aware"]?.boolValue == true)
    }

    @Test("MCP mac_read_resource decodes ResEdit DLOG/CURS/cfrg and disassembles 68K CODE with A-line traps")
    func testMCPReadResEditAnd68KDisasm() async throws {
        func be16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }
        func be32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8((v >> 24) & 0xFF)); d.append(UInt8((v >> 16) & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8(v & 0xFF))
        }

        // Build a resource fork with CODE #1 (LINK/InitGraf/RTS) and CURS #128
        var code1 = Data()
        be16(&code1, 0); be16(&code1, 1) // 4-byte segment header
        be16(&code1, 0x4E56); be16(&code1, 0xFFF8) // LINK A6,#-$08
        be16(&code1, 0xA86E) // _InitGraf
        be16(&code1, 0x4E5E) // UNLK A6
        be16(&code1, 0x4E75) // RTS

        var curs = Data(count: 68)
        curs[0] = 0xFF; curs[32] = 0xFF
        curs[65] = 2; curs[67] = 3

        var resData = Data()
        let codeOff = resData.count
        be32(&resData, UInt32(code1.count)); resData.append(code1)
        let cursOff = resData.count
        be32(&resData, UInt32(curs.count)); resData.append(curs)

        // Map with 2 types: CODE, CURS
        let typeListOffset: UInt16 = 28
        var typeList = Data()
        be16(&typeList, 1) // 2 types - 1
        typeList.append(contentsOf: "CODE".utf8); be16(&typeList, 0); be16(&typeList, 18) // 2 + 16
        typeList.append(contentsOf: "CURS".utf8); be16(&typeList, 0); be16(&typeList, 30) // 18 + 12

        var refList = Data()
        // CODE #1
        be16(&refList, 1); be16(&refList, 0xFFFF); be32(&refList, UInt32(codeOff)); be32(&refList, 0)
        // CURS #128
        be16(&refList, 128); be16(&refList, 0xFFFF); be32(&refList, UInt32(cursOff)); be32(&refList, 0)

        let nameListOffset = typeListOffset + UInt16(typeList.count + refList.count)
        var map = Data(count: 24)
        be16(&map, typeListOffset); be16(&map, nameListOffset)
        map.append(typeList); map.append(refList)

        let dataOffset: UInt32 = 256
        let mapOffset: UInt32 = dataOffset + UInt32(resData.count)
        var fork = Data()
        be32(&fork, dataOffset); be32(&fork, mapOffset); be32(&fork, UInt32(resData.count)); be32(&fork, UInt32(map.count))
        fork.append(Data(count: Int(dataOffset) - fork.count))
        fork.append(resData); fork.append(map)

        let tmpBin = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-resedit-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmpBin) }
        let file = ClassicMacFile(filename: "DemoApp", fileType: FourCharCode("APPL"), creator: FourCharCode("DEMO"), dataFork: Data(), resourceFork: fork)
        try MacBinary.encode(file, version: .v3).write(to: tmpBin)

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        let target: FileTarget = .archive(source: .local(path: tmpBin.path), path: nil)

        // 1. CODE #1 auto-disassembly
        let (codePayload, _) = try await backend.readResource(target: target, resourceType: "CODE", resourceID: 1, format: "auto")
        let codeObj = try #require(codePayload.objectValue)
        #expect(codeObj["decoded_kind"]?.stringValue == "code68k")
        #expect(codeObj["assembly"]?.stringValue?.contains("_InitGraf") == true)

        // 2. CURS #128 structured decode + PNG image content
        let (cursPayload, cursMedia) = try await backend.readResource(target: target, resourceType: "CURS", resourceID: 128, format: "auto")
        let cursObj = try #require(cursPayload.objectValue)
        #expect(cursObj["decoded_kind"]?.stringValue == "CURS")
        #expect(cursMedia.count == 1)
    }

    @Test("Read-only MCP mode allows read-only ana_command(status) and blocks mutating ana_command(lock)")
    func testReadOnlyANACommandGating() async throws {
        let agent = ANAMockClientAgent(configuration: ANAMockClientAgent.Configuration(computerName: "RO Test Mac"))
        let port = try await agent.startUDP(port: 0)
        defer { Task { await agent.stop() } }

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone, enabledProfiles: Set(MCPProfile.allCases), readOnly: true))
        let (server, eventTask) = await MCPServerFactory.makeServer(backend: backend)
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = Client(name: "ROClient", version: "1.0.0")
        _ = try await client.connect(transport: clientTransport)

        let statusRes = try await client.callTool(
            name: "ana_command",
            arguments: [
                "target": .string("127.0.0.1:\(port)"),
                "action": .string("status"),
                "transport": .object(["type": .string("udp")]),
                "timeout_seconds": .double(10.0),
            ]
        )
        #expect(statusRes.isError != true)

        let lockRes = try await client.callTool(
            name: "ana_command",
            arguments: [
                "target": .string("127.0.0.1:\(port)"),
                "action": .string("lock"),
                "transport": .object(["type": .string("udp")]),
            ]
        )
        #expect(lockRes.isError == true)

        let chatStartRes = try await client.callTool(
            name: "ana_chat",
            arguments: [
                "target": .string("127.0.0.1:\(port)"),
                "action": .string("start"),
                "transport": .object(["type": .string("udp")]),
            ]
        )
        #expect(chatStartRes.isError == true)

        eventTask.cancel()
        await client.disconnect()
        await server.stop()
        await backend.shutdown()
    }

    @Test("MCP.Value.numericDoubleValue preserves whole-number Doubles round-tripped through JSON")
    func testNumericDoubleValueJSONRoundTrip() throws {
        // JSON encodes Double(10.0) as `10`, which MCP.Value decodes as `.int(10)`.
        // Verify numericDoubleValue still returns 10.0 rather than falling back to defaults.
        let encoded = try JSONEncoder().encode(Value.object([
            "whole_double": .double(10.0),
            "fractional_double": .double(2.5),
            "integer": .int(7),
            "non_numeric": .string("10"),
        ]))
        let decoded = try JSONDecoder().decode(Value.self, from: encoded)
        let obj = try #require(decoded.objectValue)
        #expect(obj["whole_double"]?.numericDoubleValue == 10.0)
        #expect(obj["fractional_double"]?.numericDoubleValue == 2.5)
        #expect(obj["integer"]?.numericDoubleValue == 7.0)
        #expect(obj["non_numeric"]?.numericDoubleValue == nil)
    }

    @Test("MCP service_action supports retro_proxy live logs/presets/config update and stateless arap/netboot queries")
    func testMCPServiceActionsParity() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        defer { Task { await backend.shutdown() } }

        let presets = try await backend.serviceAction(serviceID: "retro_proxy", action: "list_presets", params: nil)
        #expect((presets.objectValue?["presets"]?.arrayValue?.count ?? 0) >= 5)

        let serials = try await backend.serviceAction(serviceID: "arap", action: "list_serial_ports", params: nil)
        #expect(serials.objectValue?["serial_ports"]?.arrayValue != nil)

        _ = try await backend.startService(
            kind: "retro_proxy",
            config: ["http_port": .int(0), "bind_host": .string("127.0.0.1")],
            serviceID: "rp_act"
        )
        let updated = try await backend.serviceAction(
            serviceID: "rp_act",
            action: "update_config",
            params: ["transform_mode": .string("retro"), "max_image_width": .int(512)]
        )
        #expect(updated.objectValue?["transform_mode"]?.stringValue == "retro")
        #expect(updated.objectValue?["max_image_width"]?.intValue == 512)
        let cleared = try await backend.serviceAction(serviceID: "rp_act", action: "clear_log", params: nil)
        #expect(cleared.objectValue?["ok"]?.boolValue == true)
        _ = try await backend.stopService(serviceID: "rp_act", graceSeconds: nil, message: nil)
    }

    @Test("MCPServiceConfigParser.parseARAP and StandaloneMCPBackend expose PPP dial-in config and status")
    func testMCPPPPDialInConfigAndStatusParity() async throws {
        let parsed = try MCPServiceConfigParser.parseARAP([
            "protocol_mode": .string("ppp"),
            "tcp_port": .int(0),
            "tcp_bind_host": .string("127.0.0.1"),
            "ppp_subnet": .string("10.77.0.0/24"),
            "ppp_gateway_ip": .string("10.77.0.1"),
            "ppp_pool_start": .string("10.77.0.20"),
            "ppp_pool_end": .string("10.77.0.40"),
            "ppp_primary_dns": .string("9.9.9.9"),
            "ppp_secondary_dns": .string("1.0.0.1"),
            "ppp_auth_mode": .string("chap"),
            "ppp_mru": .int(1492),
            "allow_guest": .bool(false),
            "auth_user": .string("powerbook"),
            "auth_pass": .string("secret"),
        ])
        #expect(parsed.config.protocolMode == .ppp)
        #expect(parsed.config.pppSubnet.description == "10.77.0.0/24")
        #expect(parsed.config.pppGatewayIP.description == "10.77.0.1")
        #expect(parsed.config.pppPoolRange.lowerBound.description == "10.77.0.20")
        #expect(parsed.config.pppPoolRange.upperBound.description == "10.77.0.40")
        #expect(parsed.config.pppPrimaryDNS.description == "9.9.9.9")
        #expect(parsed.config.pppSecondaryDNS?.description == "1.0.0.1")
        #expect(parsed.config.pppAuthMode == .chap)
        #expect(parsed.config.pppMRU == 1492)

        #expect(throws: AfterTalkMCPError.self) {
            _ = try MCPServiceConfigParser.parseARAP(["protocol_mode": .string("slip")])
        }

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        defer { Task { await backend.shutdown() } }

        let started = try await backend.startService(
            kind: "arap",
            config: [
                "protocol_mode": .string("ppp"),
                "tcp_port": .int(0),
                "tcp_bind_host": .string("127.0.0.1"),
                "ppp_subnet": .string("192.168.205.0/24"),
                "ppp_primary_dns": .string("1.1.1.1"),
                "ppp_secondary_dns": .string("8.8.8.8"),
            ],
            serviceID: "dialin_ppp"
        )
        let obj = try #require(started.objectValue)
        #expect(obj["kind"]?.stringValue == "arap")
        #expect(obj["is_running"]?.boolValue == true)
        #expect(obj["protocol_mode"]?.stringValue == "ppp")
        #expect(obj["ppp_subnet"]?.stringValue == "192.168.205.0/24")
        #expect(obj["ppp_gateway_ip"]?.stringValue == "192.168.205.1")
        #expect(obj["ppp_primary_dns"]?.stringValue == "1.1.1.1")
        #expect(obj["ppp_secondary_dns"]?.stringValue == "8.8.8.8")
        #expect((obj["tcp_bound_port"]?.intValue ?? 0) > 0)

        _ = try await backend.stopService(serviceID: "dialin_ppp", graceSeconds: nil, message: nil)
    }

    @Test("MCP afp_server service_action supports live list_volumes, add_volume, update_volume, and remove_volume")
    func mcpAFPServerLiveVolumeActions() async throws {
        let dir1 = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-live-vol1-\(UUID().uuidString)")
        let dir2 = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-live-vol2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dir1)
            try? FileManager.default.removeItem(at: dir2)
        }

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        defer { Task { await backend.shutdown() } }
        _ = try await backend.startService(
            kind: "afp_server",
            config: [
                "enable_appletalk": .bool(false),
                "enable_tcp": .bool(true),
                "tcp_host": .string("127.0.0.1"),
                "tcp_port": .int(0),
                "enable_bonjour": .bool(false),
                "enable_slp": .bool(false),
                "volumes": .array([
                    .object(["name": .string("First"), "local_path": .string(dir1.path)]),
                ]),
            ],
            serviceID: "afp_live_vol"
        )
        defer {
            Task { _ = try? await backend.stopService(serviceID: "afp_live_vol", graceSeconds: nil, message: nil) }
        }

        let initial = try await backend.serviceAction(serviceID: "afp_live_vol", action: "list_volumes", params: nil)
        #expect(initial.objectValue?["count"]?.intValue == 1)

        let added = try await backend.serviceAction(
            serviceID: "afp_live_vol",
            action: "add_volume",
            params: [
                "name": .string("Second"),
                "local_path": .string(dir2.path),
                "read_only": .bool(false),
                "p2p_audience": .string("trusted_rw"),
            ]
        )
        #expect(added.objectValue?["ok"]?.boolValue == true)
        let secondID = try #require(added.objectValue?["volume_id"]?.intValue)

        let updated = try await backend.serviceAction(
            serviceID: "afp_live_vol",
            action: "update_volume",
            params: [
                "volume_id": .int(secondID),
                "new_name": .string("SecondRenamed"),
                "read_only": .bool(true),
            ]
        )
        #expect(updated.objectValue?["ok"]?.boolValue == true)

        let listed = try await backend.serviceAction(serviceID: "afp_live_vol", action: "list_volumes", params: nil)
        let vols = listed.objectValue?["volumes"]?.arrayValue ?? []
        #expect(vols.count == 2)
        #expect(vols.contains { $0.objectValue?["name"]?.stringValue == "SecondRenamed" && $0.objectValue?["is_read_only"]?.boolValue == true })

        let removed = try await backend.serviceAction(
            serviceID: "afp_live_vol",
            action: "remove_volume",
            params: ["volume_id": .int(secondID)]
        )
        #expect(removed.objectValue?["ok"]?.boolValue == true)

        let afterRemove = try await backend.serviceAction(serviceID: "afp_live_vol", action: "list_volumes", params: nil)
        #expect(afterRemove.objectValue?["count"]?.intValue == 1)
    }

    @Test("MCP afp_server config parser & StandaloneMCPBackend serve read-only classic disk image volumes")
    func testMCPAFPServerDiskImageVolumes() async throws {
        // 1. Parser test: volumes[{image_path}] and images[] always normalize to read-only diskImage
        let parsed = try MCPServiceConfigParser.parseAFPServer([
            "server_name": .string("Classic CD Host"),
            "enable_tcp": .bool(true),
            "volumes": .array([
                .object([
                    "image_path": .string("/tmp/MacOS9.iso"),
                    "read_only": .bool(false),     // clamped to true
                    "time_machine": .bool(true),   // clamped to false
                    "quota_mb": .int(1024),        // clamped to nil
                ]),
            ]),
            "images": .array([
                .string("/tmp/Utilities.dsk"),
                .object(["path": .string("/tmp/BlueSCSI.hda"), "name": .string("Games HD")]),
            ]),
        ])
        #expect(parsed.volumes.count == 3)
        #expect(parsed.volumes[0].isDiskImage == true)
        #expect(parsed.volumes[0].isReadOnly == true)
        #expect(parsed.volumes[0].isTimeMachineTarget == false)
        #expect(parsed.volumes[0].quotaMegabytes == nil)
        #expect(parsed.volumes[1].isDiskImage == true)
        #expect(parsed.volumes[2].isDiskImage == true)
        #expect(parsed.volumes[2].name == "Games HD")

        // 2. Live loopback MCP startService + add_volume + list_volumes with real synthesized HFS .dsk
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aftertalk-mcp-diskimg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dsk1 = tmpDir.appendingPathComponent("BootDisk.dsk")
        let dsk2 = tmpDir.appendingPathComponent("Tools.img")
        try HFSImageBuilder(volumeName: "System 7.5").build().write(to: dsk1)
        try HFSImageBuilder(volumeName: "Disk Tools").build().write(to: dsk2)

        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        defer { Task { await backend.shutdown() } }

        let started = try await backend.startService(
            kind: "afp_server",
            config: [
                "server_name": .string("MCP Disk Server"),
                "enable_appletalk": .bool(false),
                "enable_tcp": .bool(true),
                "tcp_host": .string("127.0.0.1"),
                "tcp_port": .int(0),
                "enable_bonjour": .bool(false),
                "enable_slp": .bool(false),
                "images": .array([.string(dsk1.path)]),
            ],
            serviceID: "afp_disk_img"
        )
        defer {
            Task { _ = try? await backend.stopService(serviceID: "afp_disk_img", graceSeconds: nil, message: nil) }
        }

        let tcpPort = try #require(started.objectValue?["config"]?.objectValue?["tcp_port"]?.intValue)
        #expect(tcpPort > 0)

        let listed1 = try await backend.serviceAction(serviceID: "afp_disk_img", action: "list_volumes", params: nil)
        let vols1 = listed1.objectValue?["volumes"]?.arrayValue ?? []
        #expect(vols1.count == 1)
        #expect(vols1[0].objectValue?["name"]?.stringValue == "System 7.5")
        #expect(vols1[0].objectValue?["kind"]?.stringValue == "disk_image")
        #expect(vols1[0].objectValue?["is_disk_image"]?.boolValue == true)
        #expect(vols1[0].objectValue?["is_read_only"]?.boolValue == true)

        // Live-add a second disk image via service_action("add_volume")
        let added = try await backend.serviceAction(
            serviceID: "afp_disk_img",
            action: "add_volume",
            params: ["image_path": .string(dsk2.path)]
        )
        #expect(added.objectValue?["ok"]?.boolValue == true)
        #expect(added.objectValue?["name"]?.stringValue == "Disk Tools")
        #expect(added.objectValue?["kind"]?.stringValue == "disk_image")
        #expect(added.objectValue?["is_read_only"]?.boolValue == true)

        // Connect over loopback DSI/TCP and verify both disk image volumes appear and are read-only
        let client = AFPClient(transport: DSITransport(host: "127.0.0.1", port: UInt16(tcpPort)))
        try await client.connect()
        try await client.loginGuest()
        let afpVols = try await client.getVolumes()
        #expect(Set(afpVols.map(\.name)) == Set(["System 7.5", "Disk Tools"]))
        let volID = try await client.openVolume(name: "Disk Tools")
        let volParams = try await client.getVolumeParams(volID)
        #expect(volParams.attributes.contains(.readOnly))
        try await client.closeVolume(volID)
        await client.disconnect()
    }

    @Test("StandaloneMCPBackend starts, inspects, and stops a live udp-eth router port")
    func testMCPRouterUDPEthernetLifecycle() async throws {
        let backend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone))
        defer { Task { await backend.shutdown() } }

        let started = try await backend.startService(
            kind: "router",
            config: [
                "ports": .array([
                    .string("udp-eth://127.0.0.1:15991:110-115:QEMU Lab"),
                ]),
            ],
            serviceID: "router_udpeth_mcp"
        )
        defer {
            Task { _ = try? await backend.stopService(serviceID: "router_udpeth_mcp", graceSeconds: nil, message: nil) }
        }

        #expect(started.objectValue?["kind"]?.stringValue == "router")
        let ports = try #require(started.objectValue?["ports"]?.arrayValue)
        #expect(ports.count == 1)
        #expect(ports[0].objectValue?["kind"]?.stringValue == "UDP Ethernet (QEMU)")
        #expect(ports[0].objectValue?["is_active"]?.boolValue == true)
        #expect(ports[0].objectValue?["is_seeded"]?.boolValue == true)
        #expect(ports[0].objectValue?["is_extended"]?.boolValue == true)
        #expect(started.objectValue?["zones"]?.arrayValue?.compactMap(\.stringValue) == ["QEMU Lab"])

        let stopped = try await backend.stopService(serviceID: "router_udpeth_mcp", graceSeconds: nil, message: nil)
        #expect(stopped.objectValue?["stopped"]?.boolValue == true)
    }

    @Test("StandaloneMCPBackend propagates useXPC into DaemonSupervisor options and capabilities")
    func testMCPUseXPCPropagation() async {
        let xpcBackend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone, useXPC: true))
        defer { Task { await xpcBackend.shutdown() } }
        #expect(await xpcBackend.daemonSupervisor.options.useXPC == true)
        let xpcCaps = await xpcBackend.capabilitiesSnapshot()
        #expect(xpcCaps.objectValue?["use_xpc"]?.boolValue == true)

        let standaloneBackend = StandaloneMCPBackend(configuration: MCPConfiguration(mode: .standalone, useXPC: false))
        defer { Task { await standaloneBackend.shutdown() } }
        #expect(await standaloneBackend.daemonSupervisor.options.useXPC == false)
        let standaloneCaps = await standaloneBackend.capabilitiesSnapshot()
        #expect(standaloneCaps.objectValue?["use_xpc"]?.boolValue == false)
    }
}
#endif
