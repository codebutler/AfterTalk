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
    /// Classic Mac OS Program Linking / PPC Toolbox (Remote Apple Events)
    /// over AppleTalk ADSP (`"PPCToolBox"`) or Mac OS 9 `eppc://` (TCP port `3031`).
    case programLinking

    /// Canonical display order when rendering multiple capabilities on a single host row.
    public var sortOrder: Int {
        switch self {
        case .anaARD: return 0
        case .programLinking: return 1
        }
    }

    public static func < (lhs: RemoteControlProtocol, rhs: RemoteControlProtocol) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }

    /// Short human-readable capability label.
    public var displayName: String {
        switch self {
        case .anaARD: return "ANA / ARD"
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

/// A unified remote-control host displayed in **Chooser → Remote Control**.
///
/// Merges capabilities discovered across ANA/ARD and Program Linking (and future protocols
/// such as Timbuktu) into a single deduplicated row per machine.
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
    /// Underlying Program Linking endpoint when this host supports `.programLinking`.
    public let programLinkingEndpoint: RemoteControlProgramLinkingEndpoint?

    public init(
        id: String,
        name: String,
        zone: String,
        protocols: [RemoteControlProtocol],
        anaEndpoint: RemoteControlANAEndpoint?,
        programLinkingEndpoint: RemoteControlProgramLinkingEndpoint?
    ) {
        self.id = id
        self.name = name
        self.zone = zone
        self.protocols = protocols.sorted()
        self.anaEndpoint = anaEndpoint
        self.programLinkingEndpoint = programLinkingEndpoint
    }

    /// True when ANA/ARD screen observe, control, and admin actions are available.
    public var supportsANA: Bool { anaEndpoint != nil }

    /// True when Classic Mac Program Linking (Remote Apple Events) is available.
    public var supportsProgramLinking: Bool { programLinkingEndpoint != nil }

    /// True when the host supports Program Linking and does NOT advertise ANA/ARD.
    public var isProgramLinkingOnly: Bool { supportsProgramLinking && !supportsANA }

    /// Primary originating interface label for disambiguating same-named hosts.
    public var primaryInterface: String {
        if let ana = anaEndpoint, !ana.interface.isEmpty {
            return ana.interface
        }
        if let ppc = programLinkingEndpoint, !ppc.interface.isEmpty {
            return ppc.interface
        }
        return ""
    }

    /// True when the host is reached purely over IP (UDP 3283 and/or `eppc://` TCP).
    public var isIPOnly: Bool {
        let anaIsIP = anaEndpoint.map(\.isUDP) ?? true
        let ppcIsIP = programLinkingEndpoint.map(\.isEPPCTCP) ?? true
        return anaIsIP && ppcIsIP
    }

    /// Compact address rendered in the Chooser Address column.
    ///
    /// - Dual-protocol AppleTalk host (same `network.node`, different sockets): `"network.node"`.
    /// - Dual-protocol IP host (UDP 3283 + `eppc://` 3031): bare IP/host.
    /// - Single-protocol host: that protocol's exact `addressString`.
    public var addressDisplayString: String {
        if let ana = anaEndpoint, let ppc = programLinkingEndpoint {
            if let net = ana.network, let node = ana.node,
               ppc.network == net, ppc.node == node {
                return "\(net).\(node)"
            }
            if let ip = ana.ipAddress, !ip.isEmpty,
               let ppcIP = ppc.ipAddress, !ppcIP.isEmpty,
               ip.caseInsensitiveCompare(ppcIP) == .orderedSame {
                return ip
            }
            return ana.addressString
        }
        if let ana = anaEndpoint {
            return ana.addressString
        }
        if let ppc = programLinkingEndpoint {
            return ppc.addressString
        }
        return ""
    }

    /// Compact capabilities & status summary rendered in the Chooser Status column.
    ///
    /// Examples:
    /// - Dual-protocol idle: `"ANA 4.0 · Program Linking"`
    /// - Dual-protocol active/locked: `"Observing · Program Linking"`, `"Locked · Program Linking"`
    /// - ANA/ARD only: `"ARD 1.2 · Available"` or `"ANA 4.0 · Observing"`
    /// - Program Linking only: `"Program Linking"` or `"Program Linking (eppc://)"`
    public var capabilitiesSummary: String {
        if let ana = anaEndpoint, let ppc = programLinkingEndpoint {
            let ppcTag = ppc.isEPPCTCP ? "Program Linking (eppc://)" : "Program Linking"
            if ana.isScreenLocked {
                return "Locked · \(ppcTag)"
            }
            let statusLower = ana.statusText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !statusLower.isEmpty && statusLower != "available" {
                return "\(ana.statusText) · \(ppcTag)"
            }
            return "\(ana.productLabel) · \(ppcTag)"
        }
        if let ana = anaEndpoint {
            let stateLabel = ana.isScreenLocked ? "Locked" : ana.statusText
            return "\(ana.productLabel) · \(stateLabel)"
        }
        if let ppc = programLinkingEndpoint {
            return ppc.isEPPCTCP ? "Program Linking (eppc://)" : "Program Linking"
        }
        return ""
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

    /// Parse a user-entered host string in the Chooser "Add Computer by IP" modal,
    /// stripping an optional `eppc://` prefix and optional `:port` suffix without regexes.
    public static func parseAddressInput(
        _ rawHost: String,
        portText: String,
        selectedProtocol: RemoteControlProtocol
    ) -> (host: String, port: UInt16, resolvedProtocol: RemoteControlProtocol) {
        var trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        var proto = selectedProtocol

        if trimmed.lowercased().hasPrefix("eppc://") {
            trimmed = String(trimmed.dropFirst("eppc://".count))
            proto = .programLinking
        }
        if let slashIdx = trimmed.firstIndex(of: "/") {
            trimmed = String(trimmed[..<slashIdx])
        }

        let defaultPort: UInt16 = (proto == .programLinking) ? 3031 : 3283
        var resolvedPort = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? defaultPort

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

    /// Merge discovered ANA/ARD endpoints and Program Linking endpoints into a unified,
    /// deduplicated, alphabetically sorted host list.
    ///
    /// Two endpoints are merged into a single ``RemoteControlHost`` when they match by:
    /// 1. **Normalized name + AppleTalk `network.node`** (ignoring socket, since ANA uses
    ///    DDP socket `0x27` while `PPCToolBox` uses its own ADSP socket), OR
    /// 2. **Normalized IP address** (matching UDP 3283 / inventory IP against `eppc://` TCP),
    ///    when normalized names also match or one endpoint's display name is the bare IP.
    public static func merged(
        ana: [RemoteControlANAEndpoint],
        programLinking: [RemoteControlProgramLinkingEndpoint]
    ) -> [RemoteControlHost] {
        var matchedPPCIndices = Set<Int>()
        var result: [RemoteControlHost] = []
        result.reserveCapacity(ana.count + programLinking.count)

        for anaEP in ana {
            let matchedIdx = bestMatchingProgramLinkingIndex(for: anaEP, in: programLinking)
            let ppcEP: RemoteControlProgramLinkingEndpoint?
            if let idx = matchedIdx {
                matchedPPCIndices.insert(idx)
                ppcEP = programLinking[idx]
            } else {
                ppcEP = nil
            }

            let protocols: [RemoteControlProtocol] = ppcEP != nil ? [.anaARD, .programLinking] : [.anaARD]
            let displayName = preferredDisplayName(ana: anaEP, ppc: ppcEP)
            let zone = !anaEP.zone.isEmpty ? anaEP.zone : (ppcEP?.zone ?? "")
            let stableID = makeStableID(ana: anaEP, ppc: ppcEP)

            result.append(RemoteControlHost(
                id: stableID,
                name: displayName,
                zone: zone,
                protocols: protocols,
                anaEndpoint: anaEP,
                programLinkingEndpoint: ppcEP
            ))
        }

        for (idx, ppcEP) in programLinking.enumerated() where !matchedPPCIndices.contains(idx) {
            let stableID = makeStableID(ana: nil, ppc: ppcEP)
            result.append(RemoteControlHost(
                id: stableID,
                name: ppcEP.name,
                zone: ppcEP.zone,
                protocols: [.programLinking],
                anaEndpoint: nil,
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

    private static func bestMatchingProgramLinkingIndex(
        for ana: RemoteControlANAEndpoint,
        in ppcList: [RemoteControlProgramLinkingEndpoint]
    ) -> Int? {
        let anaName = normalizedName(ana.name)
        let anaIP = normalizedIP(ana.ipAddress)

        var bestIndex: Int?
        var bestScore = 0

        for (idx, ppc) in ppcList.enumerated() {
            let ppcName = normalizedName(ppc.name)
            let ppcIP = normalizedIP(ppc.ipAddress)

            var score = 0

            // Rule 1: Normalized name + AppleTalk network.node (ignoring socket).
            if let aNet = ana.network, let aNode = ana.node,
               let pNet = ppc.network, let pNode = ppc.node,
               aNet == pNet, aNode == pNode,
               !anaName.isEmpty, anaName == ppcName {
                score = 100
                if !ana.interface.isEmpty && ana.interface == ppc.interface {
                    score += 10
                }
            }

            // Rule 2: Matching IP address (UDP 3283 or inventory IP <-> eppc:// TCP).
            if score == 0, let aIP = anaIP, let pIP = ppcIP, aIP == pIP {
                let namesCompatible = (anaName == ppcName)
                    || (anaName == aIP)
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
        ppc: RemoteControlProgramLinkingEndpoint?
    ) -> String {
        if let ana {
            return "rc:ana:\(ana.id)"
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
