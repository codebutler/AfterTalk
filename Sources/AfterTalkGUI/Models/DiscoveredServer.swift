// DiscoveredServer.swift
// AfterTalkGUI
//
// Models for AppleTalk NBP discovery: raw NBP entities (`DiscoveredServer`),
// node-grouped AppleTalk devices (`AppleTalkDeviceNode`), browse scope,
// per-interface browse status, and Chooser service category.

import Foundation

/// Which network interfaces AppleTalk Chooser discovery scans.
enum AppleTalkBrowseScope: Equatable {
    case automatic
    case interfaces(Set<String>)

    /// Convenience constructor for single-interface callers.
    static func interface(_ bsd: String) -> AppleTalkBrowseScope {
        .interfaces(bsd.isEmpty ? [] : [bsd])
    }

    var persistedValue: String {
        switch self {
        case .automatic:
            return "__automatic__"
        case .interfaces(let set):
            return set.sorted().joined(separator: ",")
        }
    }

    init(persistedValue: String?) {
        guard let raw = persistedValue, raw != "__automatic__" else {
            self = .automatic
            return
        }
        if raw.isEmpty {
            self = .interfaces([])
            return
        }
        let parts = raw
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self = .interfaces(Set(parts))
    }
}

/// Live state of an individual interface worker inside `NBPBrowseService`.
enum InterfaceBrowseState: Equatable {
    case starting
    case browsing
    case needsHelper
    case failed(String)

    var shortLabel: String {
        switch self {
        case .starting: return "Starting..."
        case .browsing: return "Browsing"
        case .needsHelper: return "Needs AfterTalk Helper"
        case .failed(let msg): return msg
        }
    }
}

/// Per-interface browse status surfaced in AppleTalk Control Panel & Chooser status line.
struct InterfaceBrowseStatus: Identifiable, Equatable {
    var id: String { interface }
    let interface: String
    var state: InterfaceBrowseState
    var serverCount: Int = 0
    var deviceCount: Int = 0
}

/// A service entity discovered via AppleTalk NBP (Name Binding Protocol).
struct DiscoveredServer: Identifiable, Equatable {
    let id: String

    /// NBP name components
    let object: String      // Entity name (e.g., "Mac7")
    let type: String        // Service type (e.g., "AFPServer", "Workstation", "LaserWriter")
    let zone: String        // AppleTalk zone (e.g., "*")

    /// AppleTalk address
    let network: UInt16
    let node: UInt8
    let socket: UInt8

    /// BSD interface the entity was heard on (e.g. "vmenet0", "en0")
    let interface: String

    /// Tracking
    var lastSeen: Date
    var isUnavailable: Bool

    /// Optional 16-byte AFP ServerSignature (when known) for cross-transport deduplication
    var serverSignature: Data?

    /// Display name for the UI
    var displayName: String { object }

    /// AppleTalk address string (network.node.socket)
    var addressString: String { "\(network).\(node).\(socket)" }

    /// Short node address (network.node)
    var nodeAddressString: String { "\(network).\(node)" }

    init(
        object: String,
        type: String,
        zone: String,
        network: UInt16,
        node: UInt8,
        socket: UInt8,
        interface: String = "",
        lastSeen: Date = Date(),
        isUnavailable: Bool = false,
        serverSignature: Data? = nil
    ) {
        let ifacePrefix = interface.isEmpty ? "" : "\(interface)|"
        self.id = "\(ifacePrefix)\(object):\(type):\(zone)@\(network).\(node).\(socket)"
        self.object = object
        self.type = type
        self.zone = zone
        self.network = network
        self.node = node
        self.socket = socket
        self.interface = interface
        self.lastSeen = lastSeen
        self.isUnavailable = isUnavailable
        self.serverSignature = serverSignature
    }
}

/// One AppleTalk node grouped across all NBP service types it advertises
/// (e.g. a Classic Mac registering both `AFPServer` and `Workstation`).
struct AppleTalkDeviceNode: Identifiable, Equatable {
    let id: String
    let displayName: String
    let network: UInt16
    let node: UInt8
    let zone: String
    let interface: String
    let types: [String]
    let afpServer: DiscoveredServer?
    let entries: [DiscoveredServer]

    var nodeAddressString: String { "\(network).\(node)" }

    var hasAFPServer: Bool { afpServer != nil }

    /// Friendly human-readable list of service types (e.g. "File Server, Workstation").
    var friendlyTypesSummary: String {
        types.map(Self.friendlyTypeName).joined(separator: ", ")
    }

    static func friendlyTypeName(_ raw: String) -> String {
        switch raw {
        case "AFPServer": return "File Server"
        case "Workstation": return "Workstation"
        case "LaserWriter": return "LaserWriter"
        case "ImageWriter": return "ImageWriter II"
        case "LQ": return "ImageWriter LQ"
        case "DeskWriter": return "HP DeskWriter"
        case "Color StyleWriter", "Color StyleWriter Pro", "StyleWriter", "GrayShare":
            return "Color StyleWriter"
        case "PPCToolBox": return "Program Linking"
        case "TimeLord": return "Time Server"
        case "Timbuktu", "Timbuktu Host", "Timbuktu Host Windows": return "Timbuktu"
        default: return raw
        }
    }
}
