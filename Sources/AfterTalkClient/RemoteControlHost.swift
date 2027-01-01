// RemoteControlHost.swift
// AfterTalkClient
//
// Unified, extensible Remote Control host model merging Apple Network Assistant /
// Apple Remote Desktop (`MLS 2.0` DDP socket 0x27 & IPv4 UDP 3283) with Classic Mac OS
// Program Linking / PPC Toolbox (`PPCToolBox` ADSP & Mac OS 9 `eppc://` TCP 3031),
// designed so additional protocols (such as Timbuktu Pro / Issue #162) plug straight in.

import Foundation

/// Classic Mac remote-control and remote-administration protocols surfaced under
/// **Chooser → Remote Control**.
///
/// Additional protocols (e.g. `.timbuktu` for Issue #162) can be added as new cases
/// with their own endpoint payload on ``RemoteControlHost``.
public enum RemoteControlProtocol: String, CaseIterable, Codable, Sendable, Hashable, Comparable {
    /// Apple Network Assistant (ANA 3.6–4.0) & Apple Remote Desktop (ARD 1.0–1.2)
    /// over AppleTalk DDP (`"MLS 2.0"`, socket `0x27`) or IPv4 UDP port `3283`.
    case anaARD
    /// Farallon / Netopia Timbuktu Pro over AppleTalk (`"Timbuktu Host"`, ATP + ADSP)
    /// or TCP/IP (UDP port `407` + dynamic TCP stream). Works on pre-ANA Classic Macs
    /// including System 7.5.5 and System 7.6.1.
    case timbuktu
    /// Classic Mac OS Program Linking / PPC Toolbox (Remote Apple Events)
    /// over AppleTalk ADSP (`"PPCToolBox"`) or Mac OS 9 `eppc://` (TCP port `3031`).
    case programLinking

    /// Canonical display order when rendering multiple capabilities on a single host row.
    public var sortOrder: Int {
        switch self {
        case .anaARD: return 0
        case .timbuktu: return 1
        case .programLinking: return 2
        }
    }

    public static func < (lhs: RemoteControlProtocol, rhs: RemoteControlProtocol) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }

    /// Short human-readable capability label.
    public var displayName: String {
        switch self {
        case .anaARD: return "ANA / ARD"
        case .timbuktu: return "Timbuktu"
        case .programLinking: return "Program Linking"
        }
    }
}

/// Snapshot of an Apple Network Assistant / ARD endpoint participating in Chooser Remote Control.
public struct RemoteControlANAEndpoint: Identifiable, Codable, Sendable, Equatable, Hashable {
    /// Stable machine identifier matching `ANALabMachine.id` / `ANAClientEndpoint.id`.
    public let id: String
    /// Workstation display name (NBP object name or IP/hostname).
    public let name: String
    /// AppleTalk zone name (`"*"` or named zone; empty for UDP-only hosts).
    public let zone: String
    /// AppleTalk network number (present for AppleTalk DDP endpoints).
    public let network: UInt16?
    /// AppleTalk node number (present for AppleTalk DDP endpoints).
    public let node: UInt8?
    /// AppleTalk DDP socket (typically `0x27` / 39 for `"MLS 2.0"`).
    public let socket: UInt8?
    /// IPv4 address or hostname (from UDP 3283 endpoint or ANA inventory report).
    public let ipAddress: String?
    /// UDP port (typically `3283`) for IPv4 endpoints.
    public let port: UInt16?
    /// Originating interface spec (`"en0"`, `"vmenet0"`, `"udp"`, etc.).
    public let interface: String
    /// Formatted transport address (`"100.21.39"` or `"192.168.1.50:3283"`).
    public let addressString: String
    /// True when the transport is IPv4 UDP 3283 rather than AppleTalk DDP.
    public let isUDP: Bool
    /// Short product/version badge derived from inventory or transport (e.g. `"ANA 4.0"`, `"ARD 1.2"`).
    public let productLabel: String
    /// Current session/availability status (`"Available"`, `"Observing"`, `"Controlling"`, etc.).
    public let statusText: String
    /// True when the remote workstation's Screen Curtain lock is active.
    public let isScreenLocked: Bool
    /// Optional Mac OS version reported in ANA inventory (e.g. `"Mac OS 9.2.2"`).
    public let osVersion: String?
    /// Optional model/OS summary for tooltips.
    public let osAndModelSummary: String

    public init(
        id: String,
        name: String,
        zone: String,
        network: UInt16? = nil,
        node: UInt8? = nil,
        socket: UInt8? = nil,
        ipAddress: String? = nil,
        port: UInt16? = nil,
        interface: String,
        addressString: String,
        isUDP: Bool,
        productLabel: String,
        statusText: String = "Available",
        isScreenLocked: Bool = false,
        osVersion: String? = nil,
        osAndModelSummary: String = ""
    ) {
        self.id = id
        self.name = name
        self.zone = zone
        self.network = network
        self.node = node
        self.socket = socket
        self.ipAddress = ipAddress
        self.port = port
        self.interface = interface
        self.addressString = addressString
        self.isUDP = isUDP
        self.productLabel = productLabel
        self.statusText = statusText
        self.isScreenLocked = isScreenLocked
        self.osVersion = osVersion
        self.osAndModelSummary = osAndModelSummary
    }
}

/// Snapshot of a Classic Mac Program Linking (`PPCToolBox` / `eppc://`) endpoint participating
/// in Chooser Remote Control.
public struct RemoteControlProgramLinkingEndpoint: Identifiable, Codable, Sendable, Equatable, Hashable {
    /// Stable host identifier matching `PPCHostEntry.id` or `"eppc://<host>:<port>"`.
    public let id: String
    /// Computer name advertised via `PPCToolBox` NBP or entered for `eppc://`.
    public let name: String
    /// AppleTalk zone name (empty for TCP `eppc://` hosts).
    public let zone: String
    /// AppleTalk network number (present for AppleTalk ADSP endpoints).
    public let network: UInt16?
    /// AppleTalk node number (present for AppleTalk ADSP endpoints).
    public let node: UInt8?
    /// AppleTalk socket for `PPCToolBox`.
    public let socket: UInt8?
    /// IPv4/hostname for Mac OS 9 `eppc://` TCP endpoints.
    public let ipAddress: String?
    /// TCP port for `eppc://` endpoints (default `3031`).
    public let port: UInt16?
    /// Originating AppleTalk interface (`"en0"`, `"vmenet0"`, ...) or `"tcp"` for `eppc://`.
    public let interface: String
    /// Formatted transport address (`"100.21.249"` or `"192.168.1.50:3031"`).
    public let addressString: String
    /// True when connecting over TCP/IP (`eppc://`) rather than AppleTalk ADSP.
    public let isEPPCTCP: Bool

    public init(
        id: String,
        name: String,
        zone: String = "*",
        network: UInt16? = nil,
        node: UInt8? = nil,
        socket: UInt8? = nil,
        ipAddress: String? = nil,
        port: UInt16? = nil,
        interface: String,
        addressString: String,
        isEPPCTCP: Bool = false
    ) {
        self.id = id
        self.name = name
        self.zone = zone
        self.network = network
        self.node = node
        self.socket = socket
        self.ipAddress = ipAddress
        self.port = port
        self.interface = interface
        self.addressString = addressString
        self.isEPPCTCP = isEPPCTCP
    }

    /// Convenience factory for a manually added Mac OS 9 `eppc://` host.
    public static func eppc(host: String, port: UInt16 = 3031, displayName: String? = nil) -> Self {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = (name?.isEmpty == false) ? name! : trimmedHost
        return Self(
            id: "eppc://\(trimmedHost.lowercased()):\(port)",
            name: effectiveName,
            zone: "",
            ipAddress: trimmedHost,
            port: port,
            interface: "tcp",
            addressString: "\(trimmedHost):\(port)",
            isEPPCTCP: true
        )
    }
}

/// Snapshot of a Farallon / Netopia Timbuktu Pro endpoint (`"Timbuktu Host"` AppleTalk
/// ATP+ADSP or IPv4 UDP 407 + TCP) participating in Chooser Remote Control.
public struct RemoteControlTimbuktuEndpoint: Identifiable, Codable, Sendable, Equatable, Hashable {
    /// Stable host identifier.
    public let id: String
    /// Host display name (NBP object name or IP/hostname).
    public let name: String
    /// AppleTalk zone name (empty for IP-only hosts).
    public let zone: String
    /// AppleTalk network number (present for AppleTalk endpoints).
    public let network: UInt16?
    /// AppleTalk node number (present for AppleTalk endpoints).
    public let node: UInt8?
    /// AppleTalk ATP listener socket (typically `251` for `"Timbuktu Host"`).
    public let socket: UInt8?
    /// IPv4 address or hostname for TCP/IP Timbuktu endpoints.
    public let ipAddress: String?
    /// UDP transaction port (default `407`) for TCP/IP Timbuktu endpoints.
    public let port: UInt16?
    /// Originating interface spec (`"en0"`, `"vmenet0"`, `"tcp"`, etc.).
    public let interface: String
    /// Formatted transport address (`"65280.1.251"` or `"192.168.1.50:407"`).
    public let addressString: String
    /// True when connecting over TCP/IP (UDP 407 + TCP) rather than AppleTalk.
    public let isIP: Bool
    /// NBP entity type (`"Timbuktu Host"`, `"Timbuktu Host Windows"`, `"Timbuktu"`, or `"TCP/IP"`).
    public let nbpType: String
    /// Current session/availability status (`"Available"`, `"Observing"`, `"Controlling"`, etc.).
    public let statusText: String

    public init(
        id: String,
        name: String,
        zone: String = "*",
        network: UInt16? = nil,
        node: UInt8? = nil,
        socket: UInt8? = nil,
        ipAddress: String? = nil,
        port: UInt16? = nil,
        interface: String,
        addressString: String,
        isIP: Bool = false,
        nbpType: String = "Timbuktu Host",
        statusText: String = "Available"
    ) {
        self.id = id
        self.name = name
        self.zone = zone
        self.network = network
        self.node = node
        self.socket = socket
        self.ipAddress = ipAddress
        self.port = port
        self.interface = interface
        self.addressString = addressString
        self.isIP = isIP
        self.nbpType = nbpType
        self.statusText = statusText
    }

    /// Convenience factory for a manually added TCP/IP Timbuktu host (UDP 407 + dynamic TCP).
    public static func tcpIP(host: String, udpPort: UInt16 = 407, displayName: String? = nil) -> Self {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let customName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = (customName?.isEmpty == false) ? customName! : trimmed
        let addrStr = (udpPort == 407) ? trimmed : "\(trimmed):\(udpPort)"
        return Self(
            id: "timbuktu://\(trimmed.lowercased()):\(udpPort)",
            name: effectiveName,
            zone: "",
            ipAddress: trimmed,
            port: udpPort,
            interface: "tcp",
            addressString: addrStr,
            isIP: true,
            nbpType: "TCP/IP"
        )
    }
}

/// A unified remote-control host displayed in **Chooser → Remote Control**.
///
/// Merges capabilities discovered across ANA/ARD, Timbuktu Pro, and Program Linking
/// into a single deduplicated row per machine.
public struct RemoteControlHost: Identifiable, Codable, Sendable, Equatable, Hashable {
    /// Deterministic host identifier stable across refreshes.
    public let id: String
    /// Display name shown in the Chooser Computer column.
    public let name: String
    /// AppleTalk zone when known (empty for TCP/UDP-only hosts).
    public let zone: String
    /// Ordered list of remote-control protocols advertised by this host.
    public let protocols: [RemoteControlProtocol]
    /// Underlying ANA/ARD endpoint when this host supports `.anaARD`.
    public let anaEndpoint: RemoteControlANAEndpoint?
    /// Underlying Timbuktu Pro endpoint when this host supports `.timbuktu`.
    public let timbuktuEndpoint: RemoteControlTimbuktuEndpoint?
    /// Underlying Program Linking endpoint when this host supports `.programLinking`.
    public let programLinkingEndpoint: RemoteControlProgramLinkingEndpoint?

    public init(
        id: String,
        name: String,
        zone: String,
        protocols: [RemoteControlProtocol],
        anaEndpoint: RemoteControlANAEndpoint?,
        timbuktuEndpoint: RemoteControlTimbuktuEndpoint? = nil,
        programLinkingEndpoint: RemoteControlProgramLinkingEndpoint?
    ) {
        self.id = id
        self.name = name
        self.zone = zone
        self.protocols = protocols.sorted()
        self.anaEndpoint = anaEndpoint
        self.timbuktuEndpoint = timbuktuEndpoint
        self.programLinkingEndpoint = programLinkingEndpoint
    }

    /// True when ANA/ARD screen observe, control, and admin actions are available.
    public var supportsANA: Bool { anaEndpoint != nil }

    /// True when Farallon / Netopia Timbuktu Pro screen observe, control, and FlashNotes are available.
    public var supportsTimbuktu: Bool { timbuktuEndpoint != nil }

    /// True when either ANA/ARD or Timbuktu screen Observe/Control is available.
    public var supportsScreenControl: Bool { supportsANA || supportsTimbuktu }

    /// True when Classic Mac Program Linking (Remote Apple Events) is available.
    public var supportsProgramLinking: Bool { programLinkingEndpoint != nil }

    /// True when the host supports Program Linking and does NOT advertise ANA/ARD or Timbuktu.
    public var isProgramLinkingOnly: Bool { supportsProgramLinking && !supportsScreenControl }

    /// Primary originating interface label for disambiguating same-named hosts.
    public var primaryInterface: String {
        if let ana = anaEndpoint, !ana.interface.isEmpty {
            return ana.interface
        }
        if let tb = timbuktuEndpoint, !tb.interface.isEmpty {
            return tb.interface
        }
        if let ppc = programLinkingEndpoint, !ppc.interface.isEmpty {
            return ppc.interface
        }
        return ""
    }

    /// True when the host is reached purely over IP (UDP 3283, Timbuktu IP, and/or `eppc://` TCP).
    public var isIPOnly: Bool {
        let anaIsIP = anaEndpoint.map(\.isUDP) ?? true
        let tbIsIP = timbuktuEndpoint.map(\.isIP) ?? true
        let ppcIsIP = programLinkingEndpoint.map(\.isEPPCTCP) ?? true
        return anaIsIP && tbIsIP && ppcIsIP
    }

    /// Compact address rendered in the Chooser Address column.
    public var addressDisplayString: String {
        let count = (anaEndpoint != nil ? 1 : 0) + (timbuktuEndpoint != nil ? 1 : 0) + (programLinkingEndpoint != nil ? 1 : 0)
        if count > 1 {
            // Check shared AppleTalk net.node
            let nets: [(UInt16, UInt8)] = [
                anaEndpoint.flatMap { a in a.network.flatMap { n in a.node.map { (n, $0) } } },
                timbuktuEndpoint.flatMap { t in t.network.flatMap { n in t.node.map { (n, $0) } } },
                programLinkingEndpoint.flatMap { p in p.network.flatMap { n in p.node.map { (n, $0) } } },
            ].compactMap { $0 }
            if let first = nets.first, nets.count >= 2, nets.allSatisfy({ $0 == first }) {
                return "\(first.0).\(first.1)"
            }
            // Check shared IP address
            let ips = [anaEndpoint?.ipAddress, timbuktuEndpoint?.ipAddress, programLinkingEndpoint?.ipAddress]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
            if let first = ips.first, ips.count >= 2, ips.allSatisfy({ $0.caseInsensitiveCompare(first) == .orderedSame }) {
                return first
            }
        }
        if let ana = anaEndpoint { return ana.addressString }
        if let tb = timbuktuEndpoint { return tb.addressString }
        if let ppc = programLinkingEndpoint { return ppc.addressString }
        return ""
    }

    /// Compact capabilities & status summary rendered in the Chooser Status column.
    public var capabilitiesSummary: String {
        var parts: [String] = []
        if let ana = anaEndpoint {
            if ana.isScreenLocked {
                parts.append(timbuktuEndpoint == nil && programLinkingEndpoint == nil ? "\(ana.productLabel), Locked" : "Locked")
            } else {
                let statusLower = ana.statusText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !statusLower.isEmpty && statusLower != "available" {
                    parts.append(timbuktuEndpoint == nil && programLinkingEndpoint == nil ? "\(ana.productLabel), \(ana.statusText)" : ana.statusText)
                } else {
                    parts.append(timbuktuEndpoint == nil && programLinkingEndpoint == nil ? "\(ana.productLabel), \(ana.statusText)" : ana.productLabel)
                }
            }
        }
        if let tb = timbuktuEndpoint {
            let statusLower = tb.statusText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let label = tb.isIP ? "Timbuktu (TCP/IP)" : "Timbuktu"
            if anaEndpoint == nil && programLinkingEndpoint == nil {
                parts.append("\(label), \(tb.statusText)")
            } else if !statusLower.isEmpty && statusLower != "available" {
                parts.append("\(label) (\(tb.statusText))")
            } else {
                parts.append(label)
            }
        }
        if let ppc = programLinkingEndpoint {
            parts.append(ppc.isEPPCTCP ? "Program Linking (eppc://)" : "Program Linking")
        }
        return parts.joined(separator: ", ")
    }

    // MARK: - Product Label & Deduplication Helpers

    /// Normalize a host name for case- and whitespace-insensitive matching.
    public static func normalizedName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Normalize an IP/host string for case- and whitespace-insensitive matching.
    public static func normalizedIP(_ ip: String?) -> String? {
        guard let trimmed = ip?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.lowercased()
    }

    /// Derive a concise ANA/ARD product badge (e.g. `"ANA 4.0"`, `"ARD 1.2"`, `"ANA 3.6"`)
    /// from an ANA inventory version string, falling back to `"UDP 3283"` or `"MLS 2.0"`.
    public static func shortANAProductLabel(fromVersion version: String?, isUDP: Bool) -> String {
        if let raw = version?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let lower = raw.lowercased()
            let prefix: String?
            if lower.contains("remote desktop") || lower.hasPrefix("ard") {
                prefix = "ARD"
            } else if lower.contains("network assistant") || lower.hasPrefix("ana") {
                prefix = "ANA"
            } else {
                prefix = nil
            }
            if let prefix {
                if let shortVer = extractMajorMinorVersion(from: raw) {
                    return "\(prefix) \(shortVer)"
                }
                return prefix
            }
            return raw
        }
        return isUDP ? "UDP 3283" : "MLS 2.0"
    }

    /// The protocol that an address starts with, such as `eppc://`, or `nil` if it names none.
    public static func protocolNamed(in address: String) -> RemoteControlProtocol? {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if address.hasPrefix("eppc://") { return .programLinking }
        if address.hasPrefix("timbuktu://") { return .timbuktu }
        return nil
    }

    /// Parse a user-entered host string in the Chooser "Add Computer by IP" modal,
    /// stripping an optional `eppc://` prefix and optional `:port` suffix without regexes.
    public static func parseAddressInput(
        _ rawHost: String,
        portText: String,
        selectedProtocol: RemoteControlProtocol
    ) -> (host: String, port: UInt16, resolvedProtocol: RemoteControlProtocol) {
        var trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        var proto = selectedProtocol

        if let named = protocolNamed(in: trimmed), let start = trimmed.range(of: "://") {
            trimmed = String(trimmed[start.upperBound...])
            proto = named
        }
        if let slashIdx = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slashIdx])
        }

        func defaultPort(_ proto: RemoteControlProtocol) -> UInt16 {
            switch proto {
            case .anaARD: 3283
            case .timbuktu: 407
            case .programLinking: 3031
            }
        }
        var resolvedPort = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? defaultPort(proto)

        // Support inline host:port (excluding bracketless IPv6 addresses with multiple colons).
        let colonCount = trimmed.filter { $0 == ":" }.count
        if colonCount == 1, let colonIdx = trimmed.lastIndex(of: ":") {
            let hostPart = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let portPart = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !hostPart.isEmpty, let inlinePort = UInt16(portPart) {
                trimmed = hostPart
                resolvedPort = inlinePort
            }
        }

        return (host: trimmed, port: resolvedPort, resolvedProtocol: proto)
    }

    /// Merge discovered ANA/ARD, Timbuktu Pro, and Program Linking endpoints into a unified,
    /// deduplicated, alphabetically sorted host list.
    public static func merged(
        ana: [RemoteControlANAEndpoint],
        timbuktu: [RemoteControlTimbuktuEndpoint] = [],
        programLinking: [RemoteControlProgramLinkingEndpoint]
    ) -> [RemoteControlHost] {
        var matchedTBIndices = Set<Int>()
        var matchedPPCIndices = Set<Int>()
        var result: [RemoteControlHost] = []
        result.reserveCapacity(ana.count + timbuktu.count + programLinking.count)

        for anaEP in ana {
            let matchedTB = bestMatchingTimbuktuIndex(
                name: anaEP.name,
                network: anaEP.network,
                node: anaEP.node,
                ipAddress: anaEP.ipAddress,
                interface: anaEP.interface,
                in: timbuktu,
                excluding: matchedTBIndices
            )
            let tbEP: RemoteControlTimbuktuEndpoint?
            if let idx = matchedTB {
                matchedTBIndices.insert(idx)
                tbEP = timbuktu[idx]
            } else {
                tbEP = nil
            }

            let matchedPPC = bestMatchingProgramLinkingIndex(
                name: anaEP.name,
                network: anaEP.network,
                node: anaEP.node,
                ipAddress: anaEP.ipAddress,
                interface: anaEP.interface,
                in: programLinking,
                excluding: matchedPPCIndices
            )
            let ppcEP: RemoteControlProgramLinkingEndpoint?
            if let idx = matchedPPC {
                matchedPPCIndices.insert(idx)
                ppcEP = programLinking[idx]
            } else {
                ppcEP = nil
            }

            var protocols: [RemoteControlProtocol] = [.anaARD]
            if tbEP != nil { protocols.append(.timbuktu) }
            if ppcEP != nil { protocols.append(.programLinking) }
            let displayName = preferredDisplayName(ana: anaEP, ppc: ppcEP)
            let zone = !anaEP.zone.isEmpty ? anaEP.zone : (tbEP?.zone.isEmpty == false ? tbEP!.zone : (ppcEP?.zone ?? ""))
            let stableID = makeStableID(ana: anaEP, timbuktu: tbEP, ppc: ppcEP)

            result.append(RemoteControlHost(
                id: stableID,
                name: displayName,
                zone: zone,
                protocols: protocols,
                anaEndpoint: anaEP,
                timbuktuEndpoint: tbEP,
                programLinkingEndpoint: ppcEP
            ))
        }

        for (idx, tbEP) in timbuktu.enumerated() where !matchedTBIndices.contains(idx) {
            let matchedPPC = bestMatchingProgramLinkingIndex(
                name: tbEP.name,
                network: tbEP.network,
                node: tbEP.node,
                ipAddress: tbEP.ipAddress,
                interface: tbEP.interface,
                in: programLinking,
                excluding: matchedPPCIndices
            )
            let ppcEP: RemoteControlProgramLinkingEndpoint?
            if let pIdx = matchedPPC {
                matchedPPCIndices.insert(pIdx)
                ppcEP = programLinking[pIdx]
            } else {
                ppcEP = nil
            }

            var protocols: [RemoteControlProtocol] = [.timbuktu]
            if ppcEP != nil { protocols.append(.programLinking) }
            let zone = !tbEP.zone.isEmpty ? tbEP.zone : (ppcEP?.zone ?? "")
            let stableID = makeStableID(ana: nil, timbuktu: tbEP, ppc: ppcEP)

            result.append(RemoteControlHost(
                id: stableID,
                name: tbEP.name,
                zone: zone,
                protocols: protocols,
                anaEndpoint: nil,
                timbuktuEndpoint: tbEP,
                programLinkingEndpoint: ppcEP
            ))
        }

        for (idx, ppcEP) in programLinking.enumerated() where !matchedPPCIndices.contains(idx) {
            let stableID = makeStableID(ana: nil, timbuktu: nil, ppc: ppcEP)
            result.append(RemoteControlHost(
                id: stableID,
                name: ppcEP.name,
                zone: ppcEP.zone,
                protocols: [.programLinking],
                anaEndpoint: nil,
                timbuktuEndpoint: nil,
                programLinkingEndpoint: ppcEP
            ))
        }

        result.sort { lhs, rhs in
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            if lhs.addressDisplayString != rhs.addressDisplayString {
                return lhs.addressDisplayString < rhs.addressDisplayString
            }
            return lhs.id < rhs.id
        }
        return result
    }

    // MARK: - Private Helpers

    private static func bestMatchingTimbuktuIndex(
        name: String,
        network: UInt16?,
        node: UInt8?,
        ipAddress: String?,
        interface: String,
        in tbList: [RemoteControlTimbuktuEndpoint],
        excluding: Set<Int>
    ) -> Int? {
        let srcName = normalizedName(name)
        let srcIP = normalizedIP(ipAddress)
        var bestIndex: Int?
        var bestScore = 0
        for (idx, tb) in tbList.enumerated() where !excluding.contains(idx) {
            let tbName = normalizedName(tb.name)
            let tbIP = normalizedIP(tb.ipAddress)
            var score = 0
            if let sNet = network, let sNode = node,
               let tNet = tb.network, let tNode = tb.node,
               sNet == tNet, sNode == tNode,
               !srcName.isEmpty, srcName == tbName {
                score = 100
                if !interface.isEmpty && interface == tb.interface { score += 10 }
            }
            if score == 0, let sIP = srcIP, let tIP = tbIP, sIP == tIP {
                if srcName == tbName || srcName == sIP || tbName == tIP { score = 80 }
            }
            if score > bestScore {
                bestScore = score
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private static func bestMatchingProgramLinkingIndex(
        name: String,
        network: UInt16?,
        node: UInt8?,
        ipAddress: String?,
        interface: String,
        in ppcList: [RemoteControlProgramLinkingEndpoint],
        excluding: Set<Int>
    ) -> Int? {
        let srcName = normalizedName(name)
        let srcIP = normalizedIP(ipAddress)

        var bestIndex: Int?
        var bestScore = 0

        for (idx, ppc) in ppcList.enumerated() where !excluding.contains(idx) {
            let ppcName = normalizedName(ppc.name)
            let ppcIP = normalizedIP(ppc.ipAddress)

            var score = 0

            // Rule 1: Normalized name + AppleTalk network.node (ignoring socket).
            if let aNet = network, let aNode = node,
               let pNet = ppc.network, let pNode = ppc.node,
               aNet == pNet, aNode == pNode,
               !srcName.isEmpty, srcName == ppcName {
                score = 100
                if !interface.isEmpty && interface == ppc.interface {
                    score += 10
                }
            }

            // Rule 2: Matching IP address (UDP 3283 / Timbuktu IP <-> eppc:// TCP).
            if score == 0, let aIP = srcIP, let pIP = ppcIP, aIP == pIP {
                let namesCompatible = (srcName == ppcName)
                    || (srcName == aIP)
                    || (ppcName == pIP)
                if namesCompatible {
                    score = 80
                }
            }

            if score > bestScore {
                bestScore = score
                bestIndex = idx
            }
        }

        return bestIndex
    }

    private static func preferredDisplayName(
        ana: RemoteControlANAEndpoint,
        ppc: RemoteControlProgramLinkingEndpoint?
    ) -> String {
        guard let ppc else { return ana.name }
        let anaNorm = normalizedName(ana.name)
        let anaIP = normalizedIP(ana.ipAddress)
        let ppcNorm = normalizedName(ppc.name)
        let ppcIP = normalizedIP(ppc.ipAddress)
        // If ANA only has a raw IP as its name while PPC has a friendly computer name, prefer PPC's name.
        if let anaIP, anaNorm == anaIP, !ppc.name.isEmpty, ppcNorm != ppcIP {
            return ppc.name
        }
        return ana.name
    }

    private static func makeStableID(
        ana: RemoteControlANAEndpoint?,
        timbuktu: RemoteControlTimbuktuEndpoint?,
        ppc: RemoteControlProgramLinkingEndpoint?
    ) -> String {
        if let ana {
            return "rc:ana:\(ana.id)"
        }
        if let timbuktu {
            return "rc:tb:\(timbuktu.id)"
        }
        if let ppc {
            return "rc:ppc:\(ppc.id)"
        }
        return "rc:empty"
    }

    /// Extracts the first `major.minor` version token (e.g. `"4.0"` from `"Network Assistant Client 4.0.3"`)
    /// using character scanning rather than regexes.
    private static func extractMajorMinorVersion(from text: String) -> String? {
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if chars[i].isASCII && chars[i].isNumber {
                var j = i
                var major = ""
                while j < chars.count && chars[j].isASCII && chars[j].isNumber {
                    major.append(chars[j])
                    j += 1
                }
                if j < chars.count && chars[j] == "." {
                    j += 1
                    var minor = ""
                    while j < chars.count && chars[j].isASCII && chars[j].isNumber {
                        minor.append(chars[j])
                        j += 1
                    }
                    if !minor.isEmpty {
                        return "\(major).\(minor)"
                    }
                }
                i = j
            } else {
                i += 1
            }
        }
        return nil
    }
}
