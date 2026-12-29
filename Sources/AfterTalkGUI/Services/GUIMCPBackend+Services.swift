// GUIMCPBackend+Services.swift
// AfterTalkGUI
//
// Live GUI-mirrored background service lifecycle (`service_list`, `service_start`,
// `service_stop`) using `MCPServiceConfigParser` so `GUIMCPBackend` shares 100% of
// config keys, defaults, and validation with `StandaloneMCPBackend` and `AfterTalkCLI`.
// Status snapshots and live actions live in `GUIMCPBackend+ServiceActions.swift`.

import Foundation
import MCP
import AfterTalkMCP
import AFPProtocol
import AFPServer
import AfterTalkClient
import AppleTalkCore
import AppleTalkRouter
import ARAPServer
import MacIPGateway
import NetBootServer
import PAPProtocol
import AirPrintBridge
import RetroProxy
import TimeServer

extension GUIMCPBackend {

    // MARK: - Canonical Service Mapping

    private static func canonicalGUIServiceID(for kind: String) -> String? {
        switch kind.lowercased() {
        case "afp_server", "file_sharing": return "gui:file_sharing"
        case "backup": return "gui:backup"
        case "print_server", "print", "lpr": return "gui:print_sharing"
        case "airprint_bridge", "airprint": return "gui:airprint_bridge"
        case "router": return "gui:router"
        case "macip": return "gui:macip"
        case "time_server": return "gui:time_server"
        case "netboot": return "gui:netboot"
        case "retro_proxy": return "gui:retro_proxy"
        case "arap": return "gui:arap"
        case "packet_monitor": return "gui:packet_monitor"
        default: return nil
        }
    }

    private static func canonicalKind(for kind: String?) -> String? {
        guard let k = kind?.lowercased(), !k.isEmpty else { return nil }
        if k == "file_sharing" { return "afp_server" }
        if k == "lpr" || k == "print" { return "print_server" }
        if k == "airprint" { return "airprint_bridge" }
        return k
    }

    // MARK: - List Services

    func listServices(kind: String?) async -> Value {
        let filterKind = Self.canonicalKind(for: kind)
        let base = await standalone.listServices(kind: filterKind)
        let guiServices = await MainActor.run { [weak appState] () -> [(id: String, kind: String, running: Bool)] in
            guard let appState else { return [] }
            let all: [(id: String, kind: String, running: Bool)] = [
                ("gui:file_sharing", "afp_server", appState.fileSharingService.isRunning),
                ("gui:backup", "backup", appState.backupService.isSchedulerRunning),
                ("gui:print_sharing", "print_server", appState.printSharingService.isRunning),
                ("gui:airprint_bridge", "airprint_bridge", appState.printSharingService.isAirPrintRunning),
                ("gui:router", "router", appState.routerService.isRunning),
                ("gui:macip", "macip", appState.macIPGatewayService.isRunning),
                ("gui:time_server", "time_server", appState.timeServerService.isRunning),
                ("gui:netboot", "netboot", appState.netBootService.isRunning),
                ("gui:retro_proxy", "retro_proxy", appState.retroProxyService.isAnyRunning),
                ("gui:arap", "arap", appState.arapService.isRunning),
                ("gui:packet_monitor", "packet_monitor", appState.packetMonitor.isCapturing),
            ]
            return all.filter { filterKind == nil || $0.kind == filterKind }
        }

        let guiValues: [Value] = guiServices.map { svc in
            .object([
                "service_id": .string(svc.id),
                "kind": .string(svc.kind),
                "managed_by": .string("gui"),
                "is_running": .bool(svc.running),
                "snapshot_uri": .string("aftertalk://services/\(svc.id)/snapshot"),
            ])
        }

        guard case .object(var dict) = base else { return base }
        var combined = dict["services"]?.arrayValue ?? []
        for svc in guiServices where svc.running {
            combined.append(.object([
                "service_id": .string(svc.id),
                "kind": .string(svc.kind),
                "managed_by": .string("gui"),
                "state": .string("running"),
                "snapshot_uri": .string("aftertalk://services/\(svc.id)/snapshot"),
            ]))
        }
        dict["count"] = .int(combined.count)
        dict["services"] = .array(combined)
        dict["gui_services"] = .array(guiValues)
        return .object(dict)
    }

    // MARK: - Start Service

    func startService(kind: String, config: [String: Value]?, serviceID: String?) async throws -> Value {
        let lowerKind = kind.lowercased()
        guard let guiID = Self.canonicalGUIServiceID(for: lowerKind),
              let appState else {
            return try await standalone.startService(kind: kind, config: config, serviceID: serviceID)
        }

        let cfg = config ?? [:]
        let hasConfig = !cfg.isEmpty

        let alreadyRunning = await MainActor.run { () -> Bool in
            switch guiID {
            case "gui:file_sharing": return appState.fileSharingService.isRunning
            case "gui:backup": return appState.backupService.isSchedulerRunning
            case "gui:print_sharing": return appState.printSharingService.isRunning
            case "gui:airprint_bridge": return appState.printSharingService.isAirPrintRunning
            case "gui:router": return appState.routerService.isRunning
            case "gui:macip": return appState.macIPGatewayService.isRunning
            case "gui:time_server": return appState.timeServerService.isRunning
            case "gui:netboot": return appState.netBootService.isRunning
            case "gui:retro_proxy":
                let wantTLS = cfg["enable_tls_bridge"]?.boolValue == true
                    || cfg["enable_tls"]?.boolValue == true
                    || cfg["tls_presets"] != nil
                    || cfg["tls_forwards"] != nil
                return appState.retroProxyService.isHTTPRunning && (!wantTLS || appState.retroProxyService.isTLSRunning)
            case "gui:arap": return appState.arapService.isRunning
            case "gui:packet_monitor": return appState.packetMonitor.isCapturing
            default: return false
            }
        }

        if alreadyRunning {
            if !hasConfig {
                let effectiveID = registerAlias(serviceID, for: guiID)
                return try await serviceStatus(serviceID: effectiveID)
            }
            // Fall back to standalone so custom MCP config does not clobber an active GUI service.
            return try await standalone.startService(kind: kind, config: config, serviceID: serviceID)
        }

        try await MainActor.run {
            switch guiID {
            case "gui:file_sharing":
                let svc = appState.fileSharingService
                var enableAT = true
                var allowEphemeral = false
                if hasConfig {
                    let parsed = try MCPServiceConfigParser.parseAFPServer(
                        cfg,
                        defaultInterface: appState.selectedInterfaceName.isEmpty ? nil : appState.selectedInterfaceName,
                        defaultEnableAppleTalk: false,
                        defaultEnableTCP: true,
                        requireVolumes: false
                    )
                    if cfg["server_name"] != nil {
                        svc.serverName = parsed.config.serverName
                    }
                    if !parsed.volumes.isEmpty {
                        svc.proxyVolumePasswords.removeAll()
                        svc.volumes = try parsed.volumes.map { volSpec in
                            if volSpec.isRemoteAFP, let proxyCfg = volSpec.remoteAFPConfig {
                                let sanitized = proxyCfg.withoutSecrets()
                                let vol = SharedVolumeConfig(
                                    name: sanitized.effectiveDisplayName,
                                    path: sanitized.formattedURL(includeCredentials: false),
                                    kind: .remoteAFP,
                                    isReadOnly: volSpec.readOnly,
                                    remoteAFPConfig: sanitized
                                )
                                if !sanitized.isGuest, let pwd = proxyCfg.password, !pwd.isEmpty {
                                    svc.proxyVolumePasswords[vol.id] = pwd
                                }
                                return vol
                            }
                            let resolvedName: String
                            if volSpec.isDiskImage && volSpec.name.isEmpty {
                                let probed = try AFPVolumeFactory.probeDiskImage(at: volSpec.localPath)
                                resolvedName = probed.volumeName
                            } else {
                                resolvedName = volSpec.name
                            }
                            return SharedVolumeConfig(
                                name: resolvedName,
                                path: volSpec.localPath,
                                kind: volSpec.kind,
                                isReadOnly: volSpec.readOnly,
                                isTimeMachineTarget: volSpec.isTimeMachineTarget,
                                quotaMegabytes: volSpec.quotaMegabytes
                            )
                        }
                        svc.selectedVolumeIndex = 0
                        if cfg["read_only"] == nil {
                            svc.readOnly = parsed.volumes.allSatisfy(\.readOnly)
                        }
                    }
                    enableAT = parsed.config.enableAppleTalk
                    svc.enableTCP = parsed.config.enableTCP
                    svc.tcpHost = parsed.config.tcpHost
                    if cfg["tcp_port"] != nil {
                        svc.tcpPort = "\(parsed.config.tcpPort)"
                        if parsed.config.tcpPort == 0 { allowEphemeral = true }
                    }
                    if (cfg["interface"] != nil || parsed.transportSpec != nil), !parsed.config.interface.isEmpty {
                        svc.selectedInterface = parsed.config.interface
                    }
                    if cfg["network"] != nil { svc.networkNumber = "\(parsed.config.network)" }
                    if cfg["local_node"] != nil { svc.localNode = "\(parsed.config.localNode)" }
                    svc.allowGuest = parsed.config.allowGuest
                    if let readOnly = cfg["read_only"]?.boolValue { svc.readOnly = readOnly }
                    svc.enableBonjour = parsed.config.enableBonjour
                    svc.enableSLP = parsed.config.enableSLP
                    svc.slpPort = parsed.config.slpPort
                    svc.machineType = parsed.config.machineType
                    svc.allowChangePassword = parsed.allowChangePassword
                    svc.minimumPasswordLength = parsed.config.minimumPasswordLength
                    svc.disallowSamePassword = parsed.config.disallowSamePassword
                    svc.loginMessage = parsed.config.loginMessage
                    if let primaryUser = parsed.primaryAuthUser {
                        svc.authUsername = primaryUser
                        svc.authPassword = parsed.primaryAuthPassword
                        svc.additionalUsers = parsed.config.users.dropFirst().map { ($0.username, $0.password) }
                    } else if cfg["auth_user"] != nil || cfg["users"] != nil || cfg["allow_guest"]?.boolValue == true {
                        svc.authUsername = ""
                        svc.authPassword = ""
                        svc.additionalUsers = []
                    }
                }
                let iface = svc.selectedInterface.isEmpty ? appState.selectedInterfaceName : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface),
                    enableAppleTalk: enableAT,
                    allowEphemeralPort: allowEphemeral
                )

            case "gui:retro_proxy":
                let svc = appState.retroProxyService
                var allowEphemeral = false
                var wantHTTP = true
                var wantTLS = false
                if hasConfig {
                    let parsed = try MCPServiceConfigParser.parseRetroProxy(cfg)
                    wantHTTP = parsed.enableHTTP
                    wantTLS = parsed.enableTLS
                    svc.httpBindHost = parsed.httpConfig.bindHost
                    svc.httpPort = "\(parsed.httpConfig.port)"
                    if parsed.httpConfig.port == 0 { allowEphemeral = true }
                    if let idx = RetroTransformMode.allCases.firstIndex(of: parsed.httpConfig.transformMode) {
                        svc.transformModeIndex = Int32(idx)
                    }
                    svc.upgradeHTTPToHTTPS = parsed.httpConfig.upgradeHTTPToHTTPS
                    svc.transcodeModernImages = parsed.httpConfig.transcodeModernImages
                    svc.maxImageWidth = parsed.httpConfig.maxImageWidth
                    svc.waybackDate = parsed.httpConfig.waybackDate
                    svc.allowInsecureUpstreamTLS = parsed.httpConfig.allowInsecureUpstreamTLS
                    svc.maxBodyBytes = parsed.httpConfig.maxBodyBytes
                    svc.connectTimeoutSeconds = parsed.httpConfig.connectTimeoutSeconds
                    svc.waybackBaseURL = parsed.httpConfig.waybackBaseURL
                    if let rules = parsed.tlsRules {
                        svc.tlsRules = rules
                    }
                }
                if wantHTTP && !svc.isHTTPRunning && !svc.isHTTPStarting {
                    svc.startHTTPProxy(allowEphemeralPort: allowEphemeral)
                }
                if wantTLS && !svc.isTLSRunning && !svc.isTLSStarting {
                    svc.startTLSBridge()
                }

            case "gui:print_sharing":
                let svc = appState.printSharingService
                var allowEphemeral = false
                if hasConfig || lowerKind == "lpr" {
                    let parsed = try MCPServiceConfigParser.parsePrintServer(cfg, kind: lowerKind)
                    if cfg["printer_name"] != nil || cfg["name"] != nil {
                        svc.printerName = parsed.serviceConfig.printerName
                    }
                    if let iface = cfg["interface"]?.stringValue, !iface.isEmpty {
                        svc.selectedInterface = iface
                    } else if let txIface = parsed.transportSpec?.interface, !txIface.isEmpty {
                        svc.selectedInterface = txIface
                    }
                    if cfg["output_dir"] != nil {
                        svc.outputDirectory = parsed.outputDirectory.path
                    }
                    svc.zone = parsed.serviceConfig.zone
                    svc.maxConcurrentJobs = parsed.serviceConfig.maxConcurrentJobs
                    svc.imageWriterGreenBar = parsed.serviceConfig.greenBarPaper
                    svc.lprBindHost = parsed.serviceConfig.lprBindHost
                    svc.idleStatus = parsed.serviceConfig.idleStatus
                    svc.busyStatus = parsed.serviceConfig.busyStatus
                    if cfg["output_mode"] != nil || cfg["cups_printer"] != nil {
                        switch parsed.outputMode {
                        case .savePDF:
                            svc.destinationKind = PrintDestinationKind.savePDF.rawValue
                        case .savePNG:
                            svc.destinationKind = PrintDestinationKind.savePNG.rawValue
                        case .savePostScript, .saveRaw:
                            svc.destinationKind = PrintDestinationKind.savePostScript.rawValue
                        case .cupsPrinter(let name):
                            svc.destinationKind = PrintDestinationKind.cupsPrinter.rawValue
                            svc.cupsPrinterName = name
                        }
                    }
                    if !parsed.enablePAP {
                        svc.enableLaserWriter = false
                        svc.enableImageWriterII = false
                        svc.enableImageWriterLQ = false
                        svc.enableDeskWriter = false
                        svc.enableStyleWriter = false
                    } else {
                        let types = Set(parsed.serviceConfig.printerTypes)
                        svc.enableLaserWriter = types.contains(.laserWriter)
                        svc.enableImageWriterII = types.contains(.imageWriterII)
                        svc.enableImageWriterLQ = types.contains(.imageWriterLQ)
                        svc.enableDeskWriter = types.contains(.deskWriter)
                        svc.enableStyleWriter = types.contains(.styleWriter)
                    }
                    svc.enableLPR = parsed.serviceConfig.enableLPR
                    svc.lprPort = "\(parsed.serviceConfig.lprPort)"
                    if parsed.serviceConfig.lprPort == 0 { allowEphemeral = true }
                }
                let iface = svc.selectedInterface.isEmpty ? appState.selectedInterfaceName : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface),
                    allowEphemeralPort: allowEphemeral
                )

            case "gui:airprint_bridge":
                let svc = appState.printSharingService
                var allowEphemeral = false
                if hasConfig {
                    let parsed = try MCPServiceConfigParser.parseAirPrintBridge(cfg, requireActivePrinters: false)
                    svc.enableAirPrintBridge = true
                    svc.airPrintBindHost = parsed.config.bindHost
                    svc.airPrintPort = "\(parsed.config.port)"
                    if parsed.config.port == 0 { allowEphemeral = true }
                    svc.airPrintEnableBonjour = parsed.config.enableBonjour
                    svc.airPrintZone = parsed.config.zone
                    if !parsed.config.printers.isEmpty {
                        svc.airPrintPrinters = parsed.config.printers
                        svc.selectedAirPrintPrinterIndex = 0
                    }
                    if let iface = cfg["interface"]?.stringValue, !iface.isEmpty {
                        svc.airPrintInterface = iface
                    } else if let txIface = parsed.transportSpec?.interface, !txIface.isEmpty {
                        svc.airPrintInterface = txIface
                    }
                }
                let iface = svc.airPrintInterface.isEmpty ? appState.selectedInterfaceName : svc.airPrintInterface
                svc.startAirPrintBridge(
                    availableInterfaces: appState.printSharingInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface),
                    allowEphemeralPort: allowEphemeral
                )

            case "gui:time_server":
                let svc = appState.timeServerService
                var allowEphemeral = false
                if hasConfig {
                    let parsed = try MCPServiceConfigParser.parseTimeServer(
                        cfg,
                        defaultEnableTimeLord: svc.enableTimeLord
                    )
                    svc.enableTimeLord = parsed.serviceConfig.enableTimeLord
                    svc.enableSNTP = parsed.serviceConfig.enableSNTP
                    if cfg["name"] != nil || cfg["server_name"] != nil {
                        svc.serverName = parsed.serviceConfig.serverName
                    }
                    svc.zone = parsed.serviceConfig.zone
                    svc.timeZoneModeIndex = (parsed.serviceConfig.timeZoneMode == .local) ? 1 : 0
                    svc.timeLordSocket = parsed.serviceConfig.socket
                    svc.sntpHost = parsed.serviceConfig.sntpHost
                    svc.sntpPortText = "\(parsed.serviceConfig.sntpPort)"
                    if parsed.serviceConfig.sntpPort == 0 { allowEphemeral = true }
                    svc.sntpStratum = parsed.serviceConfig.sntpStratum
                    if let iface = cfg["interface"]?.stringValue, !iface.isEmpty {
                        svc.selectedInterface = iface
                    } else if let txIface = parsed.transportSpec?.interface, !txIface.isEmpty {
                        svc.selectedInterface = txIface
                    }
                }
                let iface = svc.selectedInterface.isEmpty ? appState.selectedInterfaceName : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface),
                    allowEphemeralPort: allowEphemeral
                )

            case "gui:arap":
                let svc = appState.arapService
                var allowEphemeral = false
                if hasConfig {
                    let parsed = try MCPServiceConfigParser.parseARAP(cfg)
                    svc.setProtocolMode(parsed.config.protocolMode)
                    svc.enableSerial = (parsed.config.serialDevicePath != nil)
                    svc.serialDevicePath = parsed.config.serialDevicePath ?? ""
                    if let preset = ARAPBaudRatePreset.allCases.first(where: { $0.bps == parsed.config.serialBaudRate }) {
                        svc.baudRateIndex = preset.rawValue
                    }
                    svc.hardwareFlowControl = parsed.config.serialHardwareFlowControl
                    svc.physicalModemAnswer = (parsed.config.modemMode == .physicalModemAnswer)
                    svc.modemModeOverride = parsed.config.modemMode
                    svc.physicalModemInit = parsed.config.physicalModemInit
                    svc.tcpBindHost = parsed.config.tcpBindHost
                    svc.enableTCP = (parsed.config.tcpPort != nil)
                    if let port = parsed.config.tcpPort {
                        svc.tcpPortText = "\(port)"
                        if port == 0 { allowEphemeral = true }
                    }
                    svc.serverName = parsed.config.serverName
                    svc.banner = parsed.config.banner
                    svc.networkText = "\(parsed.config.network)"
                    svc.zoneName = parsed.config.zone
                    svc.pppSubnetCIDR = parsed.config.pppSubnet.description
                    svc.pppGatewayIP = parsed.config.pppGatewayIP.description
                    svc.pppPoolStart = parsed.config.pppPoolRange.lowerBound.description
                    svc.pppPoolEnd = parsed.config.pppPoolRange.upperBound.description
                    svc.pppPrimaryDNS = parsed.config.pppPrimaryDNS.description
                    svc.pppSecondaryDNS = parsed.config.pppSecondaryDNS?.description ?? ""
                    svc.pppAuthMode = parsed.config.pppAuthMode
                    svc.pppMRU = parsed.config.pppMRU
                    svc.pppEnableICMPProxy = parsed.config.pppEnableICMPProxy
                    svc.allowGuest = parsed.config.authPolicy.allowGuest
                    svc.registeredUsername = parsed.primaryAuthUser ?? ""
                    svc.registeredPassword = parsed.primaryAuthPassword
                    svc.additionalUsers = Array(parsed.config.authPolicy.users.dropFirst())
                    svc.maxConnectTimeSeconds = parsed.config.maxConnectTimeSeconds
                }
                svc.start(attachedRouter: appState.routerService.activeRouter, allowEphemeralPort: allowEphemeral)

            case "gui:netboot":
                let svc = appState.netBootService
                var allowEphemeral = false
                if hasConfig {
                    let parsed = try MCPServiceConfigParser.parseNetBoot(cfg)
                    svc.enablePowerPCNetBoot = parsed.enablePowerPCNetBoot
                    svc.imagesDirectory = parsed.imagesDirectory.path
                    svc.clientsDirectory = parsed.clientsDirectory?.path ?? ""
                    svc.serverIPText = parsed.serverIP.description
                    svc.bindHost = parsed.bindHost
                    svc.serverName = parsed.serverName
                    svc.tftpPortText = "\(parsed.tftpPort)"
                    svc.bsdpPortText = "\(parsed.bsdpPort)"
                    svc.startAFPServer = parsed.startAFPServer
                    svc.afpPortText = "\(parsed.afpPort)"
                    if parsed.tftpPort == 0 || parsed.bsdpPort == 0 || (parsed.startAFPServer && parsed.afpPort == 0) {
                        allowEphemeral = true
                    }
                    svc.sharedVolumeName = parsed.sharedVolumeName
                    svc.shadowVolumeName = parsed.shadowVolumeName
                    svc.afpUsername = parsed.afpUsername
                    svc.afpPassword = parsed.afpPassword
                    svc.defaultShadowSizeBytes = parsed.defaultShadowSizeBytes
                    svc.enableNetBoot1 = parsed.netBoot1.isEnabled
                    svc.netBoot1RangeText = parsed.netBoot1.ipRange.map { "\($0.start)-\($0.end)" } ?? ""
                    svc.netBoot1MaskText = parsed.netBoot1.subnetMask.description
                    svc.netBoot1ReservationsText = parsed.netBoot1.reservations
                        .map { "\($0.key.description)=\($0.value.description)" }
                        .sorted()
                        .joined(separator: ", ")
                    svc.netBoot1RouterText = parsed.netBoot1.router?.description ?? ""
                    svc.netBoot1DNSText = parsed.netBoot1.dnsServer?.description ?? ""
                    svc.netBoot1LeaseSeconds = parsed.netBoot1.leaseTimeSeconds

                    svc.enableApple2 = parsed.apple2.isEnabled
                    if let a2BootDir = parsed.apple2.bootDirectory {
                        svc.apple2BootDirectory = a2BootDir.path
                    }
                    if !parsed.apple2.appleTalkInterface.isEmpty {
                        svc.apple2Interface = parsed.apple2.appleTalkInterface
                    }
                    svc.apple2Zone = parsed.apple2.zone
                    if let sock = parsed.apple2.socket {
                        svc.apple2SocketText = "\(sock)"
                    }
                    svc.apple2ProDOS16BootBlocksPath = parsed.apple2.proDOS16BootBlocksPath?.path ?? ""
                    svc.apple2IIeBootBlocksPath = parsed.apple2.appleIIeBootBlocksPath?.path ?? ""
                    svc.apple2ProDOS16ImagePath = parsed.apple2.proDOS16ImagePath?.path ?? ""
                    svc.apple2EnableAFP = parsed.apple2.enableAppleTalkAFP
                    svc.apple2AFPVolumeDirectory = parsed.apple2.afpVolumeDirectory?.path ?? ""
                    svc.apple2AFPVolumeName = parsed.apple2.afpVolumeName
                    svc.apple2AFPAllowGuest = parsed.apple2.afpAllowGuest
                }
                let a2Iface = svc.apple2Interface.isEmpty ? appState.selectedInterfaceName : svc.apple2Interface
                svc.start(
                    availableInterfaces: appState.printSharingInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: a2Iface),
                    allowEphemeralPort: allowEphemeral
                )

            case "gui:router":
                let svc = appState.routerService
                if hasConfig {
                    let routerConfig = try MCPServiceConfigParser.parseRouter(cfg)
                    svc.ports = routerConfig.ports.map { parsed in
                        RouterPortDraft(
                            kind: parsed.kind,
                            interface: parsed.interface,
                            seedMode: parsed.seedMode,
                            rangeStart: parsed.networkRange.map { "\($0.start)" } ?? "",
                            rangeEnd: parsed.networkRange.map { "\($0.end)" } ?? "",
                            zones: parsed.zones.joined(separator: ", "),
                            localPort: "\(parsed.localPort)"
                        )
                    }
                    svc.selectedPortIndex = svc.ports.isEmpty ? -1 : 0
                } else {
                    svc.ensureDefaultPorts(defaultInterface: appState.selectedInterfaceName)
                }
                svc.start()

            case "gui:macip":
                let svc = appState.macIPGatewayService
                if hasConfig {
                    let parsed = try MCPServiceConfigParser.parseMacIP(cfg)
                    svc.gatewayName = parsed.config.gatewayName
                    svc.zone = parsed.config.zone
                    svc.subnetCIDR = parsed.config.subnet.description
                    svc.dnsServer = parsed.config.dnsServer.description
                    svc.socket = parsed.config.socket
                    svc.mtu = parsed.config.mtu
                    svc.leaseDuration = parsed.config.leaseDuration
                    svc.enableICMPProxy = parsed.config.enableICMPProxy
                    svc.gatewayIPOverride = cfg["gateway_ip"]?.stringValue ?? ""
                    svc.poolStart = cfg["pool_start"]?.stringValue ?? ""
                    svc.poolEnd = cfg["pool_end"]?.stringValue ?? ""
                    svc.secondaryDNSServer = parsed.config.secondaryDNSServer?.description ?? ""
                    if let iface = cfg["interface"]?.stringValue, !iface.isEmpty {
                        svc.selectedInterface = iface
                    } else if let txIface = parsed.transportSpec?.interface, !txIface.isEmpty {
                        svc.selectedInterface = txIface
                    }
                }
                let iface = svc.selectedInterface.isEmpty ? appState.selectedInterfaceName : svc.selectedInterface
                svc.start(
                    availableInterfaces: appState.availableInterfaces,
                    useXPC: appState.shouldUseHelper(forInterface: iface)
                )

            case "gui:packet_monitor":
                let iface = cfg["interface"]?.stringValue
                    ?? cfg["transport"]?.objectValue?["interface"]?.stringValue
                    ?? (appState.selectedInterfaceName.isEmpty ? appState.availableInterfaces.first : appState.selectedInterfaceName)
                    ?? NetworkInterfaces.defaultEthernetInterface()
                if let protos = cfg["protocols"]?.arrayValue?.compactMap(\.stringValue) {
                    Self.applyPacketMonitorFilters(protos, to: appState.packetMonitor)
                }
                let useXPC = appState.shouldUseHelper(forInterface: iface)
                appState.packetMonitor.start(transport: .etherTalk(interface: iface, useXPC: useXPC))

            case "gui:backup":
                appState.backupService.startScheduler()

            default:
                break
            }
        }

        // Wait briefly for asynchronous service startup to complete or surface an error
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            let state = await MainActor.run { () -> (starting: Bool, running: Bool, error: String) in
                switch guiID {
                case "gui:file_sharing":
                    let s = appState.fileSharingService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:retro_proxy":
                    let s = appState.retroProxyService
                    let err = !s.httpErrorMessage.isEmpty ? s.httpErrorMessage : s.tlsErrorMessage
                    return (s.isHTTPStarting || s.isTLSStarting, s.isAnyRunning, err)
                case "gui:print_sharing":
                    let s = appState.printSharingService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:airprint_bridge":
                    let s = appState.printSharingService
                    return (s.isAirPrintStarting, s.isAirPrintRunning, s.airPrintErrorMessage)
                case "gui:time_server":
                    let s = appState.timeServerService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:arap":
                    let s = appState.arapService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:netboot":
                    let s = appState.netBootService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:router":
                    let s = appState.routerService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:macip":
                    let s = appState.macIPGatewayService
                    return (s.isStarting, s.isRunning, s.errorMessage)
                case "gui:packet_monitor":
                    let s = appState.packetMonitor
                    return (false, s.isCapturing, s.errorMessage)
                case "gui:backup":
                    let s = appState.backupService
                    return (false, s.isSchedulerRunning, s.errorMessage)
                default:
                    return (false, false, "")
                }
            }
            if !state.starting {
                if !state.running && !state.error.isEmpty {
                    throw AfterTalkMCPError.operationFailed(state.error)
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let effectiveID = registerAlias(serviceID, for: guiID)
        await eventBus.notifyResourceUpdated(
            "aftertalk://services",
            "aftertalk://services/\(effectiveID)/snapshot",
            "aftertalk://gui/state/services"
        )
        return try await serviceStatus(serviceID: effectiveID)
    }

    // MARK: - Stop Service

    func stopService(serviceID: String, graceSeconds: Int?, message: String?) async throws -> Value {
        if let guiID = resolveGUIServiceID(serviceID), let appState {
            let handled: Bool
            switch guiID {
            case "gui:file_sharing":
                await appState.fileSharingService.stopAndWait(graceSeconds: graceSeconds, message: message)
                handled = true
            case "gui:retro_proxy":
                await appState.retroProxyService.stopAllAndWait()
                handled = true
            default:
                handled = await MainActor.run { () -> Bool in
                    switch guiID {
                    case "gui:print_sharing": appState.printSharingService.stop(); return true
                    case "gui:airprint_bridge": appState.printSharingService.stopAirPrintBridge(); return true
                    case "gui:router": appState.routerService.stop(); return true
                    case "gui:macip": appState.macIPGatewayService.stop(); return true
                    case "gui:time_server": appState.timeServerService.stop(); return true
                    case "gui:netboot": appState.netBootService.stop(); return true
                    case "gui:arap": appState.arapService.stop(); return true
                    case "gui:packet_monitor": appState.packetMonitor.stop(); return true
                    case "gui:backup": appState.backupService.stopScheduler(); return true
                    default: return false
                    }
                }
            }
            if handled {
                clearAliases(for: guiID)
                await eventBus.notifyResourceUpdated("aftertalk://services", "aftertalk://gui/state/services")
                return .object([
                    "service_id": .string(serviceID),
                    "gui_service_id": .string(guiID),
                    "managed_by": .string("gui"),
                    "stopped": .bool(true),
                ])
            }
        }
        return try await standalone.stopService(serviceID: serviceID, graceSeconds: graceSeconds, message: message)
    }
}
