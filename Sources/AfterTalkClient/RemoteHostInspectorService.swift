// RemoteHostInspectorService.swift
// AfterTalkClient
//
// Shared progressive multi-protocol Remote Computer & Printer Get Info probe
// engine used across GUI (Network Map & Chooser Cmd+I), CLI (`aft talk info`),
// and MCP (`talk_probe`).
//
// Authoritative specifications:
// - *Inside AppleTalk, Second Edition* (1990): Ch. 2 (AARP), Ch. 7 (NBP),
//   Ch. 8 (AEP Echo), Ch. 10 (PAP SendStatus), Ch. 11 (ASP SPGetStatus),
//   Ch. 13 (AFP FPGetSrvrInfo).
// - `docs/reverse-engineering/01-ana-ard.md`: ANA/ARD `0x14`->`0x01` (222/226 B),
//   `0x23 sub=9` (542 B display info), `0x16` system report.
// - `docs/reverse-engineering/04-ppc-eppc.md`: PPC Toolbox `IPCListPorts`
//   (`'LPRT'`/`'LRSP'`) and Classic Finder Apple Events (`'core'/'getd'`).
// - `docs/reverse-engineering/05-printers.md`: PAP status (PostScript, DeskWriter,
//   ImageWriter II/LQ 2-byte bitmask; GrayShare ADSP exclusion).
// - `docs/reverse-engineering/06-afp-appleshare.md`: `FPGetSrvrInfo` / `DSIGetStatus`.
// - `docs/reverse-engineering/11-timbuktu.md`: Timbuktu Pro `0x0023`/`0x0020` `GetHostInfo`.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
public import AppleTalkCore
import AFPProtocol
import AppleNetworkAssistant
import TimbuktuProtocol
import PAPProtocol
public import PPCToolbox
import Utilities

// MARK: - Probe Target & Credentials

/// Input specification describing a remote Classic Mac, file server, or printer to probe.
public struct RemoteHostProbeTarget: Sendable, Equatable {
    public var id: String
    public var title: String
    public var zone: String
    public var fabricLabel: String
    public var interfaceName: String?
    public var appleTalkNetwork: UInt16?
    public var appleTalkNode: UInt8?
    public var tcpHost: String?
    public var tcpPort: UInt16?
    public var macIPAddress: String?
    public var hopCount: Int?
    public var peerLatencyMs: Int?
    public var isRelayed: Bool
    public var isDedicatedPrinter: Bool

    /// Known NBP entities (if already discovered by Chooser / Network Map / InterPoll).
    public var knownNBPEntities: [RemoteHostNBPEntity]

    /// Explicit protocol socket hints when known ahead of NBP lookup.
    public var afpSocket: UInt8?
    public var anaSocket: UInt8?
    public var anaUDPPort: UInt16?
    public var timbuktuSocket: UInt8?
    public var timbuktuUDPPort: UInt16?
    public var ppcSocket: UInt8?
    public var eppcPort: UInt16?
    public var papSocket: UInt8?
    public var papNBPType: String?

    /// Seed hints already cached by the UI before live probes complete.
    public var seedMachineType: String?
    public var seedOSVersion: String?
    public var seedAFPVersions: [String]
    public var seedSupportedUAMs: [String]
    public var seedANAInfo: RemoteHostANAStatusInfo?

    public init(
        id: String,
        title: String,
        zone: String = "*",
        fabricLabel: String = "EtherTalk",
        interfaceName: String? = nil,
        appleTalkNetwork: UInt16? = nil,
        appleTalkNode: UInt8? = nil,
        tcpHost: String? = nil,
        tcpPort: UInt16? = nil,
        macIPAddress: String? = nil,
        hopCount: Int? = nil,
        peerLatencyMs: Int? = nil,
        isRelayed: Bool = false,
        isDedicatedPrinter: Bool = false,
        knownNBPEntities: [RemoteHostNBPEntity] = [],
        afpSocket: UInt8? = nil,
        anaSocket: UInt8? = nil,
        anaUDPPort: UInt16? = nil,
        timbuktuSocket: UInt8? = nil,
        timbuktuUDPPort: UInt16? = nil,
        ppcSocket: UInt8? = nil,
        eppcPort: UInt16? = nil,
        papSocket: UInt8? = nil,
        papNBPType: String? = nil,
        seedMachineType: String? = nil,
        seedOSVersion: String? = nil,
        seedAFPVersions: [String] = [],
        seedSupportedUAMs: [String] = [],
        seedANAInfo: RemoteHostANAStatusInfo? = nil
    ) {
        self.id = id
        self.title = title
        self.zone = zone
        self.fabricLabel = fabricLabel
        self.interfaceName = interfaceName
        self.appleTalkNetwork = appleTalkNetwork
        self.appleTalkNode = appleTalkNode
        self.tcpHost = tcpHost
        self.tcpPort = tcpPort
        self.macIPAddress = macIPAddress
        self.hopCount = hopCount
        self.peerLatencyMs = peerLatencyMs
        self.isRelayed = isRelayed
        self.isDedicatedPrinter = isDedicatedPrinter
        self.knownNBPEntities = knownNBPEntities
        self.afpSocket = afpSocket
        self.anaSocket = anaSocket
        self.anaUDPPort = anaUDPPort
        self.timbuktuSocket = timbuktuSocket
        self.timbuktuUDPPort = timbuktuUDPPort
        self.ppcSocket = ppcSocket
        self.eppcPort = eppcPort
        self.papSocket = papSocket
        self.papNBPType = papNBPType
        self.seedMachineType = seedMachineType
        self.seedOSVersion = seedOSVersion
        self.seedAFPVersions = seedAFPVersions
        self.seedSupportedUAMs = seedSupportedUAMs
        self.seedANAInfo = seedANAInfo
    }

    /// Creates an initial instant `RemoteHostInfo` snapshot from known seed metadata
    /// so the UI can render immediately before async probes return.
    public func initialInfo() -> RemoteHostInfo {
        RemoteHostInfo(
            id: id,
            title: title,
            zone: zone,
            fabricLabel: fabricLabel,
            interfaceName: interfaceName,
            appleTalkNetwork: appleTalkNetwork,
            appleTalkNode: appleTalkNode,
            tcpHost: tcpHost,
            tcpPort: tcpPort,
            macAddress: seedANAInfo?.macAddress,
            macIPAddress: macIPAddress,
            hopCount: hopCount,
            peerLatencyMs: peerLatencyMs,
            isRelayed: isRelayed,
            isDedicatedPrinter: isDedicatedPrinter,
            seedMachineType: seedMachineType,
            seedOSVersion: seedOSVersion,
            seedAFPVersions: seedAFPVersions,
            seedSupportedUAMs: seedSupportedUAMs,
            nbpEntities: knownNBPEntities,
            ana: seedANAInfo,
            stage: .idle
        )
    }
}

/// Optional credentials for authenticated deep system info probes (ANA `0x16` / `0x01` + `0x23`
/// and Classic Mac OS Program Linking `Finder` Apple Event queries).
public struct RemoteHostDeepProbeCredentials: Sendable, Equatable {
    /// Username for ARD 1.x / OS X ANA or Program Linking registered user login.
    public var username: String
    /// Password for Program Linking (or shared password when `anaPassword` is nil).
    public var password: String
    /// Optional separate ANA / ARD password (defaults to `password` if nil, or Classic default if empty).
    public var anaPassword: String?
    /// Whether to attempt unauthenticated Guest Program Linking over AppleTalk ADSP
    /// before/without registered user credentials (`docs/reverse-engineering/04-ppc-eppc.md` §2.4).
    public var tryGuestPPC: Bool

    public init(
        username: String = "",
        password: String = "",
        anaPassword: String? = nil,
        tryGuestPPC: Bool = true
    ) {
        self.username = username
        self.password = password
        self.anaPassword = anaPassword
        self.tryGuestPPC = tryGuestPPC
    }

    /// Effective ANA password (explicit `anaPassword` -> `password` -> Classic default).
    public var effectiveANAPassword: String {
        if let explicit = anaPassword, !explicit.isEmpty { return explicit }
        if !password.isEmpty { return password }
        return ANAConstants.defaultClassicPassword
    }

    /// User name for the ANA sign-in over UDP, or `""` when no password was given.
    ///
    /// With a user name, `ANAClient` refuses the weak classic `Hash32` sign-in
    /// (`docs/reverse-engineering/01-ana-ard.md`) to protect the password, and classic Macs offer
    /// nothing else. The public default password needs no such protection.
    var effectiveANAUsername: String {
        password.isEmpty && (anaPassword ?? "").isEmpty ? "" : username
    }

    /// Effective Program Linking ``PPCAuth`` mode.
    public var ppcAuth: PPCAuth {
        let user = username.trimmingASCIIWhitespace()
        if !user.isEmpty {
            return .registeredUser(username: user, password: password)
        }
        return .guest
    }
}

/// Subset of protocol checks selectable by CLI/MCP callers (defaults to all passive checks).
public struct RemoteHostProbeOptions: Sendable, Equatable {
    public var probeNBP: Bool
    public var probeAARP: Bool
    public var probePing: Bool
    public var probeAFP: Bool
    public var probeANA: Bool
    public var probeTimbuktu: Bool
    public var probePPC: Bool
    public var probePAP: Bool
    public var pingCount: Int
    public var pingPayloadSize: Int
    public var perProbeTimeout: Duration

    public init(
        probeNBP: Bool = true,
        probeAARP: Bool = true,
        probePing: Bool = true,
        probeAFP: Bool = true,
        probeANA: Bool = true,
        probeTimbuktu: Bool = true,
        probePPC: Bool = true,
        probePAP: Bool = true,
        pingCount: Int = 3,
        pingPayloadSize: Int = 32,
        perProbeTimeout: Duration = .milliseconds(2200)
    ) {
        self.probeNBP = probeNBP
        self.probeAARP = probeAARP
        self.probePing = probePing
        self.probeAFP = probeAFP
        self.probeANA = probeANA
        self.probeTimbuktu = probeTimbuktu
        self.probePPC = probePPC
        self.probePAP = probePAP
        self.pingCount = pingCount
        self.pingPayloadSize = pingPayloadSize
        self.perProbeTimeout = perProbeTimeout
    }
}

/// Caller-supplied AppleTalk datagram I/O factory decoupling `RemoteHostInspectorService`
/// from platform-specific socket opening (native EtherTalk/BPF, macOS XPC Helper, LToUDP,
/// TashTalk, AURP, or browser WASI `WASIVirtualEnvironment`).
public typealias RemoteHostDatagramIOFactory = @Sendable (UInt8) throws -> (any AppleTalkDatagramIO)?

// MARK: - Progressive Multi-Protocol Host Probe Engine

/// Unified concurrent progressive prober for Classic Mac workstations, AFP servers, and
/// AppleTalk printers.
///
/// Orchestrates zero-auth passive enrichment (NBP node enumeration, AARP MAC + OUI vendor,
/// AEP Echo ping, AFP `FPGetSrvrInfo`/`DSIGetStatus`, ANA `0x14`->`0x01` + `0x23 sub=9`,
/// Timbuktu `GetHostInfo`, PPC `IPCListPorts`, and PAP `SendStatus`) as well as on-demand
/// authenticated deep system info (ANA `0x16` inventory and Classic Finder Apple Events).
public enum RemoteHostInspectorService {
    /// Runs concurrent zero-auth passive probes against `target`, invoking `onProgress` on every
    /// incremental protocol update so the UI populates smoothly without waiting for slow timeouts.
    public static func probePassive(
        target: RemoteHostProbeTarget,
        options: RemoteHostProbeOptions = RemoteHostProbeOptions(),
        ioFactory: RemoteHostDatagramIOFactory? = nil,
        onProgress: (@Sendable (RemoteHostInfo) -> Void)? = nil
    ) async -> RemoteHostInfo {
        var info = target.initialInfo()
        info.stage = .probingPassive
        onProgress?(info)

        let iface = target.interfaceName ?? ""
        let canOpenAppleTalk = (ioFactory != nil) && !iface.isEmpty

        // Step 1: Fast NBP node entity lookup (when AppleTalk is available) so we learn exact
        // sockets for AFPServer, MLS 2.0, Timbuktu Host, PPCToolBox, and PAP printers on this node.
        var discoveredEntities = target.knownNBPEntities
        var resolvedNet = target.appleTalkNetwork
        var resolvedNode = target.appleTalkNode

        if options.probeNBP, canOpenAppleTalk, let ioFactory {
            info.sourceStatus["nbp"] = .probing
            if let entities = await probeNBPEntities(
                target: target,
                interface: iface,
                timeout: min(options.perProbeTimeout, .milliseconds(1600)),
                ioFactory: ioFactory
            ), !entities.isEmpty {
                // Merge newly discovered entities with known entities, deduplicating by (type, socket).
                var merged = discoveredEntities
                for ent in entities {
                    let exists = merged.contains {
                        $0.type.lowercased() == ent.type.lowercased()
                            && $0.network == ent.network
                            && $0.node == ent.node
                            && $0.socket == ent.socket
                    }
                    if !exists { merged.append(ent) }
                }
                discoveredEntities = merged
                info.nbpEntities = merged
                if resolvedNet == nil, let first = merged.first {
                    resolvedNet = first.network
                    resolvedNode = first.node
                    info.appleTalkNetwork = first.network
                    info.appleTalkNode = first.node
                }
                info.sourceStatus["nbp"] = .succeeded
                onProgress?(info)
            } else {
                info.sourceStatus["nbp"] = discoveredEntities.isEmpty ? .unavailable : .succeeded
            }
        }

        // Resolve per-protocol AppleTalk sockets from explicit hints + discovered NBP entities.
        // Step 2: Fan out all independent zero-auth probes concurrently via structured TaskGroup.
        let probes = PassiveProbes(
            target: target,
            options: options,
            iface: iface,
            canOpenAppleTalk: canOpenAppleTalk,
            ioFactory: ioFactory,
            targetNet: resolvedNet,
            targetNode: resolvedNode,
            resolvedSockets: resolveProtocolSockets(target: target, entities: discoveredEntities)
        )
        await withTaskGroup(of: ProbeUpdate?.self) { group in
            probes.addAARP(to: &group)

            probes.addPing(to: &group)

            probes.addAppleShare(to: &group)

            probes.addNetworkAssistant(to: &group)

            probes.addTimbuktu(to: &group)

            probes.addProgramLinking(to: &group)

            probes.addPAPStatus(to: &group)

            // Collect updates incrementally as each protocol replies.
            for await update in group {
                guard let update else { continue }
                update.apply(to: &info)
                onProgress?(info)
            }
        }

        info.stage = .passiveComplete
        onProgress?(info)
        return info
    }

    /// The answer of one probe.
    private enum ProbeUpdate: Sendable {
        case aarp(mac: String?, outcome: RemoteHostProbeOutcome)
        case ping(RemoteHostPingInfo?, outcome: RemoteHostProbeOutcome)
        case afp(AFPServerProbeResult?, outcome: RemoteHostProbeOutcome)
        case ana(RemoteHostANAStatusInfo?, outcome: RemoteHostProbeOutcome)
        case timbuktu(RemoteHostTimbuktuInfo?, outcome: RemoteHostProbeOutcome)
        case ppc([RemoteHostPPCPort]?, outcome: RemoteHostProbeOutcome)
        case pap(RemoteHostPAPInfo?, outcome: RemoteHostProbeOutcome)

        /// Adds the answer to what is known about the host.
        func apply(to info: inout RemoteHostInfo) {
            switch self {
            case .aarp(let mac, let outcome):
                info.sourceStatus["aarp"] = outcome
                if let mac, !mac.isEmpty {
                    info.macAddress = mac
                    info.macVendor = OUIVendorLookup.vendor(forMAC: mac)
                }
            case .ping(let ping, let outcome):
                info.sourceStatus["ping"] = outcome
                if let ping { info.ping = ping }
            case .afp(let afp, let outcome):
                info.sourceStatus["afp"] = outcome
                if let afp { info.afp = afp }
            case .ana(let ana, let outcome):
                info.sourceStatus["ana"] = outcome
                if let ana {
                    info.ana = ana
                    if info.macAddress == nil, let mac = ana.macAddress, !mac.isEmpty {
                        info.macAddress = mac
                        info.macVendor = OUIVendorLookup.vendor(forMAC: mac)
                    }
                }
            case .timbuktu(let tb, let outcome):
                info.sourceStatus["timbuktu"] = outcome
                if let tb { info.timbuktu = tb }
            case .ppc(let ports, let outcome):
                info.sourceStatus["ppc"] = outcome
                if let ports { info.ppcPorts = ports }
            case .pap(let pap, let outcome):
                info.sourceStatus["pap"] = outcome
                if let pap { info.pap = pap }
            }
        }
    }

    /// The checks that need no password. Each `add` function starts its probe if the host has an address
    /// for it, and leaves the group alone if not.
    private struct PassiveProbes: Sendable {
        let target: RemoteHostProbeTarget
        let options: RemoteHostProbeOptions
        let iface: String
        let canOpenAppleTalk: Bool
        let ioFactory: RemoteHostDatagramIOFactory?
        let targetNet: UInt16?
        let targetNode: UInt8?
        let resolvedSockets: ResolvedProtocolSockets

        /// The Ethernet address, by AARP on the local EtherTalk network.
        func addAARP(to group: inout TaskGroup<ProbeUpdate?>) {
            if options.probeAARP, canOpenAppleTalk, let ioFactory,
               let net = targetNet, let nd = targetNode {
                group.addTask {
                    let mac = await probeAARPMAC(
                        network: net,
                        node: nd,
                        interface: iface,
                        timeout: options.perProbeTimeout,
                        ioFactory: ioFactory
                    )
                    if let mac {
                        return .aarp(mac: mac, outcome: .succeeded)
                    }
                    return .aarp(mac: nil, outcome: .unavailable)
                }
            }
        }

        /// An AEP echo (DDP type 4, socket 4), which every AppleTalk Mac answers.
        func addPing(to group: inout TaskGroup<ProbeUpdate?>) {
            if options.probePing, canOpenAppleTalk, let ioFactory,
               let net = targetNet, let nd = targetNode {
                group.addTask {
                    let ping = await probeAEPPing(
                        network: net,
                        node: nd,
                        interface: iface,
                        count: options.pingCount,
                        payloadSize: options.pingPayloadSize,
                        timeout: options.perProbeTimeout,
                        ioFactory: ioFactory
                    )
                    if let ping {
                        return .ping(ping, outcome: ping.isReachable ? .succeeded : .failed("No AEP Echo reply"))
                    }
                    return .ping(nil, outcome: .unavailable)
                }
            }
        }

        /// AFP server information, over TCP (DSIGetStatus) or else AppleTalk (ASP).
        func addAppleShare(to group: inout TaskGroup<ProbeUpdate?>) {
            if options.probeAFP {
                let tcpHost = target.tcpHost
                let tcpPort = target.tcpPort ?? 548
                let afpSock = resolvedSockets.afpSocket
                let shouldProbeTCP = (tcpHost?.isEmpty == false)
                let shouldProbeAT = canOpenAppleTalk && targetNet != nil && targetNode != nil && afpSock != nil
                if shouldProbeTCP || shouldProbeAT {
                    group.addTask {
                        #if !os(WASI)
                        if shouldProbeTCP, let host = tcpHost {
                            if let res = try? await AFPServerProber.probeTCP(
                                host: host,
                                port: tcpPort,
                                timeout: options.perProbeTimeout
                            ) {
                                return .afp(res, outcome: .succeeded)
                            }
                        }
                        #endif
                        if shouldProbeAT, let ioFactory, let net = targetNet, let nd = targetNode, let sock = afpSock {
                            let sls = AppleTalkAddress(network: net, node: nd, socket: sock)
                            if let res = try? await AFPServerProber.probeAppleTalk(
                                interface: iface,
                                serverSLS: sls,
                                sourceSocket: 0xE6,
                                timeout: options.perProbeTimeout,
                                ioFactory: {
                                    guard let io = try ioFactory(0xE6) else {
                                        throw AFPError.protocolError("AppleTalk datagram I/O unavailable")
                                    }
                                    return io
                                }
                            ) {
                                return .afp(res, outcome: .succeeded)
                            }
                        }
                        return .afp(nil, outcome: .unavailable)
                    }
                }
            }
        }

        /// The status beacon (0x14, answered by 0x01) and display query (0x23 sub 9) of Network Assistant and Remote Desktop.
        func addNetworkAssistant(to group: inout TaskGroup<ProbeUpdate?>) {
            if options.probeANA {
                let anaSock = resolvedSockets.anaSocket
                let anaUDP = target.anaUDPPort
                let hasUDP = (target.tcpHost?.isEmpty == false) && anaUDP != nil
                let hasDDP = canOpenAppleTalk && targetNet != nil && targetNode != nil && anaSock != nil
                if hasUDP || hasDDP {
                    group.addTask {
                        let result = await probeANAPassive(
                            interface: iface,
                            network: targetNet,
                            node: targetNode,
                            anaSocket: anaSock,
                            udpHost: hasUDP ? target.tcpHost : nil,
                            udpPort: anaUDP ?? ANAConstants.udpPort,
                            timeout: options.perProbeTimeout,
                            ioFactory: ioFactory
                        )
                        if let result {
                            return .ana(result, outcome: .succeeded)
                        }
                        return .ana(nil, outcome: .unavailable)
                    }
                }
            }
        }

        /// Timbuktu Pro GetHostInfo (0x0023 / 0x0020), which needs no password.
        func addTimbuktu(to group: inout TaskGroup<ProbeUpdate?>) {
            if options.probeTimbuktu {
                let tbSock = resolvedSockets.timbuktuSocket
                let tbUDP = target.timbuktuUDPPort
                let hasUDP = (target.tcpHost?.isEmpty == false) && tbUDP != nil
                let hasAT = canOpenAppleTalk && targetNet != nil && targetNode != nil && tbSock != nil
                if hasUDP || hasAT {
                    group.addTask {
                        let result = await probeTimbuktuHostInfo(
                            interface: iface,
                            network: targetNet,
                            node: targetNode,
                            socket: tbSock,
                            udpHost: hasUDP ? target.tcpHost : nil,
                            udpPort: tbUDP ?? TimbuktuConstants.defaultUDPPort,
                            timeout: options.perProbeTimeout,
                            ioFactory: ioFactory
                        )
                        if let result {
                            return .timbuktu(result, outcome: .succeeded)
                        }
                        return .timbuktu(nil, outcome: .unavailable)
                    }
                }
            }
        }

        /// Program Linking's list of ports: IPCListPorts (`LPRT`, answered by `LRSP`).
        func addProgramLinking(to group: inout TaskGroup<ProbeUpdate?>) {
            if options.probePPC {
                let ppcSock = resolvedSockets.ppcSocket
                let eppcPort = target.eppcPort
                let hasEPPC = (target.tcpHost?.isEmpty == false) && eppcPort != nil
                let hasAT = canOpenAppleTalk && targetNet != nil && targetNode != nil && ppcSock != nil
                if hasEPPC || hasAT {
                    group.addTask {
                        let ports = await probePPCPorts(
                            interface: iface,
                            network: targetNet,
                            node: targetNode,
                            socket: ppcSock,
                            tcpHost: hasEPPC ? target.tcpHost : nil,
                            eppcPort: eppcPort ?? PPCConstants.defaultEPPCPort,
                            timeout: options.perProbeTimeout,
                            ioFactory: ioFactory
                        )
                        if let ports {
                            return .ppc(ports, outcome: .succeeded)
                        }
                        return .ppc(nil, outcome: .unavailable)
                    }
                }
            }
        }

        /// PAP printer status, by a SendStatus without a connection. GrayShare printers speak ADSP and are skipped.
        func addPAPStatus(to group: inout TaskGroup<ProbeUpdate?>) {
            if options.probePAP, canOpenAppleTalk, let ioFactory,
               let net = targetNet, let nd = targetNode,
               let papSock = resolvedSockets.papSocket,
               let papType = resolvedSockets.papNBPType,
               isPAPStatusSupported(nbpType: papType) {
                group.addTask {
                    let pap = await probePAPStatus(
                        interface: iface,
                        address: AppleTalkAddress(network: net, node: nd, socket: papSock),
                        nbpType: papType,
                        timeout: options.perProbeTimeout,
                        ioFactory: ioFactory
                    )
                    if let pap {
                        return .pap(pap, outcome: .succeeded)
                    }
                    return .pap(nil, outcome: .unavailable)
                }
            }
        }
    }

    /// Runs authenticated deep system info probes against `target` (merging into `existing`):
    /// 1. **ANA / ARD (`0x16` + `0x01` + `0x23 sub=9`)** when ANA is advertised.
    /// 2. **Program Linking `Finder` Apple Event query** (`'vers'`, `'sdsk'`, every `'cdis'`,
    ///    every `'prcs'`) when `PPCToolBox` / `eppc://` is advertised — works on stock System 7–9
    ///    Macs with no third-party agent installed.
    public static func probeDeep(
        target: RemoteHostProbeTarget,
        existing: RemoteHostInfo,
        credentials: RemoteHostDeepProbeCredentials,
        timeout: Duration = .seconds(5),
        ioFactory: RemoteHostDatagramIOFactory? = nil,
        onProgress: (@Sendable (RemoteHostInfo) -> Void)? = nil
    ) async -> RemoteHostInfo {
        var info = existing
        info.stage = .probingDeep
        info.lastError = nil
        onProgress?(info)

        let iface = target.interfaceName ?? ""
        let canOpenAppleTalk = (ioFactory != nil) && !iface.isEmpty
        let resolvedSockets = resolveProtocolSockets(target: target, entities: info.nbpEntities)
        let targetNet = info.appleTalkNetwork ?? target.appleTalkNetwork
        let targetNode = info.appleTalkNode ?? target.appleTalkNode

        var errors: [String] = []

        // 1. Authenticated ANA / ARD Inventory (0x16 + 0x01 + 0x23 sub=9)
        let anaSock = resolvedSockets.anaSocket
        let hasANAUDP = (target.tcpHost?.isEmpty == false) && target.anaUDPPort != nil
        let hasANADDP = canOpenAppleTalk && targetNet != nil && targetNode != nil && anaSock != nil
        if hasANAUDP || hasANADDP {
            info.sourceStatus["ana_deep"] = .probing
            onProgress?(info)
            do {
                let inventory = try await probeANADeepInventory(
                    target: target,
                    interface: iface,
                    network: targetNet,
                    node: targetNode,
                    anaSocket: anaSock,
                    udpHost: hasANAUDP ? target.tcpHost : nil,
                    udpPort: target.anaUDPPort ?? ANAConstants.udpPort,
                    credentials: credentials,
                    timeout: timeout,
                    ioFactory: ioFactory
                )
                info.ana = RemoteHostANAStatusInfo(inventory: inventory, merging: info.ana)
                info.sourceStatus["ana_deep"] = .succeeded
                onProgress?(info)
            } catch {
                let msg = "\(error)"
                info.sourceStatus["ana_deep"] = .failed(msg)
                errors.append("ANA: \(msg)")
            }
        }

        // 2. Program Linking Finder Apple Event query (stock System 7-9 fallback & volume/process details)
        let ppcSock = resolvedSockets.ppcSocket
        let hasEPPC = (target.tcpHost?.isEmpty == false) && target.eppcPort != nil
        let hasPPCAT = canOpenAppleTalk && targetNet != nil && targetNode != nil && ppcSock != nil
        if hasEPPC || hasPPCAT {
            info.sourceStatus["finder_ae"] = .probing
            onProgress?(info)
            do {
                let finderInfo = try await queryFinderSystemInfo(
                    interface: iface,
                    network: targetNet,
                    node: targetNode,
                    ppcSocket: ppcSock,
                    tcpHost: hasEPPC ? target.tcpHost : nil,
                    eppcPort: target.eppcPort ?? PPCConstants.defaultEPPCPort,
                    credentials: credentials,
                    timeout: timeout,
                    ioFactory: ioFactory
                )
                info.finder = finderInfo
                info.sourceStatus["finder_ae"] = .succeeded
                onProgress?(info)
            } catch {
                let msg = "\(error)"
                info.sourceStatus["finder_ae"] = .failed(msg)
                errors.append("Program Linking: \(msg)")
            }
        }

        if info.ana?.isDeepInventory != true && info.finder == nil && !errors.isEmpty {
            info.lastError = errors.joined(separator: "; ")
        }
        info.stage = .complete
        onProgress?(info)
        return info
    }

    // MARK: - Protocol Socket Resolution

    private struct ResolvedProtocolSockets: Sendable {
        var afpSocket: UInt8?
        var anaSocket: UInt8?
        var timbuktuSocket: UInt8?
        var ppcSocket: UInt8?
        var papSocket: UInt8?
        var papNBPType: String?
    }

    private static func resolveProtocolSockets(
        target: RemoteHostProbeTarget,
        entities: [RemoteHostNBPEntity]
    ) -> ResolvedProtocolSockets {
        var out = ResolvedProtocolSockets(
            afpSocket: target.afpSocket,
            anaSocket: target.anaSocket,
            timbuktuSocket: target.timbuktuSocket,
            ppcSocket: target.ppcSocket,
            papSocket: target.papSocket,
            papNBPType: target.papNBPType
        )
        for ent in entities {
            let lower = ent.type.lowercased()
            if out.afpSocket == nil && lower == "afpserver" {
                out.afpSocket = ent.socket
            } else if out.anaSocket == nil && (lower == "mls 2.0" || lower == "mls 1.0") {
                out.anaSocket = ent.socket
            } else if out.timbuktuSocket == nil && lower.hasPrefix("timbuktu") {
                out.timbuktuSocket = ent.socket
            } else if out.ppcSocket == nil && lower == "ppctoolbox" {
                out.ppcSocket = ent.socket
            } else if out.papSocket == nil && ClassicPrinterType.from(nbpType: ent.type) != nil {
                out.papSocket = ent.socket
                out.papNBPType = ent.type
            }
        }
        return out
    }

    /// Returns `true` for PAP-capable printer NBP types (`LaserWriter`, `ImageWriter`, `LQ`,
    /// `DeskWriter`), and `false` for ADSP GrayShare (`StyleWriter*`) which do not speak PAP
    /// (`docs/reverse-engineering/05-printers.md`).
    public static func isPAPStatusSupported(nbpType: String) -> Bool {
        if let printerType = ClassicPrinterType.from(nbpType: nbpType) {
            return printerType.transport == .pap
        }
        let lower = nbpType.lowercased()
        if lower.contains("stylewriter") { return false }
        return lower == "laserwriter" || lower == "imagewriter" || lower == "lq" || lower == "deskwriter"
    }

    // MARK: - Individual Protocol Probes

    /// Opens a connection for one probe and closes it. Each probe has its own socket, because several run at
    /// the same time.
    private static func withClient<T>(
        interface: String,
        replySocket: UInt8,
        probeTimeout: Duration = .milliseconds(250),
        ioFactory: RemoteHostDatagramIOFactory,
        _ body: (AppleTalkClient) async throws -> T
    ) async throws -> T {
        guard let io = try ioFactory(replySocket) else { throw AppleTalkIOError.deviceNotOpen }
        return try await withAppleTalkClient(
            io,
            interface: interface,
            replySocket: replySocket,
            setup: AppleTalkClientSetup(probeTimeout: probeTimeout),
            body
        )
    }

    private static func probeNBPEntities(
        target: RemoteHostProbeTarget,
        interface: String,
        timeout: Duration,
        ioFactory: RemoteHostDatagramIOFactory
    ) async -> [RemoteHostNBPEntity]? {
        let queryZone = target.zone.isEmpty ? "*" : target.zone
        let tuples = try? await withClient(
            interface: interface,
            replySocket: 0xE1,
            probeTimeout: .milliseconds(280),
            ioFactory: ioFactory
        ) { client in
            try await client.lookUp(type: "=", zone: queryZone, timeout: timeout, retryInterval: .milliseconds(550))
        }
        guard let tuples else { return nil }

        let targetTitleLower = target.title.lowercased()
        let filtered = tuples.filter { tuple in
            if let net = target.appleTalkNetwork, let nd = target.appleTalkNode {
                return tuple.network == net && tuple.node == nd
            }
            return tuple.object.lowercased() == targetTitleLower
        }
        return filtered.map { tuple in
            RemoteHostNBPEntity(
                object: tuple.object,
                type: tuple.type,
                zone: tuple.zone == "*" ? queryZone : tuple.zone,
                network: tuple.network,
                node: tuple.node,
                socket: tuple.socket
            )
        }
    }

    private static func probeAARPMAC(
        network: UInt16,
        node: UInt8,
        interface: String,
        timeout: Duration,
        ioFactory: RemoteHostDatagramIOFactory
    ) async -> String? {
        #if !os(WASI)
        let replySocket: UInt8 = 0xE2
        guard let io = try? ioFactory(replySocket),
              let localEther = io as? LocalAppleTalkService else {
            return nil
        }
        let seconds = max(0.5, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        return try? await withAppleTalkClient(
            localEther,
            interface: interface,
            replySocket: replySocket,
            setup: AppleTalkClientSetup(probeTimeout: .milliseconds(250))
        ) { _ in
            try await localEther.resolveMACAddress(
                for: AppleTalkAddress(network: network, node: node, socket: 0),
                timeoutSeconds: seconds
            )
        }
        #else
        _ = (network, node, interface, timeout, ioFactory)
        return nil
        #endif
    }

    private static func probeAEPPing(
        network: UInt16,
        node: UInt8,
        interface: String,
        count: Int,
        payloadSize: Int,
        timeout: Duration,
        ioFactory: RemoteHostDatagramIOFactory
    ) async -> RemoteHostPingInfo? {
        return try? await withClient(interface: interface, replySocket: 0xE3, ioFactory: ioFactory) { client in
            let pingClient = AEPPingClient(io: client.io)
            let cfg = AEPPingConfiguration(
                count: max(1, min(10, count)),
                interval: .milliseconds(150),
                timeout: min(timeout, .milliseconds(1200)),
                payloadSize: max(0, min(512, payloadSize)),
                sourceSocket: client.socket
            )
            let result = try await pingClient.ping(
                target: AppleTalkAddress(network: network, node: node, socket: AEPConstants.echoerSocket),
                configuration: cfg
            )
            return RemoteHostPingInfo(statistics: result.statistics, replies: result.replies)
        }
    }

    private static func probeANAPassive(
        interface: String,
        network: UInt16?,
        node: UInt8?,
        anaSocket: UInt8?,
        udpHost: String?,
        udpPort: UInt16,
        timeout: Duration,
        ioFactory: RemoteHostDatagramIOFactory?
    ) async -> RemoteHostANAStatusInfo? {
        #if !os(WASI)
        if let udpHost, !udpHost.isEmpty {
            if let status = try? await ANAClient.pollStatusUDP(host: udpHost, port: udpPort, timeout: timeout) {
                let screen = try? await ANAClient.queryDisplayInfoUDP(
                    host: udpHost,
                    port: udpPort,
                    timeout: min(timeout, .milliseconds(1200))
                )
                return RemoteHostANAStatusInfo(status: status, screenInfo: screen)
            }
        }
        #endif

        guard let ioFactory, let net = network, let nd = node else { return nil }
        let sock = anaSocket ?? ANAConstants.ddpSocket
        let remote = AppleTalkAddress(network: net, node: nd, socket: sock)
        return try? await withClient(interface: interface, replySocket: 0xE4, ioFactory: ioFactory) { client in
            let status = try await ANAClient.pollStatus(
                to: remote,
                over: client.io,
                localAddress: client.address,
                priority: 3,
                timeout: timeout,
                closeIOOnTeardown: false
            )
            let screen = try? await ANAClient.queryDisplayInfo(
                to: remote,
                over: client.io,
                localAddress: client.address,
                timeout: min(timeout, .milliseconds(1200)),
                closeIOOnTeardown: false
            )
            return RemoteHostANAStatusInfo(status: status, screenInfo: screen)
        }
    }

    private static func probeTimbuktuHostInfo(
        interface: String,
        network: UInt16?,
        node: UInt8?,
        socket: UInt8?,
        udpHost: String?,
        udpPort: UInt16,
        timeout: Duration,
        ioFactory: RemoteHostDatagramIOFactory?
    ) async -> RemoteHostTimbuktuInfo? {
        #if !os(WASI)
        if let udpHost, !udpHost.isEmpty {
            if let info = try? await TimbuktuClient.queryHostInfoTCP(
                host: udpHost,
                udpPort: udpPort,
                service: .observe,
                timeout: timeout
            ) {
                return RemoteHostTimbuktuInfo(hostInfo: info)
            }
        }
        #endif

        guard let ioFactory, let net = network, let nd = node, let sock = socket else { return nil }
        return try? await withClient(interface: interface, replySocket: 0xE5, ioFactory: ioFactory) { client in
            let provider = TimbuktuAppleTalkIOTransportProvider(
                io: client.io,
                localSocket: client.socket,
                hostAddress: AppleTalkAddress(network: net, node: nd, socket: sock)
            )
            let info = try await TimbuktuClient.queryHostInfo(provider: provider, service: .observe, timeout: timeout)
            return RemoteHostTimbuktuInfo(hostInfo: info)
        }
    }

    private static func probePPCPorts(
        interface: String,
        network: UInt16?,
        node: UInt8?,
        socket: UInt8?,
        tcpHost: String?,
        eppcPort: UInt16,
        timeout: Duration,
        ioFactory: RemoteHostDatagramIOFactory?
    ) async -> [RemoteHostPPCPort]? {
        #if !os(WASI)
        if let tcpHost, !tcpHost.isEmpty {
            if let client = try? await EPPCClient.connect(host: tcpHost, port: eppcPort) {
                let ports = try? await client.listPorts()
                await client.close()
                if let ports {
                    return ports.map { RemoteHostPPCPort(portInfo: $0) }
                }
            }
        }
        #endif

        guard let ioFactory, let net = network, let nd = node, let sock = socket else { return nil }
        return try? await withClient(interface: interface, replySocket: 0xE7, ioFactory: ioFactory) { client in
            let ports = try await PPCClient.listPorts(
                on: AppleTalkAddress(network: net, node: nd, socket: sock),
                over: client.io,
                localSocket: client.socket
            )
            return ports.map { RemoteHostPPCPort(portInfo: $0) }
        }
    }

    private static func probePAPStatus(
        interface: String,
        address: AppleTalkAddress,
        nbpType: String,
        timeout: Duration,
        ioFactory: RemoteHostDatagramIOFactory
    ) async -> RemoteHostPAPInfo? {
        return try? await withClient(interface: interface, replySocket: 0xE8, ioFactory: ioFactory) { client in
            let timing = PAPTiming(
                statusTimeout: timeout,
                statusRetryInterval: .milliseconds(450)
            )
            let pap = PAPClient(io: client.io, localSocket: client.socket, timing: timing)
            let reply = try await pap.getStatusReply(at: address)
            return RemoteHostPAPInfo.decode(reply: reply, nbpType: nbpType)
        }
    }

    // MARK: - Authenticated Deep Probes (ANA Inventory & Classic Finder Apple Events)

    private static func probeANADeepInventory(
        target: RemoteHostProbeTarget,
        interface: String,
        network: UInt16?,
        node: UInt8?,
        anaSocket: UInt8?,
        udpHost: String?,
        udpPort: UInt16,
        credentials: RemoteHostDeepProbeCredentials,
        timeout: Duration,
        ioFactory: RemoteHostDatagramIOFactory?
    ) async throws -> ANAInventoryReport {
        #if !os(WASI)
        if let udpHost, !udpHost.isEmpty {
            let session = try await ANAClient.connectUDP(
                host: udpHost,
                port: udpPort,
                name: target.title,
                username: credentials.effectiveANAUsername,
                password: credentials.effectiveANAPassword,
                requestTimeout: timeout
            )
            return try await withCleanup({ await session.disconnect() }) { try await session.fetchInventory() }
        }
        #endif

        guard let ioFactory, let net = network, let nd = node else {
            throw ANAClientError.transportError("No AppleTalk or UDP endpoint available for ANA")
        }
        return try await withClient(
            interface: interface,
            replySocket: 0xE9,
            probeTimeout: .milliseconds(300),
            ioFactory: ioFactory
        ) { client in
            let endpoint = ANAClientEndpoint(
                name: target.title,
                nbpType: ANAConstants.primaryNBPType,
                zone: target.zone.isEmpty ? "*" : target.zone,
                address: AppleTalkAddress(network: net, node: nd, socket: anaSocket ?? ANAConstants.ddpSocket),
                interface: interface
            )
            let session = try await ANAClient.connect(
                to: endpoint,
                over: client.io,
                localAddress: client.address,
                username: credentials.username,
                password: credentials.effectiveANAPassword,
                requestTimeout: timeout,
                closeIOOnTeardown: false
            )
            return try await withCleanup({ await session.disconnect() }) { try await session.fetchInventory() }
        }
    }

    /// Queries Classic Mac OS `Finder` over Program Linking (`PPCToolBox` ADSP or `eppc://` TCP)
    /// using verified `'core'/'getd'` Apple Events (`docs/reverse-engineering/04-ppc-eppc.md`).
    private static func queryFinderSystemInfo(
        interface: String,
        network: UInt16?,
        node: UInt8?,
        ppcSocket: UInt8?,
        tcpHost: String?,
        eppcPort: UInt16,
        credentials: RemoteHostDeepProbeCredentials,
        timeout: Duration,
        ioFactory: RemoteHostDatagramIOFactory?
    ) async throws -> RemoteHostFinderSystemInfo {
        #if !os(WASI)
        if let tcpHost, !tcpHost.isEmpty {
            // Per `nlib -20987`, resolve exact Finder port on a dedicated short-lived connection
            // because Mac OS 9.2.2 closes the socket right after `'LRSP'`.
            let finderPort = try await EPPCClient.resolvePort(named: "Finder", host: tcpHost, port: eppcPort)
            let client = try await EPPCClient.connect(host: tcpHost, port: eppcPort)
            do {
                try await client.startSession(targetPort: finderPort, auth: credentials.ppcAuth)
                let info = try await askFinder { try await client.sendAppleEvent($0, replyTimeout: timeout) }
                await client.close()
                return info
            } catch {
                await client.close()
                throw error
            }
        }
        #endif

        guard let ioFactory, let net = network, let nd = node, let sock = ppcSocket else {
            throw PPCError.protocolError("No Program Linking endpoint available")
        }
        let targetAddr = AppleTalkAddress(network: net, node: nd, socket: sock)
        let ports = try await withClient(interface: interface, replySocket: 0xEA, ioFactory: ioFactory) { client in
            try await PPCClient.listPorts(on: targetAddr, over: client.io, localSocket: client.socket)
        }
        guard let finder = ports.first(where: { $0.port.name.lowercased() == "finder" }) else {
            throw PPCError.sessionRejected(code: PPCSessionRejectCode.destPortNotFound.rawValue)
        }

        // Open a fresh ADSP connection for PPCStart (`'SREQ'`), preferring Guest if allowed and no username supplied.
        let effectiveAuth: PPCAuth
        if !finder.authRequired && credentials.tryGuestPPC && credentials.username.trimmingASCIIWhitespace().isEmpty {
            effectiveAuth = .guest
        } else {
            effectiveAuth = credentials.ppcAuth
        }

        return try await withClient(interface: interface, replySocket: 0xEB, ioFactory: ioFactory) { client in
            let session = try await PPCClient.connect(
                to: targetAddr,
                port: finder.port,
                auth: effectiveAuth,
                over: client.io,
                localSocket: client.socket
            )
            return try await withCleanup({ await session.end() }) {
                try await askFinder { try await session.sendAppleEvent($0, replyTimeout: timeout) }
            }
        }
    }

    /// Asks the Finder about the Mac with one event for each fact. Facts that it doesn't tell are left out, but it must
    /// answer at least one.
    static func askFinder(
        _ send: (PPCToolbox.AppleEvent) async throws -> PPCToolbox.AppleEvent?
    ) async throws -> RemoteHostFinderSystemInfo {
        // Specifiers verified in `FinderRegistry.h` / `AppleScriptTermResolver.swift`:
        let versionSpec = AEObjectSpecifier.property("vers")
        let startupSpec = AEObjectSpecifier.property("pnam", of: .objectSpecifier(.property("sdsk")))
        let everyDisk = PPCToolbox.AEDesc.objectSpecifier(FinderSystemInfoParser.everyElementSpecifier(desiredClass: "cdis"))
        let diskNamesSpec = AEObjectSpecifier.property("pnam", of: everyDisk)
        let diskCapsSpec = AEObjectSpecifier.property("capa", of: everyDisk)
        let diskFreeSpec = AEObjectSpecifier.property("frsp", of: everyDisk)
        let diskLocalSpec = AEObjectSpecifier.property("isrv", of: everyDisk)
        let everyProc = PPCToolbox.AEDesc.objectSpecifier(FinderSystemInfoParser.everyElementSpecifier(desiredClass: "prcs"))
        let procNamesSpec = AEObjectSpecifier.property("pnam", of: everyProc)

        func makeGetDataEvent(_ spec: AEObjectSpecifier) -> PPCToolbox.AppleEvent {
            PPCToolbox.AppleEvent(
                eventClass: AEConstants.classCore,
                eventID: AEConstants.eventGetData,
                parameters: [AERecordField(keyword: AEConstants.keyDirectObject, value: .objectSpecifier(spec))]
            )
        }

        var lastError: (any Error)?
        func ask(_ spec: AEObjectSpecifier) async -> PPCToolbox.AEDesc? {
            do {
                return try await send(makeGetDataEvent(spec))?.directObject
            } catch {
                lastError = error
                return nil
            }
        }
        let version = await ask(versionSpec)
        let startupDisk = await ask(startupSpec)
        let diskNames = await ask(diskNamesSpec)
        let diskCapacities = await ask(diskCapsSpec)
        let diskFreeSpaces = await ask(diskFreeSpec)
        let diskLocalFlags = await ask(diskLocalSpec)
        let processNames = await ask(procNamesSpec)
        let answers = [version, startupDisk, diskNames, diskCapacities, diskFreeSpaces, diskLocalFlags, processNames]
        guard answers.contains(where: { $0 != nil }) else {
            throw lastError ?? PPCError.protocolError("The Finder did not tell anything about the Mac")
        }
        return FinderSystemInfoParser.build(
            versionDesc: version,
            startupDiskDesc: startupDisk,
            diskNamesDesc: diskNames,
            diskCapacitiesDesc: diskCapacities,
            diskFreeSpacesDesc: diskFreeSpaces,
            diskLocalFlagsDesc: diskLocalFlags,
            processNamesDesc: processNames
        )
    }
}
