// P2PAutoLANBridge.swift
// AppleTalkP2P
//
// Shared configuration, live operational status, and safe `.softSeed` local LAN port
// derivation for automatic P2P Local AppleTalk LAN Bridging (Issue #399).
//
// Protocol & Safety Invariants:
// - Every auto-generated local port MUST use `RouterSeedMode.softSeed` (*Inside AppleTalk,
//   2nd Ed.*, Ch. 3 pp. 3-9–3-11, Ch. 5 pp. 5-16–5-18, Ch. 8 pp. 8-16–8-17): it opens in
//   the provisional startup range (`0xFF00...0xFFFE`), probes via ZIP `GetNetInfo` + RTMP
//   Route Data Request (`0x02`), joins an existing seed router non-seed if one answers, and
//   only softly seeds a clean fallback range/zone if the local segment has no router at all.
// - Directly-connected-local-segments-only isolation (`distance == 0 && nextIR == nil`,
//   *Inside AppleTalk, 2nd Ed.*, Ch. 5 pp. 5-8–5-9, Fig. 5-3) is strictly enforced by
//   `AppleTalkRouter` for all `.p2p` exterior ports, ensuring external Apple Internet Router
//   / GlobalTalk routes never leak over P2P tunnels.
// - Pure `Sendable` / `Codable` models with zero GUI or ArgumentParser dependencies so
//   `AfterTalkCLI`, `AfterTalkGUI`, `AfterTalkMCP`, and `AfterTalkEmbedKit` (WASI) share
//   a single implementation.

import Foundation
import AppleTalkCore
public import AppleTalkRouter

// MARK: - Configuration

/// Configuration for automatic safe `.softSeed` local AppleTalk LAN bridging when one or
/// more Trusted Peers have `PeerPermissions.allowRouterBridge == true`.
///
/// When `enabled == true` (default) and no user-configured `AppleTalkRouter` is attached to
/// `P2PManager`, AfterTalk automatically starts an internal `.softSeed` `AppleTalkRouter`
/// on the active local AppleTalk interface(s) and attaches bridged `P2PRouterPort`s to it.
/// When P2P stops, all bridged peers disable `allowRouterBridge`, or `enabled` is turned off,
/// the auto-started bridge is torn down cleanly without ever touching a user-managed router.
public struct P2PAutoLANBridgeConfig: Codable, Equatable, Sendable {
    /// Default starting network number for `.softSeed` EtherTalk fallback ranges
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-6: valid extended range `1...65279`, avoiding
    /// the P2P remapper alias pool `40000...64999` and startup range `65280...65534`).
    public static let defaultFallbackNetworkBase: UInt16 = 100

    /// Width (`end - start`) for `.softSeed` extended EtherTalk fallback ranges (`100...105`).
    public static let defaultExtendedRangeWidth: UInt16 = 5

    /// Whether automatic safe `.softSeed` local LAN bridging is enabled by default for
    /// bridged peers. Set to `false` to opt out and require manual `AppleTalkRouter` startup.
    public var enabled: Bool

    /// Optional explicit local AppleTalk interface(s) to bridge (e.g., `["en0"]`, `["ltoudp"]`,
    /// `["tashtalk@/dev/cu.usbserial-FT1234"]`). When empty, active local AppleTalk interface(s)
    /// are derived automatically from the host environment.
    public var interfaces: [String]

    /// Fallback AppleTalk zone name used ONLY if a `.softSeed` port hears no existing LAN router
    /// within the probe timeout. When empty, inherits `P2PNodeConfig.zoneName` (or `"AfterTalk"`).
    public var fallbackZoneName: String

    /// Starting network number for `.softSeed` fallback ranges when the LAN has no existing router.
    public var fallbackNetworkBase: UInt16

    public init(
        enabled: Bool = true,
        interfaces: [String] = [],
        fallbackZoneName: String = "",
        fallbackNetworkBase: UInt16 = P2PAutoLANBridgeConfig.defaultFallbackNetworkBase
    ) {
        self.enabled = enabled
        self.interfaces = interfaces
        self.fallbackZoneName = fallbackZoneName
        self.fallbackNetworkBase = fallbackNetworkBase
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, interfaces, fallbackZoneName, fallbackNetworkBase
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.interfaces = try c.decodeIfPresent([String].self, forKey: .interfaces) ?? []
        self.fallbackZoneName = try c.decodeIfPresent(String.self, forKey: .fallbackZoneName) ?? ""
        self.fallbackNetworkBase = try c.decodeIfPresent(UInt16.self, forKey: .fallbackNetworkBase)
            ?? Self.defaultFallbackNetworkBase
    }
}

// MARK: - Live Operational Status

/// Operational state of the P2P local AppleTalk LAN bridge reported in `P2PSnapshot`.
public enum P2PAutoLANBridgeState: String, Codable, Equatable, Sendable {
    /// Automatic LAN bridging is opted out (`autoLANBridge.enabled == false`) and no user
    /// `AppleTalkRouter` is attached.
    case disabled = "disabled"
    /// Automatic LAN bridging is enabled and standing by until P2P is running with at least
    /// one Trusted Peer having `allowRouterBridge == true`.
    case standby = "standby"
    /// A user-configured `AppleTalkRouter` is already running; P2P attaches bridged peers to
    /// that router without modifying or stopping user ports.
    case usingUserRouter = "using_user_router"
    /// Probing local AppleTalk interface(s) via `.softSeed` ZIP `GetNetInfo` and RTMP Request.
    case starting = "starting"
    /// Auto-started `.softSeed` local LAN bridge is actively bridging directly connected local
    /// AppleTalk segments (`distance == 0 && nextIR == nil`).
    case active = "active"
    /// Local AppleTalk interface(s) could not be opened (for example, missing BPF permissions
    /// or no active Ethernet/LocalTalk interface); P2P remains online in standalone
    /// `P2PAppleTalkService` mode.
    case fallbackStandalone = "fallback_standalone"
}

/// Snapshot of automatic local LAN bridge state, bridged interfaces, and user-facing detail.
public struct P2PAutoLANBridgeStatus: Codable, Equatable, Sendable {
    public let state: P2PAutoLANBridgeState
    public let autoEnabled: Bool
    /// Local interface identifiers currently attached to the active bridge router.
    public let bridgedInterfaces: [String]
    /// `true` when an auto-started `.softSeed` port discovered and joined an existing seed
    /// router on the LAN in non-seed mode instead of asserting its fallback range.
    public let joinedExistingRouter: Bool
    /// Optional concise detail message (for example, why standalone fallback was entered).
    public let detail: String?

    public init(
        state: P2PAutoLANBridgeState = .standby,
        autoEnabled: Bool = true,
        bridgedInterfaces: [String] = [],
        joinedExistingRouter: Bool = false,
        detail: String? = nil
    ) {
        self.state = state
        self.autoEnabled = autoEnabled
        self.bridgedInterfaces = bridgedInterfaces
        self.joinedExistingRouter = joinedExistingRouter
        self.detail = detail
    }

    public static let standby = P2PAutoLANBridgeStatus(state: .standby, autoEnabled: true)
    public static let disabled = P2PAutoLANBridgeStatus(state: .disabled, autoEnabled: false)

    /// Concise Classic Mac Platinum status caption formatted strictly with commas `", "`
    /// (never middots) for Settings -> Peers, CLI, and MCP summaries.
    public var summaryText: String {
        let ifaceList = bridgedInterfaces.isEmpty ? "local LAN" : bridgedInterfaces.joined(separator: ", ")
        switch state {
        case .active:
            if joinedExistingRouter {
                return "LAN bridge active on \(ifaceList), joined existing router (non-seed), local LAN only."
            }
            return "LAN bridge active on \(ifaceList) (soft-seed), directly connected local Macs only."
        case .starting:
            return "Probing \(ifaceList) for an existing AppleTalk router (soft-seed)..."
        case .usingUserRouter:
            if bridgedInterfaces.isEmpty {
                return "Using your running AppleTalk Router for bridged peers, local LAN only."
            }
            return "Using your AppleTalk Router on \(ifaceList), local LAN only."
        case .fallbackStandalone:
            if let detail, !detail.isEmpty {
                return "Direct P2P only, \(detail)"
            }
            return "Direct P2P only, local AppleTalk interface could not be opened."
        case .disabled:
            return "Automatic LAN bridge is off, start AppleTalk Router manually to bridge local Macs."
        case .standby:
            return "Safe soft-seed LAN bridge starts automatically when a trusted peer has Bridge enabled."
        }
    }
}

// MARK: - Shared Soft-Seed Port Builder

/// Shared helper deriving safe `.softSeed` local `RouterPortConfig`s from active local
/// AppleTalk interface identifiers (`en0`, `vmenet0`, `ltoudp`, `tashtalk@/dev/...`, etc.).
///
/// Reused by `P2PManager`, `AfterTalkCLI`, `AfterTalkGUI`, and `AfterTalkMCP` so all
/// frontends enforce identical AppleTalk Phase 2 / non-extended LocalTalk invariants:
/// - **Safe LAN seeding**: every generated port uses `RouterSeedMode.softSeed`, NEVER `.seed`.
/// - **Non-extended LocalTalk (`LToUDP`, `TashTalk`)**: single network number (`start == end`)
///   and single zone name (*Inside AppleTalk, 2nd Ed.*, Ch. 4 p. 4-7, Ch. 8 p. 8-4).
/// - **Extended EtherTalk**: valid cable range within `1...65279` (`0x0001...0xFEFF`) with
///   non-overlapping fallback ranges across multiple local interfaces (*Inside AppleTalk,
///   2nd Ed.*, Ch. 4 p. 4-6, Ch. 5 pp. 5-8–5-11).
public enum P2PAutoLANBridgeBuilder {

    /// Normalizes and filters a raw list of interface names/specs down to unique, valid local
    /// AppleTalk interfaces (excluding exterior/non-local specs such as `aurp:`, `p2p:`,
    /// `arap:`, `tcp:`, or `"(none)"`).
    public static func normalizeLocalInterfaces(_ rawInterfaces: [String]) -> [String] {
        var result: [String] = []
        var seenKeys = Set<String>()

        for raw in rawInterfaces {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()

            // Reject non-local / exterior / placeholder tokens that cannot serve as a local LAN bridge port.
            if lower == "(none)" || lower == "none" || lower == "lo" || lower == "lo0"
                || lower.hasPrefix("aurp:") || lower.hasPrefix("aurp@")
                || lower.hasPrefix("p2p:") || lower.hasPrefix("p2p://")
                || lower.hasPrefix("arap:") || lower.hasPrefix("tcp:") {
                continue
            }

            let dedupeKey: String
            if lower == "ltoudp" || lower.hasPrefix("ltoudp@") || lower.hasPrefix(LToUDPConstants.interfacePrefix) {
                let endpoint = canonicalLToUDPEndpoint(from: trimmed)
                dedupeKey = "ltoudp:\(endpoint.lowercased())"
            } else if let devPath = canonicalTashTalkDevice(from: trimmed) {
                dedupeKey = "tashtalk:\(devPath.lowercased())"
            } else {
                dedupeKey = "ethertalk:\(lower)"
            }

            if seenKeys.insert(dedupeKey).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    /// Derives safe `.softSeed` `RouterPortConfig`s for `interfaces`, guaranteeing disjoint
    /// fallback network ranges and valid extended vs. non-extended AppleTalk invariants.
    ///
    /// - Parameters:
    ///   - interfaces: Raw local AppleTalk interface names/specs (`en0`, `vmenet0`, `ltoudp`,
    ///     `ltoudp@239.192.76.84:1954`, `tashtalk@/dev/cu.usbserial-...`, `udp://...`).
    ///   - fallbackZone: Zone name seeded ONLY if no existing router answers during `.softSeed`
    ///     probing (falls back to `RouterPortConfig.defaultZoneName`, `"AfterTalk"`).
    ///   - fallbackNetworkBase: Starting AppleTalk network number for EtherTalk fallback ranges
    ///     (clamped to `1...60000`, avoiding the startup range `0xFF00...0xFFFE`).
    public static func buildSoftSeedPorts(
        interfaces: [String],
        fallbackZone: String,
        fallbackNetworkBase: UInt16 = P2PAutoLANBridgeConfig.defaultFallbackNetworkBase
    ) -> [RouterPortConfig] {
        let normalized = normalizeLocalInterfaces(interfaces)
        guard !normalized.isEmpty else { return [] }

        let cleanedZone = fallbackZone.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedZone = cleanedZone.isEmpty ? RouterPortConfig.defaultZoneName : cleanedZone

        // Clamp fallback base inside legal seeded AppleTalk space (1...39000) so fallback ranges
        // never collide with the P2P remapper alias pool (40000...64999) or startup range (65280+).
        let clampedBase: UInt16 = max(1, min(fallbackNetworkBase, 39000))
        var usedRanges: [AppleTalkNetworkRange] = []

        func claimDisjointRange(preferredStart: UInt16, width: UInt16) -> AppleTalkNetworkRange {
            let maxStart: UInt16 = 0xFEFF &- width
            var candidate = max(1, min(preferredStart, maxStart))
            while true {
                let range = AppleTalkNetworkRange(start: candidate, end: candidate &+ width)
                let overlaps = usedRanges.contains { existing in
                    range.start <= existing.end && existing.start <= range.end
                }
                if !overlaps {
                    usedRanges.append(range)
                    return range
                }
                let step = max(UInt16(1), width &+ 1)
                if candidate &+ step <= maxStart {
                    candidate &+= step
                } else {
                    candidate = 1
                }
            }
        }

        var ports: [RouterPortConfig] = []
        var nextEthStart = clampedBase
        var nextLToUDPNet: UInt16 = max(200, clampedBase &+ 100)
        var nextTashTalkNet: UInt16 = max(300, clampedBase &+ 200)
        var ltoUDPCount = 0

        for iface in normalized {
            let lower = iface.lowercased()
            if lower == "ltoudp" || lower.hasPrefix("ltoudp@") || lower.hasPrefix(LToUDPConstants.interfacePrefix) {
                let endpoint = canonicalLToUDPEndpoint(from: iface)
                let range = claimDisjointRange(preferredStart: nextLToUDPNet, width: 0)
                nextLToUDPNet = range.end &+ 1
                let portID = ltoUDPCount == 0 ? "ltoudp" : "ltoudp:\(ltoUDPCount)"
                ltoUDPCount += 1
                // Non-extended LocalTalk over UDP: single network number & single zone
                // (Inside AppleTalk, 2nd Ed., Ch. 4 p. 4-7, Ch. 8 p. 8-4).
                ports.append(RouterPortConfig(
                    id: portID,
                    kind: .ltoUDP,
                    interface: endpoint,
                    seedMode: .softSeed,
                    networkRange: range,
                    zones: [resolvedZone],
                    defaultZone: resolvedZone
                ))
            } else if let devPath = canonicalTashTalkDevice(from: iface) {
                let range = claimDisjointRange(preferredStart: nextTashTalkNet, width: 0)
                nextTashTalkNet = range.end &+ 1
                let portID = "tashtalk:\(TashTalkConstants.shortDeviceName(for: devPath))"
                // Non-extended Phase 1 LocalTalk over TashTalk USB: single network & single zone
                // (Inside AppleTalk, 2nd Ed., Ch. 4 p. 4-7, Ch. 8 p. 8-4).
                ports.append(RouterPortConfig(
                    id: portID,
                    kind: .tashTalk,
                    interface: devPath,
                    seedMode: .softSeed,
                    networkRange: range,
                    zones: [resolvedZone],
                    defaultZone: resolvedZone
                ))
            } else {
                // Extended Phase 2 EtherTalk (raw Ethernet or rootless `udp://`/`udp-eth://` L2 Ethernet).
                let range = claimDisjointRange(
                    preferredStart: nextEthStart,
                    width: P2PAutoLANBridgeConfig.defaultExtendedRangeWidth
                )
                nextEthStart = range.end &+ 5
                let kind: RouterPortKind = UDPEthernetSpec.isUDPEthernetInterface(iface)
                    ? .udpEthernet
                    : .etherTalk
                ports.append(RouterPortConfig(
                    id: iface,
                    kind: kind,
                    interface: iface,
                    seedMode: .softSeed,
                    networkRange: range,
                    zones: [resolvedZone],
                    defaultZone: resolvedZone
                ))
            }
        }

        return ports
    }

    /// Builds and validates an `AppleTalkRouterConfig` containing only `.softSeed` local LAN
    /// ports derived from `interfaces`.
    public static func buildRouterConfig(
        interfaces: [String],
        fallbackZone: String,
        fallbackNetworkBase: UInt16 = P2PAutoLANBridgeConfig.defaultFallbackNetworkBase,
        softSeedProbeTimeout: Duration = AppleTalkRouterConfig.Defaults.softSeedProbeTimeout
    ) throws -> AppleTalkRouterConfig {
        let ports = buildSoftSeedPorts(
            interfaces: interfaces,
            fallbackZone: fallbackZone,
            fallbackNetworkBase: fallbackNetworkBase
        )
        let routerConfig = AppleTalkRouterConfig(
            ports: ports,
            softSeedProbeTimeout: softSeedProbeTimeout
        )
        try routerConfig.validate()
        return routerConfig
    }

    #if !os(WASI)
    /// Derives the host's default active local AppleTalk interface(s) for automatic `.softSeed`
    /// LAN bridging when the caller did not specify explicit interfaces.
    ///
    /// Prefers the host's active default-route Ethernet interface if it is up and running;
    /// otherwise falls back to the first active Ethernet interface. Returns `[]` cleanly when
    /// no active Ethernet interface is present (triggering graceful standalone P2P fallback).
    public static func defaultLocalInterfaces() -> [String] {
        let active = NetworkInterfaces.allEthernetInterfaces()
        guard !active.isEmpty else { return [] }
        let preferred = NetworkInterfaces.defaultEthernetInterface()
        if active.contains(where: { $0.caseInsensitiveCompare(preferred) == .orderedSame }) {
            return [preferred]
        }
        return [active[0]]
    }
    #else
    /// On WASI, bridges the browser virtual EtherTalk Phase 2 switch (`wasm0`).
    public static func defaultLocalInterfaces() -> [String] {
        ["wasm0"]
    }
    #endif

    /// Normalizes `"tashtalk"`, `"tashtalk@<path>"`, `"tashtalk:<path>"`, or raw serial device
    /// paths (`"/dev/cu.usbserial-..."`, `"/dev/ttyUSB0"`) into the serial device path or `"auto"`.
    private static func canonicalTashTalkDevice(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "tashtalk" {
            return TashTalkConstants.autoDeviceToken
        }
        if lower.hasPrefix("tashtalk@") {
            let rest = String(trimmed.dropFirst("tashtalk@".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else { return TashTalkConstants.autoDeviceToken }
            return TashTalkConstants.parseSpec(rest) ?? rest
        }
        if TashTalkConstants.isTashTalkInterface(trimmed) {
            return TashTalkConstants.parseSpec(trimmed) ?? TashTalkConstants.autoDeviceToken
        }
        if TashTalkConstants.isSerialDevicePath(trimmed) {
            return trimmed
        }
        return nil
    }

    /// Normalizes `"ltoudp"`, `"ltoudp@group:port"`, or `"ltoudp://group:port"` into `"group:port"`.
    private static func canonicalLToUDPEndpoint(from raw: String) -> String {
        let lower = raw.lowercased()
        if lower == "ltoudp" {
            return "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)"
        }
        if lower.hasPrefix("ltoudp@") {
            let rest = String(raw.dropFirst("ltoudp@".count))
            if let parsed = LToUDPConstants.parseSpec(rest) {
                return "\(parsed.group):\(parsed.port)"
            }
        }
        if let parsed = LToUDPConstants.parseSpec(raw) {
            return "\(parsed.group):\(parsed.port)"
        }
        return "\(LToUDPConstants.defaultMulticastGroup):\(LToUDPConstants.defaultPort)"
    }
}
