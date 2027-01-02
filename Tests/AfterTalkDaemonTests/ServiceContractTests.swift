// ServiceContractTests.swift
// AfterTalkDaemonTests
//
// What every kind of daemon service answers, written down in `ServiceContractAnswers.swift`:
// clients of the command line, MCP and remote management read these keys.

#if !os(WASI)

import AfterTalkClient
import AppleTalkP2P
import Foundation
import NIOCore
import NIOPosix
import RetroProxy
import TestSupport
import Testing
@testable import AfterTalkDaemon

/// One service, how to start it on this computer only, and what to ask it.
struct ServiceContract: Sendable, CustomTestStringConvertible {
    /// What the services of one test use: a folder, and an Ethernet network on this computer only.
    struct Surroundings: Sendable {
        let folder: String
        let ethernet: String

        var transport: DaemonValue { .object(["type": .string("ethertalk"), "interface": .string(ethernet)]) }

        /// `text` without what differs from run to run.
        func generalize(_ text: String) -> String {
            text.replacingOccurrences(of: folder, with: "FOLDER")
                .replacingOccurrences(of: URL(fileURLWithPath: folder).lastPathComponent, with: "FOLDER")
                .replacingOccurrences(of: ethernet, with: "ETHERNET")
        }
    }

    struct Request: Sendable {
        let action: String
        let params: @Sendable (Surroundings) -> [String: DaemonValue]
        /// The running service, or the kind of service for a request that needs none.
        var serviceID = "it"

        init(_ action: String, _ params: @escaping @Sendable (Surroundings) -> [String: DaemonValue]) {
            self.action = action
            self.params = params
        }

        func to(_ serviceID: String) -> Request {
            var copy = self
            copy.serviceID = serviceID
            return copy
        }
    }

    let kind: String
    let config: @Sendable (Surroundings) -> [String: DaemonValue]
    var actions: [Request] = []

    var testDescription: String { kind }

    static let all: [ServiceContract] = [
        ServiceContract(
            kind: "packet_monitor",
            config: { here in ["transport": here.transport, "protocols": .array([.string("nbp")])] },
            actions: [
                Request("clear", { _ in [:] }),
                Request("select_packet", { _ in ["packet_id": .int(3)] }),
                Request("set_filters", { _ in ["protocols": .array([.string("atp")])] }),
            ]
        ),
        ServiceContract(
            kind: "afp_server",
            config: { here in
                [
                    "server_name": .string("Files"), "enable_appletalk": .bool(false), "enable_tcp": .bool(true),
                    "tcp_host": .string("127.0.0.1"), "tcp_port": .int(0), "enable_bonjour": .bool(false),
                    "enable_slp": .bool(false), "allow_guest": .bool(true),
                    "auth_user": .string("owner"), "auth_pass_secret": .string("afp.owner"), "allow_change_password": .bool(true),
                    "volumes": .array([
                        .object(["local_path": .string(here.folder), "name": .string("Work"), "guest_write": .bool(true)]),
                        .object(["image_path": .string(here.folder + "/disk.dsk")]),
                        .object([
                            "host": .string("127.0.0.1"), "port": .int(9), "volume": .string("Far"),
                            "username": .string("ann"), "password": .string("secret"), "name": .string("Remote"),
                        ]),
                    ]),
                ]
            },
            actions: [
                Request("list_volumes", { _ in [:] }),
                Request("add_volume", { ["local_path": .string($0.folder), "quota_mb": .int(50), "p2p_audience": .string("trustedReadOnly")] }),
                Request("add_volume", { ["image_path": .string($0.folder + "/disk.dsk"), "name": .string("Floppy")] }),
                Request("add_volume", { _ in ["url": .string("afp://127.0.0.1:9/Other"), "name": .string("Second")] }),
                Request("add_volume", { ["local_path": .string($0.folder + "/missing"), "name": .string("Missing")] }),
                Request("add_volume", { ["image_path": .string($0.folder + "/missing.dsk")] }),
                Request("update_volume", { _ in ["name": .string("Work"), "new_name": .string("Play"), "read_only": .bool(true)] }),
                Request("update_volume", { _ in ["name": .string("Nothing")] }),
                Request("remove_volume", { _ in ["name": .string("Floppy")] }),
                Request("list_volumes", { _ in [:] }),
                Request("broadcast_message", { _ in ["message": .string("Hello")] }),
                Request("broadcast_message", { _ in [:] }),
                Request("disconnect_peer", { _ in ["peer_id": .string("p")] }),
                Request("disconnect_session", { _ in ["session_id": .int(7)] }),
                Request("cancel_shutdown", { _ in [:] }),
                Request("set_login_message", { _ in ["message": .string("Welcome")] }),
            ]
        ),
        ServiceContract(
            kind: "print_server",
            config: { here in
                [
                    "printer_name": .string("Paper"), "transport": here.transport, "output_dir": .string(here.folder),
                    "lpr": .object(["enabled": .bool(true), "bind_host": .string("127.0.0.1"), "port": .int(0)]),
                ]
            },
            actions: [Request("list_jobs", { _ in [:] })]
        ),
        ServiceContract(
            kind: "airprint_bridge",
            config: { here in
                [
                    "bind_host": .string("127.0.0.1"), "port": .int(0), "enable_bonjour": .bool(false),
                    "printers": .array([.string("Office")]), "transport": here.transport,
                ]
            },
            actions: [Request("list_printers", { _ in [:] }), Request("list_jobs", { _ in [:] })]
        ),
        ServiceContract(
            kind: "router",
            config: { here in ["ports": .array([.string(here.ethernet + ":100-105:Lab")])] },
            actions: [Request("broadcast_rtmp", { _ in [:] })]
        ),
        ServiceContract(kind: "macip", config: { here in ["transport": here.transport, "gateway_name": .string("Gateway"), "dns_server": .string("10.0.0.53")] }),
        ServiceContract(
            kind: "time_server",
            config: { here in
                ["transport": here.transport, "name": .string("Clock"), "enable_sntp": .bool(true), "sntp_host": .string("127.0.0.1"), "sntp_port": .int(0)]
            }
        ),
        ServiceContract(
            kind: "chat",
            config: { here in ["transport": here.transport, "room": .string("Lounge")] },
            actions: [
                Request("send_message", { _ in ["text": .string("/me waves")] }),
                Request("send_message", { _ in ["text": .string(" ")] }),
                Request("send_message", { _ in [:] }),
                Request("send_message", { here in ["picture": .string(here.folder + "/missing.png")] }),
                Request("list_messages", { _ in ["after": .int(1)] }),
                Request("list_messages", { _ in ["limit": .int(0)] }),
            ]
        ),
        ServiceContract(
            kind: "netboot",
            config: { here in
                [
                    "images_dir": .string(here.folder), "clients_dir": .string(here.folder + "/clients"),
                    "server_ip": .string("127.0.0.1"), "bind_host": .string("127.0.0.1"),
                    "tftp_port": .int(0), "bsdp_port": .int(0), "afp_port": .int(0),
                    "afp_password": .string("start"),
                ]
            },
            actions: [Request("reload_images", { _ in [:] }), Request("list_images", { _ in [:] })]
        ),
        ServiceContract(
            kind: "retro_proxy",
            config: { _ in
                [
                    "bind_host": .string("127.0.0.1"), "http_port": .int(0),
                    "tls_bind_host": .string("127.0.0.1"), "tls_forwards": .array([.string("0:127.0.0.1:9")]),
                ]
            },
            actions: [
                Request("clear_log", { _ in [:] }), Request("get_logs", { _ in ["limit": .int(5)] }),
                Request("update_config", { _ in ["max_image_width": .int(320)] }),
            ]
        ),
        ServiceContract(
            kind: "arap",
            config: { _ in ["tcp_bind_host": .string("127.0.0.1"), "tcp_port": .int(0)] },
            actions: [
                Request("disconnect_client", { _ in ["client_id": .string("c")] }),
                Request("disconnect_client", { _ in [:] }),
            ]
        ),
        ServiceContract(
            kind: "backup",
            config: { here in
                [
                    "config_path": .string(here.folder + "/backups.json"), "start_scheduler": .bool(false),
                    "jobs": .array([backupJob(id: "first", folder: here.folder)]),
                ]
            },
            actions: [
                Request("add_job", { backupJob(id: "second", folder: $0.folder).objectValue ?? [:] }),
                Request("list_jobs", { _ in [:] }),
                Request("cancel", { _ in ["job_id": .string("first")] }),
                Request("list_snapshots", { _ in ["job_id": .string("first")] }),
                Request("list_snapshots", { ["destination": .string($0.folder + "/none")] }),
                Request("remove_job", { _ in ["job_id": .string("second")] }),
                Request("run_now", { _ in [:] }),
                Request("refresh", { _ in [:] }),
            ]
        ),
        ServiceContract(kind: "p2p", config: { _ in ["zone": .string("Garden")] }),
    ]

    private static func backupJob(id: String, folder: String) -> DaemonValue {
        .object([
            "id": .string(id), "name": .string("Backup"), "host": .string("127.0.0.1"), "port": .int(9),
            "username": .string("ann"), "volume": .string("V"), "destination": .string(folder + "/backup"),
        ])
    }

    /// The settings that make this service listen on `port`. Empty for a service without a port.
    func on(port: Int) -> [String: DaemonValue] {
        switch kind {
        case "afp_server", "arap": ["tcp_port": .int(port)]
        case "print_server": ["lpr": .object(["enabled": .bool(true), "bind_host": .string("127.0.0.1"), "port": .int(port)])]
        case "airprint_bridge": ["port": .int(port)]
        case "time_server": ["sntp_port": .int(port)]
        case "netboot": ["afp_port": .int(port)]
        case "retro_proxy": ["http_port": .int(port)]
        default: [:]
        }
    }

    /// Requests that need no running service.
    static let withoutService: [Request] = [
        Request("list_images", { ["images_dir": .string($0.folder)] }).to("netboot"),
        Request("list_presets", { _ in [:] }).to("retro_proxy"),
        Request("list_snapshots", { ["destination": .string($0.folder + "/none")] }).to("backup"),
        Request("list_snapshots", { _ in [:] }).to("backup"),
        Request("list_images", { _ in [:] }).to("time_server"),
    ]
}

/// A supervisor whose peers use an identity of their own and no relays.
private func makeSupervisor() throws -> DaemonSupervisor {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("contract-vault-\(UUID().uuidString)")
    let vault = EncryptedFileCredentialStore(vaultURL: folder.appendingPathComponent("credentials.enc"))
    try vault.setSecret("secret", forKey: "afp.owner")
    return DaemonSupervisor(config: DaemonConfig(hostName: "Contract"), credentialStore: vault, p2pManager: P2PManager(
        identity: try NodeIdentity(), trustStore: TrustStore(storageURL: nil),
        signaling: InMemorySignalingClient(hub: InMemorySignalingHub()),
        inMemoryPeerNetwork: InMemoryPeerNetwork(), enableSTUN: false
    ))
}

/// `value` as one line for each field, with `*` for what differs from run to run.
private func lines(_ value: DaemonValue, at path: String = "", _ here: ServiceContract.Surroundings) -> [String] {
    let changing: Set<String> = [
        "address", "bound_address", "started_at", "fingerprint", "peer_code", "uuid", "advertised_host", "ipp_uri",
        "tcp_bound_address", "nextRunDate", "nextScheduledAt", "createdAt", "bound_port", "tx_packets", "last_active", "date",
    ]
    let key = path.split(separator: ".").last.map(String.init) ?? ""
    switch value {
    case .object(let fields):
        return fields.isEmpty ? ["\(path) = {}"] : fields.keys.sorted().flatMap {
            lines(fields[$0] ?? .null, at: path.isEmpty ? $0 : "\(path).\($0)", here)
        }
    case .array(let items):
        return items.isEmpty ? ["\(path) = []"] : items.enumerated().flatMap { lines($1, at: "\(path)[\($0)]", here) }
    case .null: return ["\(path) = null"]
    case .string(let text):
        return ["\(path) = " + (changing.contains(key) ? "*" : "\"\(here.generalize(text))\"")]
    // Port 9 is the one that these tests name. The others are chosen at start.
    case .int(let number): return ["\(path) = " + (changing.contains(key) || (key.hasSuffix("port") && number > 9_999) ? "*" : "\(number)")]
    case .bool(let flag): return ["\(path) = \(flag)"]
    case .double, .bytes: return ["\(path) = *"]
    }
}

private func answer(_ here: ServiceContract.Surroundings, _ request: () async throws -> DaemonValue) async -> [String] {
    do {
        return lines(try await request(), here)
    } catch {
        return ["error: " + here.generalize(error.localizedDescription)]
    }
}

@Suite("What each daemon service answers", .timeLimit(.minutes(2)))
struct ServiceContractTests {
    /// Compares with `ServiceContractAnswers.swift`. A failure names the lines that differ.
    private func check(_ found: [String], _ name: String) throws {
        if let folder = ProcessInfo.processInfo.environment["AFTERTALK_WRITE_CONTRACT"] {
            try found.joined(separator: "\n").write(toFile: "\(folder)/\(name)", atomically: true, encoding: .utf8)
            return
        }
        let expected = try #require(serviceContractAnswers[name]).split(separator: "\n").map(String.init)
        #expect(found.difference(from: expected).map { "\($0)" } == [])
    }

    private struct Setup {
        let here: ServiceContract.Surroundings
        private let folder: URL
        let hub: LoopbackUDPL2Hub

        init() throws {
            folder = try makeTempDir("contract")
            hub = try LoopbackUDPL2Hub()
            try HFSImageBuilder(volumeName: "Disk").build().write(to: folder.appendingPathComponent("disk.dsk"))
            here = ServiceContract.Surroundings(folder: folder.path, ethernet: "udp://127.0.0.1:\(hub.port)")
        }

        func remove() {
            hub.stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    @Test("Status and actions", arguments: ServiceContract.all)
    func answers(contract: ServiceContract) async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let supervisor = try makeSupervisor()
        let config = contract.config(setup.here)
        var found = ["# start"]
        found += await answer(setup.here) {
            try await supervisor.startService(kind: contract.kind, config: config, serviceID: "it")
        }
        for request in contract.actions + [ServiceContract.Request("dance", { _ in [:] })] {
            found.append("# \(request.action)")
            found += await answer(setup.here) {
                try await supervisor.serviceAction(serviceID: request.serviceID, action: request.action, params: request.params(setup.here))
            }
        }
        found.append("# status")
        found += await answer(setup.here) { try await supervisor.serviceStatus(serviceID: "it") }
        found.append("# stop")
        found += await answer(setup.here) { try await supervisor.stopService(serviceID: "it") }
        await supervisor.shutdown()
        try check(found, contract.kind)
    }

    @Test("Actions that need no running service")
    func actionsWithoutService() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let supervisor = try makeSupervisor()
        var found: [String] = []
        for request in ServiceContract.withoutService {
            found.append("# \(request.serviceID) \(request.action)")
            found += await answer(setup.here) {
                try await supervisor.serviceAction(serviceID: request.serviceID, action: request.action, params: request.params(setup.here))
            }
        }
        // The answer is this computer's ports, so only its form is checked.
        let serial = try await supervisor.serviceAction(serviceID: "arap", action: "list_serial_ports", params: nil)
        #expect(serial["count"]?.intValue == serial["serial_ports"]?.arrayValue?.count)
        try check(found, "without service")
    }

    /// `aft daemon config add-service` names a service after its kind.
    @Test("A running service named after its kind answers for itself", arguments: ["netboot", "backup"])
    func serviceNamedAfterItsKind(kind: String) async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let supervisor = try makeSupervisor()
        let contract = try #require(ServiceContract.all.first { $0.kind == kind })
        _ = try await supervisor.startService(kind: kind, config: contract.config(setup.here), serviceID: kind)
        let own = kind == "backup" ? ("list_snapshots", ["job_id": DaemonValue.string("first")]) : ("list_images", [:])
        let answer = try await supervisor.serviceAction(serviceID: kind, action: own.0, params: own.1)
        #expect(answer["service_id"]?.stringValue == kind)
        // It can also look into another folder.
        let folder = DaemonValue.string(setup.here.folder)
        let other = try await supervisor.serviceAction(
            serviceID: kind, action: own.0, params: kind == "backup" ? ["destination": folder] : ["images_dir": folder]
        )
        #expect(other[kind == "backup" ? "destination" : "images_dir"] == folder)
        if kind == "netboot" {
            for name in ["clients_dir", "boot_dir"] {
                let answer = try await supervisor.serviceAction(serviceID: kind, action: own.0, params: [name: folder])
                #expect(answer["images_dir"] != nil, "\(name) is about another folder too")
            }
        }
        await supervisor.shutdown()
    }

    /// A leftover listener would keep the port, and a leftover AppleTalk node its place on the network.
    @Test("A stopped service leaves nothing open and starts again under the same ID", arguments: ServiceContract.all)
    func startAgain(contract: ServiceContract) async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let supervisor = try makeSupervisor()
        let config = contract.config(setup.here).merging(contract.on(port: try await freePort())) { $1 }
        for _ in 1...2 {
            _ = try await supervisor.startService(kind: contract.kind, config: config, serviceID: "it")
            _ = try await supervisor.stopService(serviceID: "it")
            #expect(await setup.hub.waitForPeerCount(0))
            await #expect(throws: DaemonError.self) { try await supervisor.serviceStatus(serviceID: "it") }
        }
        _ = try await supervisor.startService(kind: contract.kind, config: config, serviceID: "it")
        #expect(try await supervisor.restartService(serviceID: "it").objectValue?.isEmpty == false)
        let summaries = await supervisor.listServiceSummaries()
        #expect(summaries.map(\.restartCount) == [1])
        #expect(summaries.map(\.kind) == [try #require(DaemonServiceKind.parse(contract.kind))])
        await supervisor.shutdown()
        #expect(await supervisor.listServiceSummaries().isEmpty)
        #expect(await setup.hub.waitForPeerCount(0))
    }

    /// All monitors share one list of packets. Opening the network takes a while, so the first one is
    /// still starting when the second one is asked for.
    @Test("Of two packet monitors that start at once, one is refused")
    func twoMonitors() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let supervisor = try makeSupervisor()
        let config = ["transport": setup.here.transport]
        let started = await withTaskGroup(of: Bool.self) { group in
            for id in ["a", "b"] {
                group.addTask {
                    (try? await supervisor.startService(kind: "packet_monitor", config: config, serviceID: id)) != nil
                }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        #expect(started.count { $0 } == 1)
        #expect(await supervisor.packetBufferSnapshot().isCapturing)
        // The refused one holds nothing, so another can start once the first stops.
        for service in await supervisor.listServiceSummaries() { _ = try await supervisor.stopService(serviceID: service.id) }
        _ = try await supervisor.startService(kind: "packet_monitor", config: config, serviceID: "c")
        await supervisor.shutdown()
        #expect(await setup.hub.waitForPeerCount(0))
    }

    /// The part whose port is taken starts last. The others are on the network or have a port of
    /// their own by then.
    @Test("A start that fails leaves nothing open", arguments: ["print_server", "airprint_bridge", "time_server", "netboot", "retro_proxy"])
    func failedStart(kind: String) async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let taken = try await TakenPort()
        let first = try await freePort()
        let contract = try #require(ServiceContract.all.first { $0.kind == kind })
        var config = contract.config(setup.here).merging(contract.on(port: taken.port)) { $1 }
        switch kind {
        case "netboot":
            config["afp_port"] = .int(first)
            config["tftp_port"] = .int(taken.port)
        case "retro_proxy":
            config["http_port"] = .int(first)
            config["tls_forwards"] = .array([.string("\(taken.port):127.0.0.1:9")])
        default:
            break
        }
        let supervisor = try makeSupervisor()
        await #expect(throws: (any Error).self) { try await supervisor.startService(kind: kind, config: config) }
        #expect(await supervisor.listServiceSummaries().isEmpty)
        #expect(await setup.hub.waitForPeerCount(0))
        #expect(try await isFree(first))
        await supervisor.shutdown()
        try await taken.free()
    }

    @Test("Peers see a new name of this computer after a reload")
    func renamedComputer() async throws {
        let supervisor = try makeSupervisor()
        var config = DaemonConfig(hostName: "Contract", services: [DaemonServiceConfig(id: "peers", kind: .p2p)])
        #expect(await supervisor.reloadConfig(config).startedIDs == ["peers"])
        #expect(await supervisor.reloadConfig(config).startedIDs == [])
        config.hostName = "Attic"
        #expect(await supervisor.reloadConfig(config).startedIDs == ["peers"])
        #expect(try await supervisor.serviceStatus(serviceID: "peers").objectValue?["display_name"]?.stringValue == "Attic")
        await supervisor.shutdown()
    }
}

/// A port on this computer that is in use, for TCP and for UDP.
private struct TakenPort {
    let port: Int
    private let channels: [any Channel]

    init() async throws {
        port = try await freePort()
        let group = MultiThreadedEventLoopGroup.singleton
        channels = [
            try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: port).get(),
            try await DatagramBootstrap(group: group).bind(host: "127.0.0.1", port: port).get(),
        ]
    }

    func free() async throws {
        for channel in channels { try await channel.close() }
    }
}

/// A port that no system hands out by itself, so that no other test gets it meanwhile.
private func freePort() async throws -> Int {
    while true {
        let port = Int.random(in: 20_000..<30_000)
        if try await isFree(port) { return port }
    }
}

private func isFree(_ port: Int) async throws -> Bool {
    let group = MultiThreadedEventLoopGroup.singleton
    guard let tcp = try? await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: port).get() else { return false }
    try await tcp.close()
    guard let udp = try? await DatagramBootstrap(group: group).bind(host: "127.0.0.1", port: port).get() else { return false }
    try await udp.close()
    return true
}

@Suite("Errors in service settings")
struct ServiceSettingsErrorTests {
    @Test("An unreadable volume URL is not repeated in the error, because of its password", arguments: [
        "afp://bob:s3cr/et@nas.local/Files", "afp://bob:s3cr#et@nas.local/Files", "s3cret",
    ])
    func volumeURL(url: String) {
        for value in [DaemonValue.string(url), .object(["url": .string(url)])] {
            let error = #expect(throws: DaemonError.self) {
                _ = try DaemonServiceConfigParser.parseProxyVolumeValue(value, secrets: .owner(credentialStore: nil))
            }
            #expect(error.map { !$0.localizedDescription.contains("s3cr") } == true)
        }
    }
}

#endif
