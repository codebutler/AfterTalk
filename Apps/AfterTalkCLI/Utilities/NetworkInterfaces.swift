import Foundation
import AppleTalkCore

enum NetworkInterfaces {
    /// Returns the best ethernet interface for AppleTalk traffic.
    static func activeEthernetInterface() -> String? {
        PlatformFactory.activeEthernetInterfaces().first
    }

    static func defaultEthernetInterface() -> String {
        if let iface = PlatformFactory.defaultEthernetInterface() {
            return iface
        }
        if let active = PlatformFactory.activeEthernetInterfaces().first {
            return active
        }
        #if os(Linux)
        return "eth0"
        #else
        return "en0"
        #endif
    }

    static func macAddress(for interface: String) -> [UInt8]? {
        try? PlatformFactory.macAddress(for: interface)
    }

    /// Detect transport from host format: valid AppleTalk address (net.node.socket) = ethertalk, otherwise TCP
    static func detectTransport(from host: String) -> String {
        let parts = host.components(separatedBy: CharacterSet(charactersIn: ".:"))
            .filter { !$0.isEmpty }
        // AppleTalk: 3 parts, network (UInt16), node (UInt8), socket (UInt8)
        if parts.count == 3,
           let _ = UInt16(parts[0]),
           let node = UInt16(parts[1]), node <= 255,
           let socket = UInt16(parts[2]), socket <= 255 {
            return "ethertalk"
        }
        return "tcp"
    }
}
