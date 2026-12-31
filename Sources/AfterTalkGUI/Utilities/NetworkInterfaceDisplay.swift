// NetworkInterfaceDisplay.swift
// AfterTalkGUI
//
// Cached human-readable macOS network interface labels and a reusable Platinum
// interface pop-up component (`NetworkInterfacePicker`).

import Foundation
#if os(macOS)
import SystemConfiguration
#endif
import AppleTalkCore
import SwiftImGui
import CImGui

struct NetworkInterfaceItem: Equatable {
    let bsdName: String
    let displayName: String

    var label: String {
        guard !bsdName.isEmpty && bsdName != "(none)" else { return "No Interface" }
        let lower = bsdName.lowercased()
        if lower.hasPrefix("ltoudp://") || lower.hasPrefix("aurp://") || lower.hasPrefix("tashtalk://") || lower.hasPrefix("udp://") || lower.hasPrefix("udp-eth://") {
            return displayName.isEmpty ? bsdName : displayName
        }
        if displayName.isEmpty || displayName == bsdName {
            return bsdName
        }
        return "\(displayName) (\(bsdName))"
    }
}

@MainActor
enum NetworkInterfaceDisplay {
    private static var cachedSCNames: [String: String]?

    /// Clear cached SystemConfiguration interface display names when interfaces change.
    static func invalidateCache() {
        cachedSCNames = nil
    }

    /// Resolve friendly display labels (e.g. "Wi-Fi (en0)", "Virtual Ethernet (vmenet0)")
    /// for a list of BSD interface names using a cached SystemConfiguration lookup.
    static func items(for bsdNames: [String]) -> [NetworkInterfaceItem] {
        let scMap = systemConfigurationNames()
        return bsdNames.map { bsd in
            if bsd.isEmpty || bsd == "(none)" {
                return NetworkInterfaceItem(bsdName: "", displayName: "No Interface")
            }
            let lower = bsd.lowercased()
            if lower.hasPrefix("ltoudp://") || lower.hasPrefix("aurp://") || lower.hasPrefix("tashtalk://") || lower.hasPrefix("udp://") || lower.hasPrefix("udp-eth://") {
                return NetworkInterfaceItem(bsdName: bsd, displayName: label(for: bsd))
            }
            if let name = scMap[bsd], !name.isEmpty {
                return NetworkInterfaceItem(bsdName: bsd, displayName: name)
            }
            return NetworkInterfaceItem(bsdName: bsd, displayName: heuristicName(for: bsd))
        }
    }

    /// Whether `name` stands for the links to peers, or for one peer of a saved server.
    private static func isPeers(_ name: String) -> Bool {
        PeerAppleTalkNode.isPeerInterface(name) || PeerAppleTalkNode.peerID(inSavedInterface: name) != nil
    }

    static func label(for bsdName: String) -> String {
        guard !bsdName.isEmpty && bsdName != "(none)" else { return "No Interface" }
        if isPeers(bsdName) { return "Peers" }
        if bsdName.lowercased().hasPrefix("udp://") {
            let endpoint = String(bsdName.dropFirst("udp://".count))
            return "UDP Ethernet (\(endpoint))"
        }
        if bsdName.lowercased().hasPrefix("udp-eth://") {
            let endpoint = String(bsdName.dropFirst("udp-eth://".count))
            return "UDP Ethernet (\(endpoint))"
        }
        if bsdName.lowercased().hasPrefix("ltoudp://") {
            return "LocalTalk over UDP"
        }
        if bsdName.lowercased().hasPrefix("aurp://") {
            let host = String(bsdName.dropFirst("aurp://".count))
            return "AURP (\(host))"
        }
        if bsdName.lowercased().hasPrefix("tashtalk://") {
            let raw = String(bsdName.dropFirst("tashtalk://".count))
            let short = raw.split(separator: "/").last.map(String.init) ?? raw
            return "TashTalk (\(short))"
        }
        let scMap = systemConfigurationNames()
        let display = scMap[bsdName].flatMap { $0.isEmpty ? nil : $0 } ?? heuristicName(for: bsdName)
        return NetworkInterfaceItem(bsdName: bsdName, displayName: display).label
    }

    static func shortLabel(for bsdName: String) -> String {
        guard !bsdName.isEmpty && bsdName != "(none)" else { return "No Interface" }
        if isPeers(bsdName) { return "Peers" }
        if bsdName.lowercased().hasPrefix("udp://") || bsdName.lowercased().hasPrefix("udp-eth://") {
            return "UDP Ethernet"
        }
        if bsdName.lowercased().hasPrefix("ltoudp://") {
            return "LToUDP"
        }
        if bsdName.lowercased().hasPrefix("aurp://") {
            let host = String(bsdName.dropFirst("aurp://".count))
            return "AURP (\(host))"
        }
        if bsdName.lowercased().hasPrefix("tashtalk://") {
            return "TashTalk"
        }
        let scMap = systemConfigurationNames()
        if let name = scMap[bsdName], !name.isEmpty {
            return name
        }
        let h = heuristicName(for: bsdName)
        return h.isEmpty ? bsdName : h
    }

    private static func systemConfigurationNames() -> [String: String] {
        #if os(macOS)
        if let cached = cachedSCNames {
            return cached
        }
        var result: [String: String] = [:]
        if let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] {
            for iface in list {
                guard let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
                      let display = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? else {
                    continue
                }
                result[bsd] = display
            }
        }
        cachedSCNames = result
        return result
        #else
        return [:]
        #endif
    }

    private static func heuristicName(for bsd: String) -> String {
        if bsd.hasPrefix("vmenet") || bsd.hasPrefix("veth") { return "Virtual Ethernet" }
        if bsd.hasPrefix("bridge") || bsd.hasPrefix("br") { return "Bridge" }
        if bsd.hasPrefix("wl") { return "Wi-Fi" }
        if bsd.hasPrefix("en") || bsd.hasPrefix("eth") { return "Ethernet" }
        if bsd.hasPrefix("tap") || bsd.hasPrefix("utun") { return "Tunnel" }
        return ""
    }
}

/// Reusable Platinum pop-up picker for Ethernet/AppleTalk network interfaces.
@MainActor
struct NetworkInterfacePicker: Screen {
    let id: String
    let items: [NetworkInterfaceItem]
    let selectedBSDName: Binding<String>
    let width: Float
    let onChange: ((String) -> Void)?

    init(
        _ id: String,
        items: [NetworkInterfaceItem],
        selectedBSDName: Binding<String>,
        width: Float = 160,
        onChange: ((String) -> Void)? = nil
    ) {
        self.id = id
        self.items = items
        self.selectedBSDName = selectedBSDName
        self.width = width
        self.onChange = onChange
    }

    private var previewText: String {
        if let match = items.first(where: { $0.bsdName == selectedBSDName.value }) {
            return match.label
        }
        if !selectedBSDName.value.isEmpty {
            return NetworkInterfaceDisplay.label(for: selectedBSDName.value)
        }
        return items.first?.label ?? "No Interface"
    }

    @UIBuilder var body: Void {
        SetNextItemWidth(width)
        Combo(id, previewValue: previewText) {
            if items.isEmpty {
                Selectable("No active interfaces", selected: .constant(false), flags: ImGuiSelectableFlags(ImGuiSelectableFlags_Disabled.rawValue)) {}
            } else {
                ForEachIndex(items.indices) { i in
                    let item = items[i]
                    let isSelected = (item.bsdName == selectedBSDName.value)
                    Selectable(item.label, selected: .constant(isSelected)) {
                        if selectedBSDName.value != item.bsdName {
                            selectedBSDName.value = item.bsdName
                            onChange?(item.bsdName)
                        }
                    }
                }
            }
        }
    }
}
