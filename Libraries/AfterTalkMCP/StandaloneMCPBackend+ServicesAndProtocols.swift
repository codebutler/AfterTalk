// StandaloneMCPBackend+ServicesAndProtocols.swift
// AfterTalkMCP
//
// Printing client (`PAPProtocol`), unified 5-tool Service Lifecycle covering all 10
// live AfterTalk daemons (`packet_monitor`, `afp_server`, `print_server`, `router`,
// `macip`, `time_server`, `netboot`, `retro_proxy`, `arap`, `adsp_bridge`),
// P2P Trusted Peers (`AppleTalkP2P`), OS Mounts (`AFPFuse`/FSKit), and
// Program Linking / Remote Apple Events (`PPCToolbox`).

#if !os(WASI)
import Foundation
import Dispatch
import MCP
import AppleTalkCore
import AFPProtocol
import AFPServer
import AFPSession
import AFPFuse
import AfterTalkClient
import AppleTalkRouter
import AppleTalkP2P
import MacIPGateway
import PAPProtocol
import PPCToolbox
import TimeServer
import ARAPServer
import NetBootServer
import RetroProxy
import Shared
import Utilities
#if os(Linux)
import Glibc
#endif

extension StandaloneMCPBackend {

    // MARK: - Printing Client (`print_printers`, `print_send`)

    public func queryPrinters(
        printer: String?,
        transport: TransportSpec?,
        zone: String?,
        printerTypes: [String]?,
        queryStatus: Bool
    ) async throws -> Value {
        let tx = try resolveAppleTalkTransport(transport)
        let replySocket: UInt8 = 0x22
        let opened = try await openDatagramIO(transport: tx, replySocket: replySocket)
        let effectiveZone = zone ?? "*"
        let nbpTypes = (printerTypes?.isEmpty == false) ? printerTypes! : [PAPConstants.nbpType]

        do {
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: replySocket,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            let client = PAPClient(io: opened.io, localSocket: replySocket)

            if let target = printer, !target.isEmpty {
                let resolved = try await PAPPrinterResolver.resolve(
                    target: target,
                    zone: effectiveZone,
                    nbpTypes: nbpTypes,
                    io: opened.io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router
                )
                let status = queryStatus ? (try? await client.getStatus(at: resolved.address)) : nil
                await opened.io.close()
                return .object([
                    "printer": .object([
                        "name": .string(resolved.name),
                        "type": .string(resolved.nbpType),
                        "zone": .string(resolved.zone),
                        "address": .string("\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"),
                        "status": status.map { .string($0) } ?? .null,
                    ])
                ])
            }

            var results: [Value] = []
            for pType in nbpTypes {
                let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                    io: opened.io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    router: discovery.router,
                    object: "=",
                    type: pType,
                    zone: effectiveZone,
                    timeout: .seconds(3),
                    retryInterval: .seconds(1)
                )
                for tuple in tuples {
                    let sls = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    let status = queryStatus ? (try? await client.getStatus(at: sls)) : nil
                    results.append(.object([
                        "name": .string(tuple.object),
                        "type": .string(tuple.type),
                        "zone": .string(tuple.zone),
                        "address": .string("\(sls.network).\(sls.node).\(sls.socket)"),
                        "status": status.map { .string($0) } ?? .null,
                    ]))
                }
            }
            await opened.io.close()
            return .object([
                "count": .int(results.count),
                "printers": .array(results),
            ])
        } catch {
            await opened.io.close()
            throw error
        }
    }

    public func sendPrintJob(
        printer: String,
        localPath: String?,
        textContent: String?,
        postscriptContent: String?,
        printerType: String?,
        transport: TransportSpec?,
        zone: String?
    ) async throws -> Value {
        let payload: Data
        if let ps = postscriptContent {
            payload = Data(ps.utf8)
        } else if let txt = textContent {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aftertalk-mcp-\(UUID().uuidString).txt")
            try Data(txt.utf8).write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            payload = try await PrintOutputBackend.preparePostScriptAsync(from: tmp)
        } else if let path = localPath {
            let expanded = MCPPathNormalizer.expandLocalPath(path)
            payload = try await PrintOutputBackend.preparePostScriptAsync(from: URL(fileURLWithPath: expanded))
        } else {
            throw AfterTalkMCPError.invalidArgument("Provide 'local_path', 'text_content', or 'postscript_content'.")
        }

        let tx = try resolveAppleTalkTransport(transport)
        let replySocket: UInt8 = 0x22
        let opened = try await openDatagramIO(transport: tx, replySocket: replySocket)
        let nbpType = Self.nbpTypeForPrinterKind(printerType)

        do {
            let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                interface: opened.interface,
                io: opened.io,
                replySocket: replySocket,
                fetchZoneList: false,
                probeTimeout: .milliseconds(350)
            )
            let resolved = try await PAPPrinterResolver.resolve(
                target: printer,
                zone: zone ?? "*",
                nbpTypes: [nbpType],
                io: opened.io,
                localAddress: localAddr,
                replySocket: replySocket,
                router: discovery.router
            )
            let client = PAPClient(io: opened.io, localSocket: replySocket)
            try await client.sendJob(payload, to: resolved.address)
            await opened.io.close()
            return .object([
                "printer": .string(resolved.name),
                "address": .string("\(resolved.address.network).\(resolved.address.node).\(resolved.address.socket)"),
                "bytes_sent": .int(payload.count),
                "completed": .bool(true),
            ])
        } catch {
            await opened.io.close()
            throw error
        }
    }

    private static func nbpTypeForPrinterKind(_ kind: String?) -> String {
        switch kind?.lowercased() {
        case "imagewriter": return "ImageWriter"
        case "lq": return "LQ"
        case "deskwriter": return "DeskWriter"
        case "stylewriter": return "StyleWriter"
        default: return PAPConstants.nbpType
        }
    }

    // MARK: - Unified Service Lifecycle (`service_*`)

    public func listServices(kind: String?) async -> Value {
        let items: [Value] = services.values
            .filter { kind == nil || $0.kind.caseInsensitiveCompare(kind!) == .orderedSame }
            .sorted { $0.id < $1.id }
            .map { entry in
                .object([
                    "service_id": .string(entry.id),
                    "kind": .string(entry.kind),
                    "state": .string("running"),
                    "started_at": .string(ISO8601DateFormatter().string(from: entry.startedAt)),
                    "snapshot_uri": .string("aftertalk://services/\(entry.id)/snapshot"),
                ])
            }
        return .object([
            "count": .int(items.count),
            "services": .array(items),
        ])
    }

    public func startService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value {
        let lowerKind = kind.lowercased()
        let sid = serviceID ?? "\(lowerKind)_\(nextServiceNumber)"
        nextServiceNumber += 1
        let cfg = config ?? [:]

        switch lowerKind {
        case "packet_monitor":
            let txSpec = Self.decodeTransportFromDict(cfg["transport"])
            let tx = try resolveAppleTalkTransport(txSpec)
            let opened = try await openDatagramIO(transport: tx, replySocket: 0x20)
            packetBuffer.task?.cancel()
            packetBuffer.isCapturing = true
            packetBuffer.interface = opened.interface
            packetBuffer.modeLabel = opened.localEtherTalk != nil ? "Raw EtherTalk" : "DDP"
            let bus = eventBus
            let task = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    if let localEther = opened.localEtherTalk {
                        if let frame = try? await localEther.readFrame() {
                            await localEther.clearPendingDatagrams()
                            if let pkt = AppleTalkPacketDecoder.decodeFrame(
                                frame,
                                timestamp: Date(),
                                interface: opened.interface,
                                id: await self.allocatePacketID()
                            ) {
                                await self.appendBufferedPacket(pkt)
                                await bus.notifyResourceUpdated("aftertalk://packets")
                            }
                        } else {
                            try? await Task.sleep(for: .milliseconds(5))
                        }
                    } else {
                        if let dg = try? await opened.io.readDDP() {
                            let pkt = AppleTalkPacketDecoder.decodeDatagram(
                                dg,
                                timestamp: Date(),
                                interface: opened.interface,
                                id: await self.allocatePacketID()
                            )
                            await self.appendBufferedPacket(pkt)
                            await bus.notifyResourceUpdated("aftertalk://packets")
                        } else {
                            try? await Task.sleep(for: .milliseconds(10))
                        }
                    }
                }
                await opened.io.close()
            }
            packetBuffer.task = task
            services[sid] = ManagedServiceEntry(id: sid, kind: "packet_monitor", startedAt: Date(), handle: .packetMonitor)

        case "afp_server":
            let serverName = cfg["server_name"]?.stringValue ?? "AfterTalk"
            let volArray = cfg["volumes"]?.arrayValue ?? []
            guard !volArray.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("afp_server requires config.volumes: [{local_path, name, read_only?}].")
            }
            let defaultReadOnly = cfg["read_only"]?.boolValue ?? false
            var volumes: [AFPServerVolume] = []
            for (idx, v) in volArray.enumerated() {
                guard let obj = v.objectValue,
                      let localPath = obj["local_path"]?.stringValue,
                      let volName = obj["name"]?.stringValue else {
                    throw AfterTalkMCPError.invalidArgument("Each volume entry requires 'local_path' and 'name'.")
                }
                let expanded = MCPPathNormalizer.expandLocalPath(localPath)
                volumes.append(LocalFilesystemVolume(
                    name: volName,
                    volumeID: UInt16(idx + 1),
                    rootPath: URL(fileURLWithPath: expanded),
                    readOnly: obj["read_only"]?.boolValue ?? defaultReadOnly
                ))
            }
            let enableAppleTalk = cfg["enable_appletalk"]?.boolValue ?? false
            let enableTCP = cfg["enable_tcp"]?.boolValue ?? true
            let tcpPort = UInt16(cfg["tcp_port"]?.intValue ?? 548)
            let enableBonjour = cfg["enable_bonjour"]?.boolValue ?? true
            let enableSLP = cfg["enable_slp"]?.boolValue ?? true
            let allowGuest = cfg["allow_guest"]?.boolValue ?? true
            let loginMessage = cfg["login_message"]?.stringValue ?? ""
            let authUserRaw = cfg["auth_user"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let authUser: String? = authUserRaw.isEmpty ? nil : authUserRaw
            let authPass: String = cfg["auth_pass"]?.stringValue
                ?? cfg["auth_pass_env"]?.stringValue.flatMap { ProcessInfo.processInfo.environment[$0] }
                ?? ""
            let allowChangePassword = cfg["allow_change_password"]?.boolValue ?? true

            var users: [AFPServerUser] = []
            if let user = authUser {
                users.append(AFPServerUser(
                    username: user,
                    password: authPass,
                    canChangePassword: allowChangePassword
                ))
            }
            if !allowGuest && users.isEmpty {
                throw AfterTalkMCPError.invalidArgument("afp_server requires 'auth_user' when 'allow_guest' is false.")
            }
            let userStore: (any AFPServerUserStore)? = (allowChangePassword && !users.isEmpty)
                ? InMemoryAFPUserStore(users: users)
                : nil
            let supportedUAMs: [String] = users.isEmpty ? ["No User Authent"] : AFPServerUAM.allNames
            let iface = cfg["interface"]?.stringValue ?? configuration.defaultInterface ?? NetworkInterfaces.defaultEthernetInterface()
            let afpCfg = AFPServerConfig(
                serverName: serverName,
                interface: enableAppleTalk ? iface : "",
                enableAppleTalk: enableAppleTalk,
                enableTCP: enableTCP,
                tcpPort: tcpPort,
                enableBonjour: enableBonjour,
                enableSLP: enableSLP,
                supportedUAMs: supportedUAMs,
                allowGuest: allowGuest,
                users: users,
                userStore: userStore,
                loginMessage: loginMessage
            )
            let server = try await AFPServerCore(config: afpCfg, volumes: volumes)
            let startErrorBox = StartErrorBox()
            let task = Task<Void, Never> {
                do {
                    try await server.start()
                } catch is CancellationError {
                    // Normal shutdown
                } catch {
                    startErrorBox.set(error)
                    await server.stop()
                }
            }
            await server.waitUntilListening()
            if let err = startErrorBox.error {
                task.cancel()
                throw err
            }
            let actualTCPPort = await server.boundTCPPort ?? tcpPort
            let summary: Value = .object([
                "server_name": .string(serverName),
                "enable_appletalk": .bool(enableAppleTalk),
                "enable_tcp": .bool(enableTCP),
                "tcp_port": .int(Int(actualTCPPort)),
                "allow_guest": .bool(allowGuest),
                "auth_user": authUser.map { .string($0) } ?? .null,
                "allow_change_password": .bool(userStore != nil),
                "supports_change_password": .bool(afpCfg.supportsPasswordChange),
                "volumes": .array(volumes.map { .string($0.name) }),
            ])
            services[sid] = ManagedServiceEntry(id: sid, kind: "afp_server", startedAt: Date(), handle: .afpServer(server: server, task: task, configSummary: summary))

        case "print_server", "print", "lpr":
            let printerName = cfg["printer_name"]?.stringValue ?? "AfterTalk LaserWriter"
            let zone = cfg["zone"]?.stringValue ?? "*"
            let outDirStr = cfg["output_dir"]?.stringValue
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/AfterTalk Prints").path
            let outDir = URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath(outDirStr))
            let modeStr = cfg["output_mode"]?.stringValue?.lowercased() ?? "pdf"
            let outputMode: PrintOutputMode
            if modeStr == "cups", let cups = cfg["cups_printer"]?.stringValue, !cups.isEmpty {
                outputMode = .cupsPrinter(name: cups)
            } else if modeStr == "postscript" {
                outputMode = .savePostScript(directory: outDir)
            } else {
                outputMode = .savePDF(directory: outDir)
            }

            let recorder = PrintJobRecorder()
            var papServers: [PAPServer] = []
            var openedIO: (any AppleTalkDatagramIO)? = nil
            var lprServer: LPRServer? = nil
            var boundLPRPort: UInt16 = 0

            let defaultEnablePAP = (lowerKind != "lpr")
            let enablePAP = cfg["enable_pap"]?.boolValue ?? defaultEnablePAP
            if enablePAP {
                let txSpec = Self.decodeTransportFromDict(cfg["transport"])
                let tx = try resolveAppleTalkTransport(txSpec)
                let papCfg = PAPServerConfiguration(printerName: printerName, zone: zone)
                let opened = try await openDatagramIO(transport: tx, replySocket: papCfg.slsSocket, isServerNode: true)
                openedIO = opened.io
                let pap = PAPServer(
                    io: opened.io,
                    interface: opened.interface,
                    ownsIO: false,
                    configuration: papCfg,
                    onJobReceived: { job in
                        let title = job.metadata.title ?? "Untitled"
                        let from = "\(job.sourceAddress.network).\(job.sourceAddress.node)"
                        let detail = (try? await PrintOutputBackend.processAsync(job: job, mode: outputMode).detail) ?? "saved"
                        recorder.record(title: title, source: from, byteCount: job.data.count, outputDetail: detail)
                    }
                )
                _ = try await pap.start()
                papServers.append(pap)
            }

            let lprObj = cfg["lpr"]?.objectValue
            let enableLPR = lprObj?["enabled"]?.boolValue ?? cfg["enable_lpr"]?.boolValue ?? (lowerKind == "lpr")
            if enableLPR {
                let lprPort = UInt16(lprObj?["port"]?.intValue ?? cfg["lpr_port"]?.intValue ?? Int(LPRConstants.defaultPort))
                let lprCfg = LPRServerConfiguration(printerName: printerName, port: lprPort)
                let lpr = LPRServer(configuration: lprCfg) { job in
                    let detail = (try? await PrintOutputBackend.processAsync(job: job, mode: outputMode).detail) ?? "saved"
                    recorder.record(title: job.metadata.title ?? "LPR Job", source: "LPR", byteCount: job.data.count, outputDetail: detail)
                }
                boundLPRPort = try await lpr.start()
                lprServer = lpr
            }

            let summary: Value = .object([
                "printer_name": .string(printerName),
                "zone": .string(zone),
                "pap_enabled": .bool(enablePAP),
                "lpr_enabled": .bool(lprServer != nil),
                "lpr_port": lprServer != nil ? .int(Int(boundLPRPort)) : .null,
            ])
            services[sid] = ManagedServiceEntry(
                id: sid,
                kind: "print_server",
                startedAt: Date(),
                handle: .printServer(papServers: papServers, lprServer: lprServer, io: openedIO, jobs: recorder, configSummary: summary)
            )

        case "router":
            let portSpecs = cfg["ports"]?.arrayValue ?? []
            var portConfigs: [RouterPortConfig] = []
            for p in portSpecs {
                if let specStr = p.stringValue {
                    portConfigs.append(try RouterPortConfig.parseCLISpec(specStr))
                } else if let obj = p.objectValue, let specStr = obj["spec"]?.stringValue {
                    portConfigs.append(try RouterPortConfig.parseCLISpec(specStr))
                } else if let obj = p.objectValue, let peer = obj["aurp_peer"]?.stringValue {
                    let localPort = UInt16(obj["local_port"]?.intValue ?? Int(AURPConstants.defaultPort))
                    portConfigs.append(try RouterPortConfig.parseAURPPeerSpec(peer, localPort: localPort))
                }
            }
            guard !portConfigs.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("router requires config.ports (e.g. ['vmenet0:100-105:Engineering', 'ltoudp:200:LocalTalk']).")
            }
            let rCfg = AppleTalkRouterConfig(ports: portConfigs)
            try rCfg.validate()
            let router = AppleTalkRouter(config: rCfg)
            try await router.start()
            services[sid] = ManagedServiceEntry(id: sid, kind: "router", startedAt: Date(), handle: .router(router: router))

        case "macip":
            let name = cfg["gateway_name"]?.stringValue ?? "AfterTalk MacIP"
            let zone = cfg["zone"]?.stringValue ?? "*"
            let subnetStr = cfg["subnet"]?.stringValue ?? "192.168.199.0/24"
            guard let subnet = IPv4Subnet(cidr: subnetStr) else {
                throw AfterTalkMCPError.invalidArgument("Invalid CIDR subnet '\(subnetStr)'.")
            }
            let dns = cfg["dns_server"]?.stringValue.flatMap { IPv4Address($0) } ?? SystemDNSResolver.defaultDNSServer()
            let gCfg = MacIPGatewayConfiguration(gatewayName: name, zone: zone, subnet: subnet, dnsServer: dns)
            let tx = try resolveAppleTalkTransport(Self.decodeTransportFromDict(cfg["transport"]))
            let opened = try await openDatagramIO(transport: tx, replySocket: gCfg.socket, isServerNode: true)
            let gw = MacIPGateway(io: opened.io, interface: opened.interface, ownsIO: false, configuration: gCfg)
            _ = try await gw.start()
            services[sid] = ManagedServiceEntry(id: sid, kind: "macip", startedAt: Date(), handle: .macip(gateway: gw, io: opened.io))

        case "time_server":
            var timeLord: TimeLordServer? = nil
            var sntp: SNTPServer? = nil
            var openedIO: (any AppleTalkDatagramIO)? = nil
            let enableTL = cfg["enable_timelord"]?.boolValue ?? false
            let enableSNTP = cfg["enable_sntp"]?.boolValue ?? true
            if enableTL {
                let tx = try resolveAppleTalkTransport(Self.decodeTransportFromDict(cfg["transport"]))
                let tlCfg = TimeLordServerConfiguration(
                    serverName: cfg["name"]?.stringValue ?? TimeLordServerConfiguration.defaultServerName(),
                    zone: cfg["zone"]?.stringValue ?? "*"
                )
                let opened = try await openDatagramIO(transport: tx, replySocket: tlCfg.socket ?? 0x25, isServerNode: true)
                openedIO = opened.io
                let tl = TimeLordServer(io: opened.io, interface: opened.interface, ownsIO: false, configuration: tlCfg)
                _ = try await tl.start()
                timeLord = tl
            }
            if enableSNTP {
                let port = UInt16(cfg["sntp_port"]?.intValue ?? Int(SNTPConstants.defaultPort))
                let sCfg = SNTPServerConfiguration(port: port)
                let srv = SNTPServer(configuration: sCfg)
                _ = try await srv.start()
                sntp = srv
            }
            services[sid] = ManagedServiceEntry(id: sid, kind: "time_server", startedAt: Date(), handle: .timeServer(timeLord: timeLord, sntp: sntp, io: openedIO))

        case "netboot":
            let imagesDir = cfg["images_dir"]?.stringValue
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("NetBoot").path
            let serverIP = cfg["server_ip"]?.stringValue.flatMap { NetBootIPv4(string: $0) }
                ?? NetBootServerCoordinator.detectDefaultServerIP()
            let nbCfg = NetBootServerConfiguration(
                imagesDirectory: URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath(imagesDir)),
                serverIP: serverIP,
                tftpPort: UInt16(cfg["tftp_port"]?.intValue ?? Int(TFTPConstants.defaultPort)),
                bsdpPort: UInt16(cfg["bsdp_port"]?.intValue ?? Int(BOOTPConstants.serverPort)),
                startAFPServer: cfg["start_afp_server"]?.boolValue ?? true,
                afpPort: UInt16(cfg["afp_port"]?.intValue ?? 548),
                serverName: cfg["server_name"]?.stringValue ?? "AfterTalk NetBoot"
            )
            let nb = NetBootServerCoordinator(configuration: nbCfg)
            _ = try await nb.start()
            services[sid] = ManagedServiceEntry(id: sid, kind: "netboot", startedAt: Date(), handle: .netboot(coordinator: nb))

        case "retro_proxy":
            var httpSrv: RetroHTTPProxyServer? = nil
            var tlsSrv: RetroTLSBridgeServer? = nil
            let httpPort = UInt16(cfg["http_port"]?.intValue ?? 8080)
            let bindHost = cfg["bind_host"]?.stringValue ?? "127.0.0.1"
            let rawMode = (cfg["mode"] ?? cfg["transform_mode"] ?? cfg["transform"])?.stringValue?.lowercased()
            let mode = rawMode.flatMap { RetroTransformMode(rawValue: $0) } ?? .passthrough
            let upgradeHTTPS = cfg["upgrade_http_to_https"]?.boolValue ?? true
            let transcodeImages = cfg["transcode_modern_images"]?.boolValue ?? true
            let maxImgWidth = cfg["max_image_width"]?.intValue ?? 640
            let waybackDate = cfg["wayback_date"]?.stringValue ?? "19991231"
            let httpCfg = RetroHTTPProxyConfiguration(
                bindHost: bindHost,
                port: httpPort,
                transformMode: mode,
                upgradeHTTPToHTTPS: upgradeHTTPS,
                waybackDate: waybackDate,
                transcodeModernImages: transcodeImages,
                maxImageWidth: maxImgWidth
            )
            let h = RetroHTTPProxyServer(configuration: httpCfg)
            _ = try await h.start()
            httpSrv = h
            if cfg["enable_tls_bridge"]?.boolValue == true {
                let t = RetroTLSBridgeServer()
                _ = try await t.start(rules: TLSBridgePreset.defaultRules())
                tlsSrv = t
            }
            services[sid] = ManagedServiceEntry(id: sid, kind: "retro_proxy", startedAt: Date(), handle: .retroProxy(http: httpSrv, tls: tlsSrv))

        case "arap":
            let enableTCP = cfg["enable_tcp"]?.boolValue ?? true
            let tcpPort = enableTCP ? UInt16(cfg["tcp_port"]?.intValue ?? Int(ARAPConstants.defaultTCPPort)) : nil
            let aCfg = ARAPServerConfiguration(
                tcpPort: tcpPort,
                zone: cfg["zone"]?.stringValue ?? ARAPConstants.defaultZone,
                serverName: cfg["server_name"]?.stringValue ?? ARAPConstants.defaultServerName,
                authPolicy: ARAPAuthPolicy(allowGuest: cfg["allow_guest"]?.boolValue ?? true)
            )
            let arap = ARAPServer(configuration: aCfg)
            try await arap.start()
            services[sid] = ManagedServiceEntry(id: sid, kind: "arap", startedAt: Date(), handle: .arap(server: arap))

        case "adsp_bridge":
            let summary: Value = .object(cfg)
            let task = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            services[sid] = ManagedServiceEntry(id: sid, kind: "adsp_bridge", startedAt: Date(), handle: .adspBridge(task: task, summary: summary))

        default:
            throw AfterTalkMCPError.invalidArgument("Unknown service kind '\(kind)'.")
        }

        await eventBus.notifyResourceUpdated("aftertalk://services", "aftertalk://services/\(sid)/snapshot")
        return try await serviceStatus(serviceID: sid)
    }

    public func stopService(serviceID: String, graceSeconds: Int?) async throws -> Value {
        guard let entry = services.removeValue(forKey: serviceID) else {
            throw AfterTalkMCPError.serviceNotFound(serviceID)
        }
        switch entry.handle {
        case .packetMonitor:
            packetBuffer.task?.cancel()
            packetBuffer.task = nil
            packetBuffer.isCapturing = false
        case .afpServer(let server, let task, _):
            if let grace = graceSeconds, grace > 0 {
                await server.stop(grace: .seconds(grace))
            } else {
                await server.stop()
            }
            task.cancel()
        case .printServer(let paps, let lpr, let io, _, _):
            for p in paps { await p.stop() }
            if let lpr { await lpr.stop() }
            if let io { await io.close() }
        case .router(let router):
            await router.stop()
        case .macip(let gw, let io):
            await gw.stop()
            await io.close()
        case .timeServer(let tl, let sntp, let io):
            if let tl { await tl.stop() }
            if let sntp { await sntp.stop() }
            if let io { await io.close() }
        case .netboot(let nb):
            await nb.stop()
        case .retroProxy(let http, let tls):
            if let http { await http.stop() }
            if let tls { await tls.stop() }
        case .arap(let arap):
            await arap.stop()
        case .adspBridge(let task, _):
            task.cancel()
        }

        await eventBus.notifyResourceUpdated("aftertalk://services")
        return .object(["service_id": .string(serviceID), "kind": .string(entry.kind), "stopped": .bool(true)])
    }

    public func serviceStatus(serviceID: String) async throws -> Value {
        guard let entry = services[serviceID] else {
            throw AfterTalkMCPError.serviceNotFound(serviceID)
        }
        switch entry.handle {
        case .packetMonitor:
            return await packetsResourceSnapshot()
        case .afpServer(let server, _, let summary):
            let activeSessions = await server.sessions()
            return .object([
                "service_id": .string(serviceID),
                "kind": .string("afp_server"),
                "config": summary,
                "active_sessions": .array(activeSessions.map { s in
                    .object([
                        "id": .int(Int(s.id)),
                        "client": .string(s.clientDescription),
                        "user": .string(s.userName),
                        "is_guest": .bool(s.isGuest),
                        "open_forks": .int(s.openForks),
                        "open_volumes": .array(s.openVolumes.map { .string($0) }),
                    ])
                }),
            ])
        case .printServer(_, _, _, let jobs, let summary):
            return .object([
                "service_id": .string(serviceID),
                "kind": .string("print_server"),
                "config": summary,
                "recent_jobs": MCPValueCodec.encodeValue(jobs.list()),
            ])
        case .router(let router):
            return encodeRouterSnapshot(await router.snapshot(), serviceID: serviceID)
        case .macip(let gw, _):
            return encodeMacIPSnapshot(await gw.snapshot(), serviceID: serviceID)
        case .timeServer(let tl, let sntp, _):
            var obj: [String: Value] = ["service_id": .string(serviceID), "kind": .string("time_server")]
            if let tl {
                let s = await tl.snapshot()
                obj["timelord"] = .object([
                    "is_running": .bool(s.isRunning),
                    "server_name": .string(s.serverName),
                    "requests_served": .int(Int(s.requestsServed)),
                ])
            }
            if let sntp {
                let s = await sntp.snapshot()
                obj["sntp"] = .object([
                    "is_running": .bool(s.isRunning),
                    "port": .int(Int(s.boundPort ?? 0)),
                    "requests_served": .int(Int(s.requestsServed)),
                ])
            }
            return .object(obj)
        case .netboot(let nb):
            let s = await nb.snapshot()
            return .object([
                "service_id": .string(serviceID),
                "kind": .string("netboot"),
                "is_running": .bool(s.isRunning),
                "images_count": .int(s.images.count),
                "tftp_transfers": .int(Int(s.tftp?.transfersCompleted ?? 0)),
                "bsdp_clients": .int(s.bsdp?.activeNetBoot1Leases.count ?? 0),
            ])
        case .retroProxy(let http, _):
            var obj: [String: Value] = ["service_id": .string(serviceID), "kind": .string("retro_proxy"), "is_running": .bool(true)]
            if let http {
                let st = await http.stats()
                let httpCfg = await http.configuration
                obj["http_port"] = .int(Int(st.boundPort))
                obj["total_requests"] = .int(Int(st.totalRequests))
                obj["transform_mode"] = .string(httpCfg.transformMode.rawValue)
                obj["transcode_modern_images"] = .bool(httpCfg.transcodeModernImages)
            }
            return .object(obj)
        case .arap(let arap):
            let s = await arap.snapshot()
            return .object([
                "service_id": .string(serviceID),
                "kind": .string("arap"),
                "is_running": .bool(s.isRunning),
                "zone": .string(s.zone),
                "active_clients": .int(s.clients.count),
                "total_sessions_served": .int(Int(s.totalSessionsServed)),
            ])
        case .adspBridge(_, let summary):
            return .object(["service_id": .string(serviceID), "kind": .string("adsp_bridge"), "config": summary])
        }
    }

    public func serviceAction(serviceID: String, action: String, params: [String: Value]?) async throws -> Value {
        guard let entry = services[serviceID] else {
            throw AfterTalkMCPError.serviceNotFound(serviceID)
        }
        let p = params ?? [:]
        switch (entry.handle, action.lowercased()) {
        case (.packetMonitor, "clear"):
            packetBuffer.packets.removeAll(keepingCapacity: true)
            packetBuffer.totalCaptured = 0
            packetBuffer.nextID = 1
            packetBuffer.selectedPacketID = nil
            await eventBus.notifyResourceUpdated("aftertalk://packets")
            return .object(["service_id": .string(serviceID), "action": .string("clear"), "ok": .bool(true)])

        case (.packetMonitor, "select_packet"):
            packetBuffer.selectedPacketID = p["packet_id"]?.intValue.map { UInt64(max(0, $0)) }
            await eventBus.notifyResourceUpdated("aftertalk://packets")
            return .object(["service_id": .string(serviceID), "selected_packet_id": packetBuffer.selectedPacketID.map { .int(Int($0)) } ?? .null])

        case (.afpServer(let server, _, _), "broadcast_message"):
            guard let msg = p["message"]?.stringValue else {
                throw AfterTalkMCPError.invalidArgument("'message' is required.")
            }
            await server.sendServerMessage(msg)
            return .object(["service_id": .string(serviceID), "broadcast": .string(msg), "ok": .bool(true)])

        case (.afpServer(let server, _, _), "disconnect_peer"):
            guard let pid = p["peer_id"]?.stringValue, !pid.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'peer_id' is required.")
            }
            await server.disconnectPeer(peerID: pid)
            return .object(["service_id": .string(serviceID), "disconnected_peer": .string(pid), "ok": .bool(true)])

        case (.printServer(_, _, _, let jobs, _), "list_jobs"):
            return .object(["service_id": .string(serviceID), "jobs": MCPValueCodec.encodeValue(jobs.list())])

        default:
            throw AfterTalkMCPError.invalidArgument("Unsupported action '\(action)' for service kind '\(entry.kind)'.")
        }
    }

    func allocatePacketID() -> UInt64 {
        let id = packetBuffer.nextID
        packetBuffer.nextID += 1
        return id
    }

    func appendBufferedPacket(_ pkt: DecodedAppleTalkPacket) {
        packetBuffer.totalCaptured += 1
        packetBuffer.packets.append(pkt)
        if packetBuffer.packets.count > PacketBufferState.capacity {
            packetBuffer.packets.removeFirst(packetBuffer.packets.count - PacketBufferState.capacity)
        }
    }

    func encodeRouterSnapshot(_ snap: RouterSnapshot, serviceID: String) -> Value {
        .object([
            "service_id": .string(serviceID),
            "kind": .string("router"),
            "ports": .array(snap.ports.map { p in
                .object([
                    "id": .string(p.id),
                    "kind": .string(p.kind.displayName),
                    "seed_mode": .string(p.seedMode.displayName),
                    "address": p.address.map { .string("\($0.network).\($0.node)") } ?? .null,
                    "zones": .array(p.zones.map { .string($0) }),
                    "rx_packets": .int(Int(p.rxPackets)),
                    "tx_packets": .int(Int(p.txPackets)),
                    "forwarded_packets": .int(Int(p.forwardedPackets)),
                    "dropped_packets": .int(Int(p.droppedPackets)),
                ])
            }),
            "routes": .array(snap.routes.map { r in
                .object([
                    "range": .string("\(r.networkRange.start)-\(r.networkRange.end)"),
                    "port_id": .string(r.portID),
                    "hops": .int(Int(r.hops)),
                    "state": .string(r.state.rawValue),
                    "zones": .array(r.zones.map { .string($0) }),
                ])
            }),
            "zones": .array(snap.zones.map { .string($0.zoneName) }),
            "counters": .object([
                "forwarded": .int(Int(snap.stats.totalForwarded)),
                "dropped": .int(Int(snap.stats.totalDropped)),
                "local_delivered": .int(Int(snap.stats.totalLocalDelivered)),
            ]),
        ])
    }

    func encodeMacIPSnapshot(_ snap: MacIPGatewaySnapshot, serviceID: String) -> Value {
        .object([
            "service_id": .string(serviceID),
            "kind": .string("macip"),
            "is_running": .bool(snap.isRunning),
            "gateway_name": .string(snap.gatewayName),
            "interface": .string(snap.interface),
            "bound_address": snap.boundAddress.map { .string("\($0.network).\($0.node).\($0.socket)") } ?? .null,
            "subnet": .string(snap.subnet.description),
            "gateway_ip": .string(snap.gatewayIP.description),
            "dns_server": .string(snap.dnsServer.description),
            "active_tcp": .int(snap.activeTCPConnections),
            "active_udp": .int(snap.activeUDPFlows),
            "leases": .array(snap.leases.map { l in
                .object([
                    "ip": .string(l.ipAddress.description),
                    "appletalk": .string(l.appleTalkAddressString),
                    "kind": .string(l.kind.rawValue),
                ])
            }),
        ])
    }

    // MARK: - P2P Trusted Peers (`p2p_*`)

    func ensureP2PManager() throws -> P2PManager {
        if let existing = p2pManager { return existing }
        let identity = try NodeIdentity.loadOrCreate()
        let store = TrustStore()
        let mgr = P2PManager(identity: identity, trustStore: store)
        p2pManager = mgr
        return mgr
    }

    public func p2pStatus(includeDirectory: Bool, query: String?, accessFilter: String?) async throws -> Value {
        let mgr = try ensureP2PManager()
        let cfg = await mgr.currentConfig()
        let snap = await mgr.snapshot()
        var obj: [String: Value] = [
            "is_running": .bool(snap.isRunning),
            "peer_code": .string(snap.peerCode),
            "fingerprint": .string(snap.fingerprint),
            "display_name": .string(cfg.displayName),
            "zone_name": .string(cfg.zoneName),
            "visibility": .string(snap.visibility.rawValue),
            "connected_relays": .int(snap.connectedRelayCount),
            "relays": .array(snap.relayStatuses.map { r in
                var relayObj: [String: Value] = [
                    "url": .string(r.url),
                    "state": .string(r.state.rawValue),
                    "events_received": .int(r.eventsReceived),
                    "events_published": .int(r.eventsPublished),
                ]
                if let err = r.lastError {
                    relayObj["error"] = .string(err)
                }
                return .object(relayObj)
            }),
            "trusted_peers": .array(snap.trustedPeers.map { p in
                let connState = snap.connectionStates[p.peerID].map { "\($0)" } ?? "offline"
                return .object([
                    "peer_id": .string(p.peerID),
                    "fingerprint": .string(p.fingerprint),
                    "display_name": .string(p.displayName),
                    "zone_name": .string(p.zoneName),
                    "state": .string(connState),
                    "apple_share": .bool(p.permissions.allowAppleShare),
                    "printing": .bool(p.permissions.allowPrinting),
                    "bridge_local_macs": .bool(p.permissions.allowRouterBridge),
                    "hub_mode": .bool(p.permissions.allowPeerToPeerTransit),
                ])
            }),
            "incoming_requests": .array(snap.incomingRequests.map { r in
                .object([
                    "peer_id": .string(r.peerID),
                    "fingerprint": .string(r.fingerprint),
                    "display_name": .string(r.displayName),
                    "zone_name": .string(r.zoneName),
                    "note": .string(r.note),
                ])
            }),
            "outgoing_requests": .array(snap.outgoingRequests.map { r in
                .object([
                    "peer_id": .string(r.peerID),
                    "display_name": .string(r.displayName),
                ])
            }),
        ]
        if includeDirectory {
            let q = query?.lowercased() ?? ""
            let filter = accessFilter?.lowercased() ?? "all"
            let cards = snap.directoryPeers.filter { c in
                let matchesQ = q.isEmpty || c.displayName.lowercased().contains(q) || c.zoneName.lowercased().contains(q) || c.fingerprint.lowercased().contains(q)
                let matchesAccess = filter == "all" || (filter == "public" && c.isPublicOpen) || (filter == "approval" && !c.isPublicOpen)
                return matchesQ && matchesAccess
            }
            let dirValues: [Value] = cards.map { c in
                .object([
                    "peer_id": .string(c.peerID),
                    "fingerprint": .string(c.fingerprint),
                    "display_name": .string(c.displayName),
                    "zone_name": .string(c.zoneName),
                    "note": .string(c.note),
                    "is_public": .bool(c.isPublicOpen),
                ])
            }
            obj["directory"] = .array(dirValues)
        }
        return .object(obj)
    }

    public func p2pConfigure(params: [String: Value]) async throws -> Value {
        let mgr = try ensureP2PManager()
        if let enabled = params["enabled"]?.boolValue {
            if enabled && !p2pStarted {
                await mgr.start()
                p2pStarted = true
            } else if !enabled && p2pStarted {
                await mgr.stop()
                p2pStarted = false
            }
        }
        if let visStr = params["visibility"]?.stringValue, let vis = PeerVisibility(rawValue: visStr.lowercased()) {
            await mgr.setVisibility(vis)
        }
        await mgr.updateConfig { cfg in
            if let name = params["display_name"]?.stringValue { cfg.displayName = name }
            if let zone = params["zone"]?.stringValue { cfg.zoneName = zone }
            if let note = params["note"]?.stringValue { cfg.note = note }
            if let relays = params["relays"]?.arrayValue?.compactMap(\.stringValue), !relays.isEmpty { cfg.relays = relays }
            if let relayOnly = params["relay_only"]?.boolValue { cfg.turnServer.relayOnly = relayOnly }
        }
        await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
        return try await p2pStatus(includeDirectory: false, query: nil, accessFilter: nil)
    }

    public func p2pPeerAction(
        action: String,
        peerID: String?,
        greeting: String?,
        expiresHours: Double?,
        permissions: [String: Value]?,
        shareOverrides: [String: String]?
    ) async throws -> Value {
        let mgr = try ensureP2PManager()
        let snap = await mgr.snapshot()

        func resolvePeerQuery(_ raw: String?) throws -> String {
            guard let q = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'peer_id' is required for P2P action '\(action)'.")
            }
            let lower = q.lowercased()
            if let m = snap.trustedPeers.first(where: { $0.peerID.lowercased() == lower || $0.fingerprint.lowercased().hasPrefix(lower) }) {
                return m.peerID
            }
            if let m = snap.incomingRequests.first(where: { $0.peerID.lowercased() == lower || $0.fingerprint.lowercased().hasPrefix(lower) }) {
                return m.peerID
            }
            if let m = snap.outgoingRequests.first(where: { $0.peerID.lowercased() == lower }) {
                return m.peerID
            }
            return q
        }

        switch action.lowercased() {
        case "invite":
            var perms = PeerPermissions()
            if let p = permissions {
                if let v = p["apple_share"]?.boolValue { perms.allowAppleShare = v }
                if let v = p["printing"]?.boolValue { perms.allowPrinting = v }
                if let v = p["bridge_local_macs"]?.boolValue { perms.allowRouterBridge = v }
                if let v = p["hub_mode"]?.boolValue { perms.allowPeerToPeerTransit = v }
            }
            let created = await mgr.createInviteURI(permissions: perms)
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("invite"), "invite_uri": .string(created.uri)])

        case "request":
            guard let ref = peerID, !ref.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'peer_id' (aft1... code or invite URI) is required for 'request'.")
            }
            _ = try await mgr.sendTrustRequest(peerReference: ref, note: greeting ?? "")
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("request"), "reference": .string(ref), "sent": .bool(true)])

        case "connect_public":
            let resolved = try resolvePeerQuery(peerID)
            try await mgr.connectPublicGuest(peerID: resolved)
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("connect_public"), "peer_id": .string(resolved), "ok": .bool(true)])

        case "approve":
            let resolved = try resolvePeerQuery(peerID)
            var perms = PeerPermissions()
            if let p = permissions {
                if let v = p["apple_share"]?.boolValue { perms.allowAppleShare = v }
                if let v = p["printing"]?.boolValue { perms.allowPrinting = v }
                if let v = p["bridge_local_macs"]?.boolValue { perms.allowRouterBridge = v }
                if let v = p["hub_mode"]?.boolValue { perms.allowPeerToPeerTransit = v }
            }
            try await mgr.approveRequest(peerID: resolved, permissions: perms)
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("approve"), "peer_id": .string(resolved), "ok": .bool(true)])

        case "ignore":
            let resolved = try resolvePeerQuery(peerID)
            await mgr.ignoreRequest(peerID: resolved)
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("ignore"), "peer_id": .string(resolved), "ok": .bool(true)])

        case "cancel":
            let resolved = try resolvePeerQuery(peerID)
            await mgr.cancelOutgoingRequest(peerID: resolved)
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("cancel"), "peer_id": .string(resolved), "ok": .bool(true)])

        case "revoke":
            let resolved = try resolvePeerQuery(peerID)
            await mgr.revokePeer(peerID: resolved)
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("revoke"), "peer_id": .string(resolved), "ok": .bool(true)])

        case "block":
            let resolved = try resolvePeerQuery(peerID)
            await mgr.blockPeer(peerID: resolved)
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("block"), "peer_id": .string(resolved), "ok": .bool(true)])

        case "set_permissions":
            let resolved = try resolvePeerQuery(peerID)
            let p = permissions ?? [:]
            await mgr.updatePeerPermissions(peerID: resolved) { perms in
                if let v = p["apple_share"]?.boolValue { perms.allowAppleShare = v }
                if let v = p["printing"]?.boolValue { perms.allowPrinting = v }
                if let v = p["bridge_local_macs"]?.boolValue { perms.allowRouterBridge = v }
                if let v = p["hub_mode"]?.boolValue { perms.allowPeerToPeerTransit = v }
            }
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("set_permissions"), "peer_id": .string(resolved), "ok": .bool(true)])

        case "set_share_acl":
            let resolved = try resolvePeerQuery(peerID)
            guard let overrides = shareOverrides, !overrides.isEmpty else {
                throw AfterTalkMCPError.invalidArgument("'share_overrides' is required for set_share_acl.")
            }
            for (share, levelStr) in overrides {
                let level: AFPShareAccessLevel?
                switch levelStr.lowercased() {
                case "default": level = nil
                case "hidden": level = .hidden
                case "read_only", "readonly": level = .readOnly
                case "read_write", "readwrite": level = .readWrite
                default:
                    throw AfterTalkMCPError.invalidArgument("Invalid share ACL '\(levelStr)'. Use default, hidden, read_only, or read_write.")
                }
                await mgr.setShareOverride(peerID: resolved, shareName: share, level: level)
            }
            await eventBus.notifyResourceUpdated("aftertalk://p2p/state")
            return .object(["action": .string("set_share_acl"), "peer_id": .string(resolved), "ok": .bool(true)])

        default:
            throw AfterTalkMCPError.invalidArgument("Unknown p2p_peer action '\(action)'.")
        }
    }

    // MARK: - OS Mounts (`AFPFuse` on Linux / FSKit on macOS)

    public func listMounts() async -> Value {
        #if os(Linux)
        let status = FuseMountSession.probeEnvironment()
        let active: [Value] = fuseMounts.map { mp, entry in
            .object([
                "mount_point": .string(mp),
                "volume": .string(entry.volumeName),
                "host": .string(entry.host),
                "backend": .string("fuse3"),
            ])
        }
        return .object([
            "platform": .string("linux_fuse3"),
            "fuse_available": .bool(status.isReady),
            "mounts": .array(active),
        ])
        #else
        var mounts: [Value] = []
        if let procOut = await Self.runSubprocess("/sbin/mount", args: []) {
            for line in procOut.split(separator: "\n") where line.contains("(aft,") || line.contains("aft://") {
                mounts.append(.object(["raw": .string(String(line)), "backend": .string("fskit")]))
            }
        }
        return .object([
            "platform": .string("macos_fskit"),
            "mounts": .array(mounts),
        ])
        #endif
    }

    public func mountVolume(
        mountPoint: String,
        savedServer: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        volume: String?,
        readOnly: Bool
    ) async throws -> Value {
        let resolvedMP = URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath(mountPoint)).standardizedFileURL.path
        try FileManager.default.createDirectory(atPath: resolvedMP, withIntermediateDirectories: true)

        #if os(Linux)
        let connVal = try await connectAFP(
            savedServer: savedServer,
            transport: transport,
            credentials: credentials,
            volume: volume,
            readOnly: readOnly,
            openInGUI: false
        )
        guard let sid = connVal.objectValue?["session_id"]?.stringValue,
              let managed = sessions.removeValue(forKey: sid),
              let volName = await managed.session.volumeName,
              let volID = await managed.session.currentVolumeID else {
            throw AfterTalkMCPError.operationFailed("Could not open AFP volume for Linux FUSE mount.")
        }
        let client = await managed.session.afpClient
        let cfg = AFPFuseConfiguration(
            volumeID: volID,
            volumeName: volName,
            readOnly: readOnly,
            uid: UInt32(Glibc.getuid()),
            gid: UInt32(Glibc.getgid())
        )
        let fs = AFPFuseFileSystem(client: client, config: cfg)
        let fuseSession = FuseMountSession(mountPoint: resolvedMP, filesystem: fs, fsName: "aft://\(managed.hostDescription)/\(volName)")
        let task = Task<Void, Never> { _ = try? await fuseSession.mountAndRun() }
        fuseMounts[resolvedMP] = (fuseSession, client, volID, volName, managed.hostDescription, task)
        return .object([
            "mount_point": .string(resolvedMP),
            "volume": .string(volName),
            "backend": .string("fuse3"),
            "mounted": .bool(true),
        ])
        #else
        let saved = savedServer.flatMap { name in
            loadSavedServersSafe().first { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.key == name }
        }
        let host = transport?.host ?? saved?.host ?? ""
        guard !host.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("Provide 'saved_server' or 'transport.host' for macOS FSKit mount.")
        }
        let port = transport?.port ?? saved?.port ?? 548
        let user = credentials?.username ?? saved?.username ?? "guest"
        let volPath = volume.map { "/\($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0)" } ?? "/"
        let urlStr = "aft://\(user)@\(host):\(port)\(volPath)"
        let output = await Self.runSubprocess("/sbin/mount", args: ["-F", "-t", "aft", urlStr, resolvedMP])
        return .object([
            "mount_point": .string(resolvedMP),
            "url": .string(urlStr),
            "backend": .string("fskit"),
            "output": .string(output ?? ""),
        ])
        #endif
    }

    public func unmountVolume(mountPoint: String) async throws -> Value {
        let resolvedMP = URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath(mountPoint)).standardizedFileURL.path
        #if os(Linux)
        if let entry = fuseMounts.removeValue(forKey: resolvedMP) {
            entry.session.stop()
            entry.task.cancel()
            try? await entry.client.closeVolume(entry.volumeID)
            await entry.client.disconnect()
            return .object(["mount_point": .string(resolvedMP), "unmounted": .bool(true)])
        }
        try? await FuseMountSession.unmountAsync(mountPoint: resolvedMP)
        return .object(["mount_point": .string(resolvedMP), "unmounted": .bool(true)])
        #else
        _ = await Self.runSubprocess("/sbin/umount", args: [resolvedMP])
        return .object(["mount_point": .string(resolvedMP), "unmounted": .bool(true)])
        #endif
    }

    // MARK: - Program Linking / PPC Toolbox (`ppc_*`)

    private func resolvePPCDestination(
        target: String,
        zone: String,
        opened: OpenedAppleTalkIO,
        replySocket: UInt8
    ) async throws -> AppleTalkAddress {
        if let addr = try? AppleTalkAddressParser.parse(target) {
            return addr
        }
        let (localAddr, _) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
            interface: opened.interface,
            io: opened.io,
            replySocket: replySocket,
            fetchZoneList: false,
            probeTimeout: .milliseconds(350)
        )
        let hosts = try await PPCClient.discoverHosts(
            io: opened.io,
            localAddress: localAddr,
            replySocket: replySocket,
            zone: zone,
            timeout: .seconds(3)
        )
        if let match = hosts.first(where: { $0.name.caseInsensitiveCompare(target) == .orderedSame }) {
            return match.address
        }
        throw AfterTalkMCPError.invalidArgument("Could not find PPCToolBox host '\(target)' in zone '\(zone)'.")
    }

    private static func matchPortRec(named portName: String, from ports: [PortInfoRec]) -> PPCPortRec {
        if let match = PPCClient.matchPort(named: portName, in: ports) {
            return match
        }
        return PPCPortRec(name: portName, kind: .string("MACSep01"))
    }

    public func ppcListPorts(
        target: String,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value {
        if let (eppcHost, eppcPort) = Self.parseEPPCTarget(target, transport: transport) {
            let client = try await EPPCClient.connect(host: eppcHost, port: eppcPort)
            do {
                let ports = try await client.listPorts()
                await client.close()
                return Self.encodePPCPorts(target: target, ports: ports)
            } catch {
                await client.close()
                throw error
            }
        }

        let tx = try resolveAppleTalkTransport(transport)
        let opened = try await openDatagramIO(transport: tx, replySocket: 0x24)
        do {
            let parsedTarget = NBPNameParser.parse(target, defaultType: "PPCToolBox")
            let dest = try await resolvePPCDestination(
                target: parsedTarget.object,
                zone: parsedTarget.zone,
                opened: opened,
                replySocket: 0x24
            )
            let ports = try await PPCClient.listPorts(on: dest, over: opened.io, localSocket: 0x24)
            await opened.io.close()
            return Self.encodePPCPorts(target: target, ports: ports)
        } catch {
            await opened.io.close()
            throw error
        }
    }

    public func ppcGetDictionary(
        target: String,
        portName: String,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value {
        let auth = Self.resolvePPCAuth(credentials)
        if let (eppcHost, eppcPort) = Self.parseEPPCTarget(target, transport: transport) {
            // Resolve exact PPCPortRec on a dedicated 'LPRT' connection because Mac OS 9.2.2
            // closes TCP 3031 immediately after 'LRSP' (`04-ppc-eppc.md` §2.3).
            let portRec = try await EPPCClient.resolvePort(named: portName, host: eppcHost, port: eppcPort)
            let client = try await EPPCClient.connect(host: eppcHost, port: eppcPort)
            do {
                try await client.startSession(targetPort: portRec, auth: auth)
                let getAETE = AppleEvent(
                    eventClass: AEConstants.classAppleScript,
                    eventID: AEConstants.eventGetAETE,
                    parameters: [AERecordField(keyword: AEConstants.keyDirectObject, value: .int32(0))]
                )
                let reply = try await client.sendAppleEvent(getAETE, expectReply: true)
                await client.close()
                var dicts: [AETEDictionary] = []
                if let direct = reply?.parameter(for: AEConstants.keyDirectObject) {
                    if case .raw(let code, let data) = direct, code == AEConstants.typeAETE {
                        if let parsed = try? AETEDecoder.decode(data) { dicts.append(parsed) }
                    } else if case .list(let items) = direct {
                        for item in items {
                            if case .raw(let code, let data) = item, code == AEConstants.typeAETE,
                               let parsed = try? AETEDecoder.decode(data) {
                                dicts.append(parsed)
                            }
                        }
                    }
                }
                return Self.encodeAETEDictionaries(target: target, portName: portName, dicts: dicts)
            } catch {
                await client.close()
                throw error
            }
        }

        let tx = try resolveAppleTalkTransport(transport)
        let opened = try await openDatagramIO(transport: tx, replySocket: 0x24)
        do {
            let parsedTarget = NBPNameParser.parse(target, defaultType: "PPCToolBox")
            let dest = try await resolvePPCDestination(
                target: parsedTarget.object,
                zone: parsedTarget.zone,
                opened: opened,
                replySocket: 0x24
            )
            let ports = (try? await PPCClient.listPorts(on: dest, over: opened.io, localSocket: 0x24)) ?? []
            let portRec = Self.matchPortRec(named: portName, from: ports)
            let conn = try await ADSPConnection.connect(
                to: dest,
                over: opened.io,
                localSocket: 0x25,
                closeIOOnTeardown: false
            )
            let session = try await PPCClient.startSession(over: conn, targetPort: portRec, auth: auth)
            let dicts = try await session.fetchDictionary()
            await session.end()
            await conn.close()
            await opened.io.close()
            return Self.encodeAETEDictionaries(target: target, portName: portName, dicts: dicts)
        } catch {
            await opened.io.close()
            throw error
        }
    }

    public func ppcSendEvent(
        target: String,
        portName: String,
        eventClass: String,
        eventID: String,
        parameters: [String: Value]?,
        waitReply: Bool,
        transport: TransportSpec?,
        credentials: CredentialRef?
    ) async throws -> Value {
        guard eventClass.utf8.count == 4, eventID.utf8.count == 4 else {
            throw AfterTalkMCPError.invalidArgument("'event_class' and 'event_id' must be 4-character codes (e.g. 'aevt'/'oapp').")
        }
        let auth = Self.resolvePPCAuth(credentials)
        var aeParams: [AERecordField] = []
        if let params = parameters {
            for (k, v) in params.sorted(by: { $0.key < $1.key }) where k.utf8.count == 4 {
                aeParams.append(AERecordField(keyword: AEFourCC(stringLiteral: k), value: Self.valueToAEDesc(v)))
            }
        }
        let event = AppleEvent(
            eventClass: AEFourCC(stringLiteral: eventClass),
            eventID: AEFourCC(stringLiteral: eventID),
            parameters: aeParams
        )

        return try await coordinator.withExclusiveAccess(for: "ppc:\(target)") {
            if let (eppcHost, eppcPort) = Self.parseEPPCTarget(target, transport: transport) {
                let portRec = try await EPPCClient.resolvePort(named: portName, host: eppcHost, port: eppcPort)
                let client = try await EPPCClient.connect(host: eppcHost, port: eppcPort)
                do {
                    try await client.startSession(targetPort: portRec, auth: auth)
                    let reply = try await client.sendAppleEvent(event, expectReply: waitReply)
                    await client.close()
                    return Self.encodeAppleEventReply(eventClass: eventClass, eventID: eventID, reply: reply)
                } catch {
                    await client.close()
                    throw error
                }
            }

            let tx = try await self.resolveAppleTalkTransport(transport)
            let opened = try await self.openDatagramIO(transport: tx, replySocket: 0x24)
            do {
                let parsedTarget = NBPNameParser.parse(target, defaultType: "PPCToolBox")
                let dest = try await self.resolvePPCDestination(
                    target: parsedTarget.object,
                    zone: parsedTarget.zone,
                    opened: opened,
                    replySocket: 0x24
                )
                let ports = (try? await PPCClient.listPorts(on: dest, over: opened.io, localSocket: 0x24)) ?? []
                let portRec = Self.matchPortRec(named: portName, from: ports)
                let conn = try await ADSPConnection.connect(
                    to: dest,
                    over: opened.io,
                    localSocket: 0x25,
                    closeIOOnTeardown: false
                )
                let session = try await PPCClient.startSession(over: conn, targetPort: portRec, auth: auth)
                let reply = try await session.sendAppleEvent(event, expectReply: waitReply)
                await session.end()
                await conn.close()
                await opened.io.close()
                return Self.encodeAppleEventReply(eventClass: eventClass, eventID: eventID, reply: reply)
            } catch {
                await opened.io.close()
                throw error
            }
        }
    }

    // MARK: - PPC & Subprocess Helpers

    private static func resolvePPCAuth(_ ref: CredentialRef?) -> PPCAuth {
        guard let ref else { return .guest }
        let r = ref.resolve()
        if r.isGuest { return .guest }
        return .registeredUser(username: r.username ?? "", password: r.password ?? "")
    }

    private static func parseEPPCTarget(_ target: String, transport: TransportSpec?) -> (host: String, port: UInt16)? {
        if target.lowercased().hasPrefix("eppc://") {
            let trimmed = String(target.dropFirst(7))
            let parts = trimmed.split(separator: ":", maxSplits: 1)
            let host = String(parts[0])
            let port = parts.count > 1 ? (UInt16(parts[1]) ?? PPCConstants.defaultEPPCPort) : PPCConstants.defaultEPPCPort
            return (host, port)
        }
        if transport?.type?.lowercased() == "tcp" {
            return (transport?.host ?? target, transport?.port ?? PPCConstants.defaultEPPCPort)
        }
        return nil
    }

    private static func encodePPCPorts(target: String, ports: [PortInfoRec]) -> Value {
        .object([
            "target": .string(target),
            "count": .int(ports.count),
            "ports": .array(ports.map { p in
                .object([
                    "name": .string(p.port.name),
                    "type": .string(p.port.kind.summary),
                    "auth_required": .bool(p.authRequired),
                ])
            }),
        ])
    }

    private static func encodeAETEDictionaries(target: String, portName: String, dicts: [AETEDictionary]) -> Value {
        let suites: [Value] = dicts.flatMap(\.suites).map { suite in
            .object([
                "name": .string(suite.name),
                "code": .string(suite.suiteID.description),
                "description": .string(suite.description),
                "events": .array(suite.events.map { ev in
                    .object([
                        "name": .string(ev.name),
                        "description": .string(ev.description),
                        "event_class": .string(ev.eventClass.description),
                        "event_id": .string(ev.eventID.description),
                        "parameters": .array(ev.parameters.map { param in
                            .object([
                                "name": .string(param.name),
                                "keyword": .string(param.keyword.description),
                                "type": .string(param.type.description),
                                "optional": .bool(param.isOptional),
                            ])
                        }),
                    ])
                }),
                "classes": .array(suite.classes.map { cls in
                    .object(["name": .string(cls.name), "code": .string(cls.classID.description)])
                }),
            ])
        }
        return .object([
            "target": .string(target),
            "port_name": .string(portName),
            "suite_count": .int(suites.count),
            "suites": .array(suites),
        ])
    }

    private static func valueToAEDesc(_ val: Value) -> PPCToolbox.AEDesc {
        switch val {
        case .string(let s): return .text(s)
        case .int(let i): return .int32(Int32(clamping: i))
        case .bool(let b): return .boolean(b)
        case .array(let arr): return .list(arr.map { valueToAEDesc($0) })
        default: return .text("\(val)")
        }
    }

    private static func encodeAppleEventReply(eventClass: String, eventID: String, reply: PPCToolbox.AppleEvent?) -> Value {
        guard let reply else {
            return .object(["event_class": .string(eventClass), "event_id": .string(eventID), "reply": .null])
        }
        let params: [String: Value] = Dictionary(uniqueKeysWithValues: reply.parameters.map {
            ($0.keyword.description, .string("\($0.value)"))
        })
        return .object([
            "event_class": .string(eventClass),
            "event_id": .string(eventID),
            "reply_class": .string(reply.eventClass.description),
            "reply_id": .string(reply.eventID.description),
            "parameters": .object(params),
        ])
    }

    private static func decodeTransportFromDict(_ value: Value?) -> TransportSpec? {
        guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(TransportSpec.self, from: data)
    }

    /// Executes a host command off Swift's cooperative thread pool so blocking `Process.waitUntilExit()`
    /// and pipe reads never starve the cooperative executor or freeze the backend actor.
    private static func runSubprocess(_ path: String, args: [String]) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: path)
                proc.arguments = args
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                do {
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    continuation.resume(returning: String(data: data, encoding: .utf8))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

/// Thread-safe error box used to capture async startup failures before `waitUntilListening()` resumes.
private final class StartErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    func set(_ error: Error) {
        lock.withLock { stored = error }
    }

    var error: Error? {
        lock.withLock { stored }
    }
}
#endif
