// GUIServiceStatusTests.swift
// AfterTalkGUITests

import AFPServer
import AFPSession
import AfterTalkChat
import AfterTalkDaemon
import AfterTalkMCP
import AirPrintBridge
import AppleTalkCore
import AppleTalkRouter
import Foundation
import MCP
import TestSupport
import Testing
@testable import AfterTalkGUI

/// The app and the daemon run the same services. MCP clients must see the same status for both.
@MainActor
@Suite("Service status over MCP: the app and the daemon", .serialized, .timeLimit(.minutes(2)))
struct GUIServiceStatusTests {
    typealias Value = MCP.Value

    /// A folder with a disk image, and an Ethernet network on this computer only.
    private struct Setup {
        let folder: URL
        let hub: LoopbackUDPL2Hub
        let app: AppState
        let backend: GUIMCPBackend

        @MainActor
        init() throws {
            app = AppState()
            folder = try makeTempDir("status")
            hub = try LoopbackUDPL2Hub()
            try HFSImageBuilder(volumeName: "Disk").build().write(to: folder.appendingPathComponent("disk.dsk"))
            backend = GUIMCPBackend(appState: app, configuration: MCPConfiguration(allowedLocalRoots: [folder.path]))
        }

        var ethernet: String { "udp://127.0.0.1:\(hub.port)" }
        func networks() throws -> AppleTalkNetworks {
            try .only(AppleTalkDatagramOpener.resolveTransport(interface: ethernet))
        }
        var transport: Value { .object(["type": .string("ethertalk"), "interface": .string(ethernet)]) }

        func remove() async {
            await backend.shutdown()
            hub.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    enum Kind: String, CaseIterable {
        case fileSharing = "gui:file_sharing"
        case printSharing = "gui:print_sharing"
        case airPrint = "gui:airprint_bridge"
        case router = "gui:router"
        case macIP = "gui:macip"
        case timeServer = "gui:time_server"
        case chat = "gui:chat"
        case netBoot = "gui:netboot"
        case retroProxy = "gui:retro_proxy"
        case arap = "gui:arap"
        case backup = "gui:backup"
        case packetMonitor = "gui:packet_monitor"
    }

    /// Starts the app's service with the settings that ``daemonSettings(for:_:)`` gives the daemon's.
    private func start(_ kind: Kind, _ setup: Setup) async throws {
        let app = setup.app
        switch kind {
        case .fileSharing:
            let service = app.fileSharingService
            service.volumes = [SharedVolumeConfig(name: "Work", path: setup.folder.path)]
            // Without an account, so that the saved password stays as it is.
            service.authUsername = ""
            service.additionalUsers = []
            service.allowGuest = true
            service.enableTCP = true
            service.tcpHost = "127.0.0.1"
            service.tcpPort = "0"
            service.enableBonjour = false
            service.enableSLP = false
            service.start(on: try setup.networks(), allowEphemeralPort: true)
            try await wait(for: service.isRunning, or: service.errorMessage)
        case .printSharing:
            let service = app.printSharingService
            service.outputDirectory = setup.folder.path
            service.enableLPR = true
            service.lprBindHost = "127.0.0.1"
            service.lprPort = "0"
            service.start(on: try setup.networks(), allowEphemeralPort: true)
            try await wait(for: service.isRunning, or: service.errorMessage)
        case .airPrint:
            let service = app.printSharingService
            service.airPrintPrinters = [
                AirPrintBridgedPrinterConfig(displayName: "Office", appleTalkTarget: "Office", enabled: true),
            ]
            service.airPrintBindHost = "127.0.0.1"
            service.airPrintPort = "0"
            service.airPrintEnableBonjour = false
            service.startAirPrintBridge(on: try setup.networks(), allowEphemeralPort: true)
            try await wait(for: service.isAirPrintRunning, or: service.airPrintErrorMessage)
        case .router:
            let service = app.routerService
            service.ports = [RouterPortDraft(kind: .udpEthernet, interface: setup.ethernet, seedMode: .seed, zones: "Lab")]
            service.start()
            try await wait(for: service.isRunning, or: service.errorMessage)
        case .macIP:
            let service = app.macIPGatewayService
            service.dnsServer = "10.0.0.53"
            service.start(on: try setup.networks())
            try await wait(for: service.isRunning, or: service.errorMessage)
        case .timeServer:
            let service = app.timeServerService
            service.enableTimeLord = true
            service.enableSNTP = true
            service.sntpHost = "127.0.0.1"
            service.sntpPortText = "0"
            service.start(on: try setup.networks(), allowEphemeralPort: true)
            try await wait(for: service.isRunning && service.timeLordRunning && service.sntpRunning, or: service.errorMessage)
        case .chat:
            let service = app.chatRoomService
            service.roomName = "Lounge"
            service.start(on: try setup.networks())
            try await wait(for: service.isRunning, or: service.errorMessage)
            service.openOwnRoom()
            try await wait(for: service.windows.first?.phase == .joined && service.snapshot?.users.count == 1, or: "")
        case .netBoot:
            let service = app.netBootService
            service.imagesDirectory = setup.folder.path
            service.serverIPText = "127.0.0.1"
            service.bindHost = "127.0.0.1"
            service.tftpPortText = "0"
            service.bsdpPortText = "0"
            service.startAFPServer = false
            service.enableNetBoot1 = false
            service.enableApple2 = false
            service.start(on: try setup.networks(), allowEphemeralPort: true)
            try await wait(for: service.isRunning, or: service.errorMessage)
        case .retroProxy:
            let service = app.retroProxyService
            service.httpBindHost = "127.0.0.1"
            service.httpPort = "0"
            service.startHTTPProxy(allowEphemeralPort: true)
            try await wait(for: service.isHTTPRunning, or: service.httpErrorMessage)
        case .arap:
            let service = app.arapService
            service.enableSerial = false
            service.enableTCP = true
            service.tcpBindHost = "127.0.0.1"
            service.tcpPortText = "0"
            service.allowGuest = true
            service.start(allowEphemeralPort: true)
            try await wait(for: service.isRunning, or: service.errorMessage)
        case .backup:
            _ = try await setup.backend.serviceAction(
                serviceID: kind.rawValue, action: "add_job", params: backupJob(setup).objectValue
            )
        case .packetMonitor:
            break
        }
    }

    private func daemonSettings(for kind: Kind, _ setup: Setup) -> [String: Value] {
        switch kind {
        case .fileSharing:
            [
                "transport": setup.transport, "tcp_host": .string("127.0.0.1"), "tcp_port": .int(0),
                "enable_bonjour": .bool(false), "enable_slp": .bool(false),
                "allow_guest": .bool(true),
                "volumes": .array([.object(["name": .string("Work"), "local_path": .string(setup.folder.path)])]),
            ]
        case .printSharing:
            [
                "transport": setup.transport, "output_dir": .string(setup.folder.path),
                "lpr": .object(["enabled": .bool(true), "bind_host": .string("127.0.0.1"), "port": .int(0)]),
            ]
        case .airPrint:
            [
                "bind_host": .string("127.0.0.1"), "port": .int(0), "enable_bonjour": .bool(false),
                "printers": .array([.string("Office")]), "transport": setup.transport,
            ]
        case .router:
            ["ports": .array([.string(setup.ethernet + ":100-105:Lab")])]
        case .macIP:
            ["transport": setup.transport, "dns_server": .string("10.0.0.53")]
        case .timeServer:
            [
                "transport": setup.transport, "enable_sntp": .bool(true),
                "sntp_host": .string("127.0.0.1"), "sntp_port": .int(0),
            ]
        case .chat:
            ["transport": setup.transport, "room": .string("Lounge"), "nickname": .string("Ada")]
        case .netBoot:
            [
                "images_dir": .string(setup.folder.path), "server_ip": .string("127.0.0.1"),
                "bind_host": .string("127.0.0.1"), "tftp_port": .int(0), "bsdp_port": .int(0), "start_afp_server": .bool(false),
            ]
        case .retroProxy:
            ["bind_host": .string("127.0.0.1"), "http_port": .int(0)]
        case .arap:
            ["tcp_bind_host": .string("127.0.0.1"), "tcp_port": .int(0), "allow_guest": .bool(true)]
        case .backup:
            ["start_scheduler": .bool(false), "jobs": .array([backupJob(setup)])]
        case .packetMonitor:
            ["transport": setup.transport]
        }
    }

    private func backupJob(_ setup: Setup) -> Value {
        .object([
            "id": .string("job-\(setup.folder.lastPathComponent)"), "name": .string("Backup"), "host": .string("127.0.0.1"),
            "port": .int(9), "username": .string("ann"), "volume": .string("V"),
            "destination": .string(setup.folder.path + "/backup"),
        ])
    }

    /// Actions to ask both, with parameters that work for both.
    private func actions(for kind: Kind, _ setup: Setup) -> [(name: String, params: [String: Value])] {
        let added = setup.folder.appendingPathComponent("Added")
        let nothing: [String: Value] = [:]
        return switch kind {
        case .fileSharing:
            [
                ("list_volumes", nothing),
                ("add_volume", ["local_path": .string(added.path), "name": .string("Added")]),
                ("add_volume", ["image_path": .string(setup.folder.path + "/disk.dsk")]),
                ("add_volume", ["url": .string("afp://127.0.0.1:9/Other"), "name": .string("Far")]),
                ("list_volumes", nothing),
                ("update_volume", ["name": .string("Added"), "read_only": .bool(true)]),
                ("update_volume", ["name": .string("Nothing")]),
                ("remove_volume", ["name": .string("Added")]),
                ("remove_volume", ["name": .string("Nothing")]),
                ("broadcast_message", ["message": .string("Hello")]),
                ("disconnect_peer", ["peer_id": .string("p")]),
                ("disconnect_session", ["session_id": .int(7)]),
                ("cancel_shutdown", nothing),
                ("set_login_message", ["message": .string("Welcome")]),
            ]
        case .printSharing: [("list_jobs", nothing)]
        case .airPrint: [("list_printers", nothing), ("list_jobs", nothing)]
        case .router: [("broadcast_rtmp", nothing)]
        case .macIP, .timeServer: []
        case .chat:
            [("send_message", ["text": .string("Hello")]), ("list_messages", nothing), ("list_messages", ["after": .int(1)])]
        case .netBoot:
            [("list_images", nothing), ("list_images", ["images_dir": .string(setup.folder.path)]), ("reload_images", nothing)]
        case .retroProxy:
            [
                ("clear_log", nothing), ("get_logs", nothing), ("list_presets", nothing),
                ("update_config", ["max_image_width": .int(320)]),
            ]
        case .arap: [("disconnect_client", ["client_id": .string("c")]), ("list_serial_ports", nothing)]
        case .backup:
            [
                ("list_jobs", nothing), ("refresh", nothing),
                ("list_snapshots", ["job_id": backupJob(setup).objectValue?["id"] ?? .null]),
                ("list_snapshots", ["destination": .string(setup.folder.path + "/none")]),
                ("remove_job", ["job_id": backupJob(setup).objectValue?["id"] ?? .null]),
            ]
        case .packetMonitor:
            [
                ("clear", nothing), ("select_packet", ["packet_id": .int(3)]), ("select_packet", nothing),
                ("set_filters", ["protocols": .array([.string("nbp")])]),
            ]
        }
    }

    /// The names of all fields in `value`. Items of a list count as one.
    private nonisolated func fields(_ value: Value, at path: String = "") -> Set<String> {
        switch value {
        case .object(let object):
            object.reduce(into: []) { found, field in
                let path = path.isEmpty ? field.key : "\(path).\(field.key)"
                found.insert(path)
                found.formUnion(fields(field.value, at: path))
            }
        case .array(let items): items.reduce(into: []) { $0.formUnion(fields($1, at: path + "[]")) }
        default: []
        }
    }

    private func wait(for condition: @autoclosure () -> Bool, or error: @autoclosure () -> String) async throws {
        while !condition() {
            try #require(error().isEmpty, "\(error())")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Same fields in the status and in the answers", arguments: Kind.allCases)
    func sameFields(kind: Kind) async throws {
        try await keepingSettings {
            let setup = try Setup()
            try FileManager.default.createDirectory(
                at: setup.folder.appendingPathComponent("Added"), withIntermediateDirectories: true
            )
            try await start(kind, setup)
            let name = String(kind.rawValue.dropFirst(4))
            let daemonKind = ["file_sharing": "afp_server", "print_sharing": "print_server"][name] ?? name
            _ = try await setup.backend.standalone.startService(
                kind: daemonKind, config: daemonSettings(for: kind, setup), serviceID: "it"
            )
            if kind == .chat {
                // Nobody sits at a daemon, so let someone come into its room.
                _ = try await setup.backend.standalone.serviceAction(
                    serviceID: "it", action: "send_message", params: ["text": .string("Hello")]
                )
            }

            let envelope: Set = ["service_id", "gui_service_id", "kind", "managed_by", "is_running"]
            let app = fields(try await setup.backend.serviceStatus(serviceID: kind.rawValue))
            let daemon = fields(try await setup.backend.standalone.serviceStatus(serviceID: "it"))
            #expect(envelope.isSubset(of: app))
            #expect(app.subtracting(envelope).subtracting(daemon).sorted() == [], "only in the app")
            #expect(daemon.subtracting(app).sorted() == [], "only in the daemon")

            for action in actions(for: kind, setup) {
                let app = fields(try await setup.backend.serviceAction(
                    serviceID: kind.rawValue, action: action.name, params: action.params
                ))
                // The daemon answers these without a running service, by the name of its kind.
                let needsNoService = ["list_presets", "list_serial_ports"].contains(action.name)
                    || action.params["images_dir"] != nil
                let daemon = fields(try await setup.backend.standalone.serviceAction(
                    serviceID: needsNoService ? daemonKind : "it", action: action.name, params: action.params
                ))
                let isStatus = action.name == "refresh" || action.name == "update_config"
                #expect(
                    app.subtracting(isStatus ? envelope : []).subtracting(daemon).sorted() == [],
                    "\(action.name) \(action.params): only in the app"
                )
                #expect(daemon.subtracting(app).sorted() == [], "\(action.name) \(action.params): only in the daemon")
            }
            if kind != .packetMonitor && kind != .backup {
                _ = try await setup.backend.stopService(serviceID: kind.rawValue, graceSeconds: 0, message: nil)
            }
            await setup.remove()
        }
    }

    @Test("The app and the daemon refuse to cancel a backup that is not running")
    func cancelIdleBackup() async throws {
        try await keepingSettings {
            let setup = try Setup()
            try await start(.backup, setup)
            _ = try await setup.backend.standalone.startService(
                kind: "backup", config: daemonSettings(for: .backup, setup), serviceID: "it"
            )
            let params = ["job_id": backupJob(setup).objectValue?["id"] ?? .null]
            for (backend, id) in [(setup.backend, Kind.backup.rawValue), (setup.backend.standalone, "it")] as [(any AfterTalkMCPBackend, String)] {
                await #expect { try await backend.serviceAction(serviceID: id, action: "cancel", params: params) } throws: {
                    $0.localizedDescription.contains("is running")
                }
            }
            await setup.remove()
        }
    }

    @Test("A stopped service says so")
    func stopped() async throws {
        try await keepingSettings {
            let setup = try Setup()
            for kind in Kind.allCases {
                let status = try await setup.backend.serviceStatus(serviceID: kind.rawValue).objectValue
                #expect(status?["is_running"] == .bool(false), "\(kind)")
                #expect(status?["gui_service_id"]?.stringValue == kind.rawValue)
            }
            await setup.remove()
        }
    }

    @Test("A chat message has the name of the computer and needs no open window")
    func chatWithoutWindow() async throws {
        try await keepingSettings {
            let setup = try Setup()
            let service = setup.app.chatRoomService
            setup.app.computerName.choose("Workshop", save: false)
            service.start(on: try setup.networks())
            try await wait(for: service.isRunning, or: service.errorMessage)
            let hello: [String: Value] = ["text": .string("Hello")]
            _ = try await setup.backend.serviceAction(serviceID: "gui:chat", action: "send_message", params: hello)
            let lines = await service.server?.snapshot().lines.map(\.summary)
            #expect(lines == ["Workshop joined", "Workshop: Hello", "Workshop left"])
            service.stop()
            await setup.remove()
        }
    }

    @Test("Limits for old Macs and Fix-a-Fork reach the app's volumes", arguments: [true, false])
    func volumeSettings(isRunning: Bool) async throws {
        try await keepingSettings {
            let setup = try Setup()
            if isRunning {
                try await start(.fileSharing, setup)
            } else {
                setup.app.fileSharingService.volumes = []
            }
            let folder = setup.folder.appendingPathComponent("New")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            func ask(_ action: String, _ params: [String: Value]) async throws -> [String: Value] {
                let answer = try await setup.backend.serviceAction(
                    serviceID: "gui:file_sharing", action: action, params: params
                )
                return try #require(answer.objectValue)
            }
            func listed() async throws -> [String: Value] {
                let volumes = try await ask("list_volumes", [:])["volumes"]?.arrayValue ?? []
                return try #require(volumes.compactMap(\.objectValue).first { $0["name"] == .string("New") })
            }

            let added = try await ask("add_volume", [
                "local_path": .string(folder.path), "name": .string("New"), "guest_write": .bool(true),
                "legacy_volume_cap": .string("2gb"), "fix_a_fork": .bool(true),
            ])
            #expect(added["legacy_volume_cap"] == .string("2gb"))
            #expect(added["fix_a_fork"] == .bool(true))
            var volume = try await listed()
            #expect(volume["legacy_volume_cap"] == .string("2gb"))
            #expect(volume["fix_a_fork"] == .bool(true))
            #expect(volume["guest_write"] == .bool(true))

            let updated = try await ask("update_volume", [
                "volume_id": volume["volume_id"] ?? .null, "legacy_volume_cap": .string("4gb"), "fix_a_fork": .bool(false),
            ])
            #expect(updated["updated"] == .bool(true))
            volume = try await listed()
            #expect(volume["legacy_volume_cap"] == .string("4gb"))
            #expect(volume["fix_a_fork"] == .bool(false))
            #expect(setup.app.fileSharingService.volumes.last?.legacyVolumeSizeCap == .cap4GB)

            if isRunning {
                _ = try await setup.backend.stopService(serviceID: "gui:file_sharing", graceSeconds: 0, message: nil)
            }
            await setup.remove()
        }
    }

    /// Asks the app's service, which must be one of the app.
    private func ask(
        _ setup: Setup, _ kind: Kind, _ action: String, _ params: [String: Value] = [:]
    ) async throws -> [String: Value] {
        let answer = try await setup.backend.serviceAction(serviceID: kind.rawValue, action: action, params: params)
        return try #require(answer.objectValue)
    }

    @Test("A volume ID means that volume, also when another has the same name", arguments: ["update_volume", "remove_volume"])
    func sameNames(action: String) async throws {
        try await keepingSettings {
            let setup = try Setup()
            let service = setup.app.fileSharingService
            service.volumes = [
                SharedVolumeConfig(name: "Work", path: "/one"), SharedVolumeConfig(name: "Work", path: "/two"),
            ]
            let answer = try await ask(setup, .fileSharing, action, ["volume_id": .int(2), "read_only": .bool(true)])
            #expect(answer["ok"] == .bool(true))
            if action == "update_volume" {
                #expect(service.volumes.map(\.isReadOnly) == [false, true])
            } else {
                #expect(service.volumes.map(\.path) == ["/one"])
            }
            await setup.remove()
        }
    }

    @Test("The limit for old Macs reaches a volume of another server")
    func remoteVolumeLimit() async throws {
        try await keepingSettings {
            let setup = try Setup()
            setup.app.fileSharingService.volumes = []
            _ = try await ask(setup, .fileSharing, "add_volume", [
                "url": .string("afp://127.0.0.1:9/Other"), "legacy_volume_cap": .string("2gb"),
            ])
            #expect(setup.app.fileSharingService.volumes.last?.legacyVolumeSizeCap == .cap2GB)
            await setup.remove()
        }
    }

    @Test("The status shows a new login message")
    func loginMessage() async throws {
        try await keepingSettings {
            let setup = try Setup()
            try await start(.fileSharing, setup)
            _ = try await ask(setup, .fileSharing, "set_login_message", ["message": .string("Welcome")])
            let status = try await setup.backend.serviceStatus(serviceID: Kind.fileSharing.rawValue)
            #expect(status.objectValue?["config"]?.objectValue?["login_message"] == .string("Welcome"))
            _ = try await setup.backend.stopService(serviceID: Kind.fileSharing.rawValue, graceSeconds: 0, message: nil)
            await setup.remove()
        }
    }

    @Test("A running NetBoot lists the folders that were asked for", arguments: ["images_dir", "clients_dir", "boot_dir"])
    func netBootFolders(parameter: String) async throws {
        try await keepingSettings {
            let setup = try Setup()
            try await start(.netBoot, setup)
            let answer = try await ask(setup, .netBoot, "list_images", [parameter: .string(setup.folder.path + "/none")])
            // Only an answer about folders names one.
            #expect(answer["images_dir"] != nil)
            _ = try await setup.backend.stopService(serviceID: Kind.netBoot.rawValue, graceSeconds: 0, message: nil)
            await setup.remove()
        }
    }

    @Test("Printers of a stopped AirPrint bridge have no address")
    func stoppedPrinters() async throws {
        try await keepingSettings {
            let setup = try Setup()
            setup.app.printSharingService.airPrintPrinters = [
                AirPrintBridgedPrinterConfig(displayName: "Office", appleTalkTarget: "Office", enabled: true),
            ]
            let printers = try await ask(setup, .airPrint, "list_printers")["printers"]?.arrayValue ?? []
            #expect(printers.map { $0.objectValue?["ipp_uri"] } == [.null])
            await setup.remove()
        }
    }

    @Test("No packets when the monitor shows no protocol")
    func noProtocols() async throws {
        try await keepingSettings {
            let setup = try Setup()
            let monitor = setup.app.packetMonitor
            monitor.seedDemo()
            func count(_ protocols: [String]?) async throws -> Int? {
                try await setup.backend.queryPackets(
                    packetID: nil, protocols: protocols, search: nil, source: nil, destination: nil, sinceID: nil,
                    limit: 50, includeDetails: false, includeHex: false, redactCredentials: true
                ).objectValue?["matched_count"]?.intValue
            }
            #expect(try await count(nil) == monitor.packets.count)
            monitor.filterAARP = false
            monitor.filterRTMP = false
            monitor.filterZIP = false
            monitor.filterNBP = false
            monitor.filterASP = false
            monitor.filterPAP = false
            monitor.filterAEP = false
            monitor.filterADSP = false
            monitor.filterDDP = false
            #expect(try await count(nil) == 0)
            let named = monitor.packets.count { $0.protocolKind == .nbp }
            #expect(named > 0)
            #expect(try await count(["nbp"]) == named)
            await setup.remove()
        }
    }

    @Test("Packets of the app's monitor look like the daemon's")
    func packets() async throws {
        try await keepingSettings {
            let setup = try Setup()
            func query(_ backend: any AfterTalkMCPBackend) async throws -> Set<String> {
                fields(try await backend.queryPackets(
                    packetID: nil, protocols: nil, search: nil, source: nil, destination: nil, sinceID: nil,
                    limit: 5, includeDetails: true, includeHex: true, redactCredentials: true
                )).filter { !$0.hasPrefix("packets[]") }
            }
            let daemon = try await query(setup.backend.standalone)
            let daemonResource = fields(await setup.backend.standalone.packetsResourceSnapshot())
            setup.app.packetMonitor.seedDemo()
            #expect(try await query(setup.backend) == daemon)
            #expect(fields(await setup.backend.packetsResourceSnapshot()).filter { !$0.hasPrefix("recent_packets[]") } == daemonResource)
            await setup.remove()
        }
    }
}
