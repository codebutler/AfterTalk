import Foundation

/// Factory for creating platform-specific networking components.
/// This is the ONLY file that should contain #if os(...) conditionals.
public enum PlatformFactory {
    /// Create a raw Ethernet I/O device for the specified interface.
    /// Returns BPFDevice on macOS, AFPacketDevice on Linux.
    public static func createRawEthernetDevice(
        interface: String,
        promiscuous: Bool = true,
        enableSNAPFilter: Bool = true
    ) throws -> any RawEthernetIO {
        #if os(macOS)
        return try BPFDevice(
            interfaceName: interface,
            promiscuous: promiscuous,
            enableSNAPFilter: enableSNAPFilter
        )
        #elseif os(Linux)
        return try AFPacketDevice(
            interfaceName: interface,
            promiscuous: promiscuous,
            enableSNAPFilter: enableSNAPFilter
        )
        #else
        throw PlatformNetworkingError.unsupportedPlatform
        #endif
    }

    /// Get the MAC address for the specified network interface.
    public static func macAddress(for interface: String) throws -> [UInt8] {
        #if os(macOS)
        return try DarwinNetworking.macAddress(for: interface)
        #elseif os(Linux)
        return try LinuxNetworking.macAddress(for: interface)
        #else
        throw PlatformNetworkingError.unsupportedPlatform
        #endif
    }

    /// List active Ethernet interfaces.
    public static func activeEthernetInterfaces() -> [String] {
        #if os(macOS)
        return DarwinNetworking.activeEthernetInterfaces()
        #elseif os(Linux)
        return LinuxNetworking.activeEthernetInterfaces()
        #else
        return []
        #endif
    }

    /// Get the default/best Ethernet interface.
    public static func defaultEthernetInterface() -> String? {
        activeEthernetInterfaces().first
    }
}
