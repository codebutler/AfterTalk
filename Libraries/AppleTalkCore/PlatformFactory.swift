#if !os(WASI)
import Foundation

// Platform-specific implementation selection (the ONLY #if in this file)
#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
/// The platform services implementation for this platform.
public typealias Platform = DarwinPlatformServices
#elseif os(Linux)
/// The platform services implementation for this platform.
public typealias Platform = LinuxPlatformServices
#endif

/// Factory for creating platform-specific networking components.
/// Delegates to Platform (the platform-specific PlatformServices implementation).
/// All platform-specific code lives in DarwinNetworking.swift and LinuxNetworking.swift.
public enum PlatformFactory {

    // MARK: - Platform Constants

    /// Errno for "wrong object type" errors.
    /// EFTYPE on macOS (BSD), EIO on Linux.
    public static var objectTypeErrno: Int32 {
        Platform.objectTypeErrno
    }

    /// Whether XPC services are available on this platform.
    /// XPC is macOS-only; on Linux, use direct device access with root privileges.
    public static var xpcAvailable: Bool {
        Platform.xpcAvailable
    }

    // MARK: - Terminal Helpers

    /// Disable terminal echo and canonical mode for raw input.
    /// Handles platform differences in termios c_lflag type.
    public static func disableTerminalEcho(_ settings: inout termios) {
        Platform.disableTerminalEcho(&settings)
    }

    // MARK: - Device Creation

    /// Create a raw Ethernet I/O device for the specified interface.
    /// Returns BPFDevice on macOS, AFPacketDevice on Linux.
    public static func createRawEthernetDevice(
        interface: String,
        promiscuous: Bool = true,
        enableSNAPFilter: Bool = true
    ) throws -> any RawEthernetIO {
        try Platform.createRawEthernetDevice(
            interface: interface,
            promiscuous: promiscuous,
            enableSNAPFilter: enableSNAPFilter
        )
    }

    // MARK: - Network Interface

    /// Get the MAC address for the specified network interface.
    public static func macAddress(for interface: String) throws -> [UInt8] {
        try Platform.macAddress(for: interface)
    }

    /// List active Ethernet interfaces.
    public static func activeEthernetInterfaces() -> [String] {
        Platform.activeEthernetInterfaces()
    }

    /// Get the interface used by the system's default route.
    public static func defaultRouteInterface() -> String? {
        Platform.defaultRouteInterface()
    }

    /// Get the default/best Ethernet interface.
    /// Prefers the default route interface, falls back to first active Ethernet interface.
    public static func defaultEthernetInterface() -> String? {
        if let defaultRoute = defaultRouteInterface() {
            return defaultRoute
        }
        return activeEthernetInterfaces().first
    }
}
#endif // !os(WASI)
