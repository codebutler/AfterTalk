// AppleTalkResolverService.swift
// AfterTalkGUI
//
// In-app AppleTalk network utilities:
// - Shared transport configuration (EtherTalk, LToUDP, AURP) for all AppleTalk Tools tabs
// - NBP service lookup (`aft talk discover`: object/type/zone filter + continuous watch)
// - Router & zone discovery (`aft talk zones`: RTMP/ZIP zone list, local-only option)
// - NBP name + AARP MAC resolution (`aft talk resolve`)
// Routes EtherTalk through AfterTalk Helper when needed.

import Foundation
import AFPSession
import AppleTalkCore
import AFPProtocol
import Shared
import SwiftImGui

enum AppleTalkToolTransportMode: Int32, CaseIterable {
    case etherTalk = 0
    case ltoUDP = 1
    case aurp = 2

    var label: String {
        switch self {
        case .etherTalk: return "EtherTalk"
        case .ltoUDP: return "LToUDP"
        case .aurp: return "AURP"
        }
    }
}

struct AppleTalkToolTransportError: Error {
    let message: String
}

enum AppleTalkToolTransportSpec {
    case etherTalk(interface: String, useXPC: Bool)
    case ltoUDP(group: String, port: UInt16)
    case aurp(peerHost: String, peerPort: UInt16, localPort: UInt16)

    var interfaceSpec: String {
        switch self {
        case .etherTalk(let iface, _):
            return iface
        case .ltoUDP(let group, let port):
            return LToUDPConstants.interfaceString(group: group, port: port)
        case .aurp(let peerHost, let peerPort, let localPort):
            return AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        }
    }

    @MainActor
    var displayLabel: String {
        switch self {
        case .etherTalk(let iface, _):
            return NetworkInterfaceDisplay.shortLabel(for: iface)
        case .ltoUDP(let group, let port):
            return "LToUDP \(group):\(port)"
        case .aurp(let peerHost, let peerPort, _):
            return "AURP \(peerHost):\(peerPort)"
        }
    }

    var networkTransport: NetworkTransport {
        switch self {
        case .etherTalk(let iface, _):
            return .etherTalk(interface: iface)
        case .ltoUDP(let group, let port):
            return .ltoUDP(group: group, port: port)
        case .aurp(let peerHost, let peerPort, let localPort):
            return .aurp(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        }
    }

    func makeDatagramIO(socket: UInt8, preferredNode: UInt8? = nil) -> any AppleTalkDatagramIO {
        PlatformBridge.makeAppleTalkToolDatagramIO(spec: self, socket: socket, preferredNode: preferredNode)
    }
}

struct AppleTalkZoneEntry: Identifiable, Equatable {
    let id: String
    let name: String
    let isMyZone: Bool
}

struct NBPLookupEntry: Identifiable, Equatable {
    let id: String
    let object: String
    let type: String
    let zone: String
    let network: UInt16
    let node: UInt8
    let socket: UInt8

    var addressString: String { "\(network).\(node).\(socket)" }
    var displayLine: String { "\(object):\(type)@\(zone)  —  \(addressString)" }
}

@MainActor
final class AppleTalkResolverService {
    @State var selectedTabIndex: Int32 = 0

    // MARK: - Shared Transport Selection (EtherTalk / LToUDP / AURP)

    @State var transportMode: Int32 = AppleTalkToolTransportMode.etherTalk.rawValue
    @State var ltoUDPGroup: String = LToUDPConstants.defaultMulticastGroup
    @State var ltoUDPPort: String = "\(LToUDPConstants.defaultPort)"
    @State var aurpPeerHost: String = ""
    @State var aurpPeerPort: String = "\(AURPConstants.defaultPort)"
    @State var aurpLocalPort: String = "\(AURPConstants.defaultPort)"

    var activeTransportMode: AppleTalkToolTransportMode {
        AppleTalkToolTransportMode(rawValue: transportMode) ?? .etherTalk
    }

    func buildTransportSpec(
        interface: String,
        availableInterfaces: [String],
        useXPC: Bool
    ) -> Result<AppleTalkToolTransportSpec, AppleTalkToolTransportError> {
        switch activeTransportMode {
        case .etherTalk:
            let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
            let iface: String
            if !interface.isEmpty && validInterfaces.contains(interface) {
                iface = interface
            } else if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
                iface = selectedInterface
            } else if let first = validInterfaces.first {
                iface = first
                selectedInterface = first
            } else {
                return .failure(AppleTalkToolTransportError(message: "No active network interface is available."))
            }
            return .success(.etherTalk(interface: iface, useXPC: useXPC))

        case .ltoUDP:
            let group = ltoUDPGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !group.isEmpty else {
                return .failure(AppleTalkToolTransportError(message: "Enter an LToUDP multicast group (default \(LToUDPConstants.defaultMulticastGroup))."))
            }
            guard let port = UInt16(ltoUDPPort.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
                return .failure(AppleTalkToolTransportError(message: "Enter a valid LToUDP UDP port (1–65535)."))
            }
            return .success(.ltoUDP(group: group, port: port))

        case .aurp:
            let rawPeer = aurpPeerHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawPeer.isEmpty else {
                return .failure(AppleTalkToolTransportError(message: "Enter an AURP peer host or IP address."))
            }
            // Allow "host:port" convenience syntax in the peer field
            let host: String
            let peerPort: UInt16
            if let colonIdx = rawPeer.lastIndex(of: ":"),
               !rawPeer.contains("]"),
               let parsedPort = UInt16(rawPeer[rawPeer.index(after: colonIdx)...]),
               parsedPort > 0 {
                host = String(rawPeer[..<colonIdx])
                peerPort = parsedPort
            } else {
                host = rawPeer
                guard let parsedPort = UInt16(aurpPeerPort.trimmingCharacters(in: .whitespacesAndNewlines)),
                      parsedPort > 0 else {
                    return .failure(AppleTalkToolTransportError(message: "Enter a valid AURP peer port (1–65535)."))
                }
                peerPort = parsedPort
            }
            guard let localPort = UInt16(aurpLocalPort.trimmingCharacters(in: .whitespacesAndNewlines)),
                  localPort > 0 else {
                return .failure(AppleTalkToolTransportError(message: "Enter a valid AURP local UDP port (1–65535)."))
            }
            return .success(.aurp(peerHost: host, peerPort: peerPort, localPort: localPort))
        }
    }

    // MARK: - NBP Lookup (`aft talk discover`) State

    @State var lookupObject: String = "="
    @State var lookupType: String = "AFPServer"
    @State var lookupZone: String = "*"
    @State var lookupWatch: Bool = false
    @State var isLookingUp: Bool = false
    @State var lookupResults: [NBPLookupEntry] = []
    @State var selectedLookupIndex: Int32 = -1
    @State var lookupStatus: String = ""
    @State var lookupError: String = ""

    private var lookupTask: Task<Void, Never>?

    // MARK: - Zones (`aft talk zones`) State

    @State var zonesLocalOnly: Bool = false
    @State var isQueryingZones: Bool = false
    @State var zonesRouterSummary: String = ""
    @State var zonesNetworkSummary: String = ""
    @State var zonesMyZone: String = ""
    @State var zonesList: [AppleTalkZoneEntry] = []
    @State var selectedZoneIndex: Int32 = -1
    @State var zonesStatus: String = ""
    @State var zonesError: String = ""

    private var zonesTask: Task<Void, Never>?

    // MARK: - Resolve Address (NBP + AARP) State

    @State var target: String = ""
    @State var selectedInterface: String = ""
    @State var isResolving: Bool = false
    @State var resolvedAddress: String = ""
    @State var resolvedMAC: String = ""
    @State var outputLines: [String] = []
    @State var errorMessage: String = ""

    private var resolveTask: Task<Void, Never>?
    private var lookupGeneration: UInt64 = 0
    private var zonesGeneration: UInt64 = 0
    private var resolveGeneration: UInt64 = 0

    // MARK: - NBP Lookup (`aft talk discover`)

    func startLookup(transport: AppleTalkToolTransportSpec, localNode: UInt8 = 1) {
        let obj = lookupObject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "=" : lookupObject.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = lookupType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "=" : lookupType.trimmingCharacters(in: .whitespacesAndNewlines)
        let zone = lookupZone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : lookupZone.trimmingCharacters(in: .whitespacesAndNewlines)
        let ifaceSpec = transport.interfaceSpec
        let ifaceLabel = transport.displayLabel

        lookupTask?.cancel()
        lookupGeneration &+= 1
        let gen = lookupGeneration
        isLookingUp = true
        lookupError = ""
        lookupResults = []
        selectedLookupIndex = -1
        lookupStatus = lookupWatch ? "Watching on \(ifaceLabel)..." : "Searching on \(ifaceLabel)..."

        lookupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let io = transport.makeDatagramIO(socket: 0x22, preferredNode: localNode)
            var isOpen = false
            do {
                try await io.open(interface: ifaceSpec, promiscuous: true)
                isOpen = true
                guard !Task.isCancelled, self.lookupGeneration == gen else { throw CancellationError() }

                let (local, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: ifaceSpec,
                    io: io,
                    replySocket: 0x22,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )
                guard !Task.isCancelled, self.lookupGeneration == gen else { throw CancellationError() }

                let router = discovery.router
                let effectiveZone = router?.effectiveNBPZone(for: zone) ?? (zone.isEmpty ? "*" : zone)
                let replyAddr = AppleTalkAddress(network: local.network, node: local.node, socket: 0x22)
                let nbpID = UInt8.random(in: 1...255)
                let nbpReq: Data
                let destinations: [AppleTalkAddress]
                if let router {
                    nbpReq = NBPBuilder.broadcastRequestPacket(
                        object: obj,
                        type: type,
                        zone: effectiveZone,
                        id: nbpID,
                        address: replyAddr
                    )
                    destinations = [
                        AppleTalkAddress(network: router.address.network, node: router.address.node, socket: NBPConstants.nisSocket)
                    ]
                } else {
                    nbpReq = NBPBuilder.lookupPacket(
                        object: obj,
                        type: type,
                        zone: effectiveZone,
                        id: nbpID,
                        address: replyAddr
                    )
                    destinations = [
                        AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                        AppleTalkAddress(network: local.network, node: 0xFF, socket: NBPConstants.nisSocket),
                    ]
                }

                var entries: [String: NBPLookupEntry] = [:]
                var lastLookup = Date.distantPast
                let initialDeadline = Date().addingTimeInterval(3.5)

                // Respect live changes to `self.lookupWatch` during an active search
                while !Task.isCancelled && self.lookupGeneration == gen && (self.lookupWatch || Date() < initialDeadline) {
                    if Date().timeIntervalSince(lastLookup) >= 1.5 {
                        for dest in destinations {
                            try await io.sendDDP(
                                destination: dest,
                                sourceSocket: 0x22,
                                protocolType: DDPConstants.protocolNBP,
                                payload: nbpReq
                            )
                        }
                        lastLookup = Date()
                    }

                    if let datagram = try await io.readDDP() {
                        guard !Task.isCancelled, self.lookupGeneration == gen else { break }
                        if datagram.protocolType == DDPConstants.protocolNBP {
                            let tuples = NBPParser.parseLookupReply(datagram.payload)
                            for tuple in tuples {
                                let resolvedZone = (tuple.zone == "*" && effectiveZone != "*") ? effectiveZone : tuple.zone
                                let key = "\(tuple.object):\(tuple.type):\(resolvedZone)@\(tuple.network).\(tuple.node).\(tuple.socket)"
                                entries[key] = NBPLookupEntry(
                                    id: key,
                                    object: tuple.object,
                                    type: tuple.type,
                                    zone: resolvedZone,
                                    network: tuple.network,
                                    node: tuple.node,
                                    socket: tuple.socket
                                )
                            }
                            self.lookupResults = entries.values.sorted {
                                $0.object.localizedCaseInsensitiveCompare($1.object) == .orderedAscending
                            }
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                if self.lookupGeneration == gen {
                    let count = self.lookupResults.count
                    self.lookupStatus = "Found \(PlatinumForm.plural(count, "service"))."
                }
            } catch is CancellationError {
                if self.lookupGeneration == gen {
                    self.lookupStatus = "Stopped."
                }
            } catch {
                if self.lookupGeneration == gen {
                    self.lookupError = PlatinumForm.friendlyError(error)
                    self.lookupStatus = "Lookup failed."
                }
            }
            if isOpen {
                await io.close()
            }
            if self.lookupGeneration == gen {
                self.isLookingUp = false
            }
        }
    }

    func stopLookup() {
        lookupGeneration &+= 1
        lookupTask?.cancel()
        lookupTask = nil
        isLookingUp = false
    }

    // MARK: - Zones (`aft talk zones`)

    func startZoneQuery(transport: AppleTalkToolTransportSpec, localNode: UInt8 = 1) {
        let ifaceSpec = transport.interfaceSpec
        let ifaceLabel = transport.displayLabel
        let localOnly = zonesLocalOnly

        zonesTask?.cancel()
        zonesGeneration &+= 1
        let gen = zonesGeneration
        isQueryingZones = true
        zonesError = ""
        zonesRouterSummary = ""
        zonesNetworkSummary = ""
        zonesMyZone = ""
        zonesList = []
        selectedZoneIndex = -1
        zonesStatus = "Querying RTMP/ZIP on \(ifaceLabel)..."

        zonesTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let io = transport.makeDatagramIO(socket: 0x20, preferredNode: localNode)
            var isOpen = false
            do {
                try await io.open(interface: ifaceSpec, promiscuous: true)
                isOpen = true
                guard !Task.isCancelled, self.zonesGeneration == gen else { throw CancellationError() }

                let (localAddr, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: ifaceSpec,
                    io: io,
                    replySocket: 0x20,
                    fetchZoneList: true,
                    localOnlyZones: localOnly,
                    probeTimeout: .milliseconds(700),
                    queryTimeout: .milliseconds(1300)
                )
                guard !Task.isCancelled, self.zonesGeneration == gen else { throw CancellationError() }

                if let router = discovery.router {
                    let phase = router.isExtended ? "Phase 2 extended" : "Phase 1"
                    self.zonesRouterSummary = "\(router.address.network).\(router.address.node) (\(phase))"
                    self.zonesNetworkSummary = "\(router.networkRange.start)–\(router.networkRange.end) (local \(localAddr.network).\(localAddr.node))"
                    self.zonesMyZone = discovery.myZone ?? ""
                    self.zonesList = discovery.zones.map { zone in
                        let isMine = discovery.myZone.map {
                            AppleTalkNameCodec.equalsCaseInsensitive($0, zone)
                        } ?? false
                        return AppleTalkZoneEntry(id: zone, name: zone, isMyZone: isMine)
                    }
                    if !self.zonesList.isEmpty {
                        self.selectedZoneIndex = 0
                    }
                    let heading = localOnly ? "local zone" : "zone"
                    self.zonesStatus = "Found \(PlatinumForm.plural(self.zonesList.count, heading))."
                } else {
                    self.zonesRouterSummary = "None detected"
                    self.zonesNetworkSummary = "Local address \(localAddr.network).\(localAddr.node)"
                    self.zonesStatus = "No AppleTalk router found (single-segment network)."
                }
            } catch is CancellationError {
                if self.zonesGeneration == gen {
                    self.zonesStatus = "Stopped."
                }
            } catch {
                if self.zonesGeneration == gen {
                    self.zonesError = PlatinumForm.friendlyError(error)
                    self.zonesStatus = "Zone query failed."
                }
            }
            if isOpen {
                await io.close()
            }
            if self.zonesGeneration == gen {
                self.isQueryingZones = false
            }
        }
    }

    func stopZoneQuery() {
        zonesGeneration &+= 1
        zonesTask?.cancel()
        zonesTask = nil
        isQueryingZones = false
    }

    func seedZonesDemo() {
        stopZoneQuery()
        zonesLocalOnly = false
        zonesError = ""
        zonesRouterSummary = "100.1 (Phase 2 extended)"
        zonesNetworkSummary = "100–105 (local 100.42)"
        zonesMyZone = "Engineering"
        zonesList = [
            AppleTalkZoneEntry(id: "Engineering", name: "Engineering", isMyZone: true),
            AppleTalkZoneEntry(id: "Design Lab", name: "Design Lab", isMyZone: false),
            AppleTalkZoneEntry(id: "Print Room", name: "Print Room", isMyZone: false),
            AppleTalkZoneEntry(id: "Retro LAN", name: "Retro LAN", isMyZone: false),
        ]
        selectedZoneIndex = 0
        zonesStatus = "Found 4 zones."
    }

    func clearZones() {
        stopZoneQuery()
        zonesRouterSummary = ""
        zonesNetworkSummary = ""
        zonesMyZone = ""
        zonesList = []
        selectedZoneIndex = -1
        zonesStatus = ""
        zonesError = ""
    }

    // MARK: - Resolve (`aft talk resolve`)

    func resolve(transport: AppleTalkToolTransportSpec, localNode: UInt8) {
        let query = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            errorMessage = "Enter a server name or AppleTalk address (for example, 65280.128.250)."
            return
        }

        let ifaceSpec = transport.interfaceSpec
        let ifaceLabel = transport.displayLabel

        resolveTask?.cancel()
        resolveGeneration &+= 1
        let gen = resolveGeneration
        isResolving = true
        errorMessage = ""
        resolvedAddress = ""
        resolvedMAC = ""
        outputLines.append("--- Resolving \"\(query)\" on \(ifaceLabel) ---")

        resolveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let io = transport.makeDatagramIO(socket: 0x20, preferredNode: localNode)
            var isOpen = false
            do {
                try await io.open(interface: ifaceSpec, promiscuous: true)
                isOpen = true
                guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }

                let parsedAddress: AppleTalkAddress
                let displayAddress: String

                if let direct = Self.parseAddress(query) {
                    parsedAddress = direct
                    displayAddress = "\(direct.network).\(direct.node).\(direct.socket)"
                    if !(io is any AppleTalkSelfAddressingIO) {
                        if direct.network != 0 && !(0xFF00...0xFFFE).contains(direct.network) {
                            _ = try? await AppleTalkZoneDiscovery.acquireRoutedAddress(
                                interface: ifaceSpec,
                                io: io,
                                replySocket: 0x20,
                                fetchZoneList: false,
                                probeTimeout: .milliseconds(300)
                            )
                        } else {
                            try await io.setLocalAddress(network: direct.network, node: localNode)
                        }
                    }
                } else {
                    let parsed = NBPNameParser.parse(query)
                    let (obj, type, zone) = (parsed.object, parsed.type, parsed.zone)
                    let fullName = "\(obj):\(type)@\(zone)"
                    self.outputLines.append("NBP Lookup: \(fullName)")

                    let (acquired, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                        interface: ifaceSpec,
                        io: io,
                        replySocket: 0x20,
                        fetchZoneList: false,
                        probeTimeout: .milliseconds(350)
                    )
                    guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }
                    var local = acquired
                    if !(io is any AppleTalkSelfAddressingIO) && localNode != 1 {
                        local = AppleTalkAddress(network: local.network, node: localNode, socket: 0)
                        try await io.setLocalAddress(network: local.network, node: local.node)
                    }

                    let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                        io: io,
                        localAddress: local,
                        replySocket: 0x20,
                        router: discovery.router,
                        object: obj,
                        type: type,
                        zone: zone,
                        timeout: .seconds(3),
                        retryInterval: .seconds(1)
                    )
                    guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }

                    guard let tuple = tuples.first else {
                        self.outputLines.append("\(fullName) -> not found")
                        await io.close()
                        if self.resolveGeneration == gen {
                            self.isResolving = false
                        }
                        return
                    }

                    parsedAddress = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    displayAddress = "\(tuple.network).\(tuple.node).\(tuple.socket)"
                    self.outputLines.append("\(fullName) -> \(displayAddress)")
                }

                guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }
                self.resolvedAddress = displayAddress
                if let localIO = io as? LocalAppleTalkService {
                    if let mac = try await localIO.resolveMACAddress(for: parsedAddress, timeoutSeconds: 2.0) {
                        guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }
                        self.resolvedMAC = mac
                        self.outputLines.append("AARP: \(displayAddress) -> \(mac)")
                    } else {
                        guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }
                        self.resolvedMAC = "No reply"
                        self.outputLines.append("AARP: \(displayAddress) -> no reply")
                    }
                } else if case .etherTalk = transport {
                    self.resolvedMAC = "Available on direct interfaces"
                    self.outputLines.append("AARP: MAC lookup is handled inside AfterTalk Helper")
                } else {
                    self.resolvedMAC = "N/A (\(transport.displayLabel))"
                    self.outputLines.append("AARP: Not applicable over \(transport.displayLabel)")
                }
            } catch is CancellationError {
                if self.resolveGeneration == gen {
                    self.outputLines.append("(cancelled)")
                }
            } catch {
                if self.resolveGeneration == gen {
                    let friendly = PlatinumForm.friendlyError(error)
                    self.errorMessage = friendly
                    self.outputLines.append("Error: \(friendly)")
                }
            }
            if isOpen {
                await io.close()
            }
            if self.resolveGeneration == gen {
                self.isResolving = false
            }
        }
    }

    func cancel() {
        stopLookup()
        stopZoneQuery()
        resolveGeneration &+= 1
        resolveTask?.cancel()
        resolveTask = nil
        isResolving = false
    }

    func clearOutput() {
        outputLines.removeAll()
        resolvedAddress = ""
        resolvedMAC = ""
        errorMessage = ""
    }

    func copyToClipboard(_ text: String) {
        PlatformBridge.copyToClipboard(text)
    }

    private static func parseAddress(_ input: String) -> AppleTalkAddress? {
        let parts = input.split(separator: ".")
        guard parts.count == 2 || parts.count == 3,
              let net = UInt16(parts[0]),
              let node = UInt8(parts[1]) else {
            return nil
        }
        let sock = parts.count == 3 ? (UInt8(parts[2]) ?? 0) : 0
        return AppleTalkAddress(network: net, node: node, socket: sock)
    }
}
