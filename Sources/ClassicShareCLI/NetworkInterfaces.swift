import Foundation
import AppleTalkCore

enum NetworkInterfaces {
    /// Returns the best ethernet interface for AppleTalk traffic.
    static func activeEthernetInterface() -> String? {
        PlatformFactory.activeEthernetInterfaces().first
    }

    static func defaultEthernetInterface() -> String {
        PlatformFactory.defaultEthernetInterface() ?? "en0"
    }

    static func macAddress(for interface: String) -> [UInt8]? {
        try? PlatformFactory.macAddress(for: interface)
    }
}
