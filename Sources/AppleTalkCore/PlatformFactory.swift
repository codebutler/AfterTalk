#if !os(WASI)
import Foundation
#if canImport(Darwin)
public import struct Darwin.termios
#elseif canImport(Glibc)
public import struct Glibc.termios
#endif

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

    /// Create a raw Ethernet I/O device for the specified interface asynchronously,
    /// performing any `udp://` hostname DNS resolution off Swift's cooperative thread pool.
    public static func createRawEthernetDeviceAsync(
        interface: String,
        promiscuous: Bool = true,
        enableSNAPFilter: Bool = true
    ) async throws -> any RawEthernetIO {
        if UDPEthernetSpec.isUDPEthernetInterface(interface) {
            return try await UDPEthernetDevice.openAsync(
                interfaceName: interface,
                enableSNAPFilter: enableSNAPFilter
            )
        }
        return try Platform.createRawEthernetDevice(
            interface: interface,
            promiscuous: promiscuous,
            enableSNAPFilter: enableSNAPFilter
        )
    }

    /// Create a raw Ethernet I/O device for the specified interface.
    ///
    /// Returns ``UDPEthernetDevice`` when `interface` uses the rootless `udp://` (or
    /// `udp-eth://`) raw-Ethernet-over-UDP scheme; otherwise returns `BPFDevice` on
    /// macOS or `AFPacketDevice` on Linux.
    public static func createRawEthernetDevice(
        interface: String,
        promiscuous: Bool = true,
        enableSNAPFilter: Bool = true
    ) throws -> any RawEthernetIO {
        if UDPEthernetSpec.isUDPEthernetInterface(interface) {
            return try UDPEthernetDevice(
                interfaceName: interface,
                enableSNAPFilter: enableSNAPFilter
            )
        }
        return try Platform.createRawEthernetDevice(
            interface: interface,
            promiscuous: promiscuous,
            enableSNAPFilter: enableSNAPFilter
        )
    }

    /// Opens `interface` for what is sent to a few IPv4 addresses. Needs the same rights as EtherTalk.
    public static func openIPv4Device(interface: String) throws -> any RawEthernetIO & IPv4FilteringDevice {
        try Platform.openIPv4Device(interface: interface)
    }

    // MARK: - Network Interface

    /// The address of this computer on `interface`, if it has an IPv4 one.
    public static func ipv4Address(of interface: String) -> InterfaceIPv4Address? {
        Platform.ipv4Address(of: interface)
    }

    /// The router that IPv4 packets to other networks go to through `interface`, in host byte order.
    public static func ipv4Router(on interface: String) -> UInt32? {
        Platform.ipv4Router(on: interface)
    }

    /// Get the MAC address for the specified network interface.
    ///
    /// For `udp://` virtual Ethernet specs, returns a deterministic locally administered
    /// unicast MAC (`02:AF:7A:...`) unless an explicit `?mac=` override is present.
    public static func macAddress(for interface: String) throws -> [UInt8] {
        if UDPEthernetSpec.isUDPEthernetInterface(interface) {
            guard let spec = UDPEthernetSpec.parse(interface) else {
                throw UDPEthernetError.invalidSpec(interface)
            }
            return UDPEthernetSpec.fallbackMAC(
                for: spec,
                processID: UInt32(bitPattern: ProcessInfo.processInfo.processIdentifier)
            )
        }
        return try Platform.macAddress(for: interface)
    }

    /// List active Ethernet interfaces.
    public static func activeEthernetInterfaces() -> [String] {
        Platform.activeEthernetInterfaces()
    }

    /// The system's number of an interface, or 0 if there is no such interface. An interface that is taken
    /// away and comes back gets another number, and connections opened before no longer work.
    public static func interfaceIndex(_ interface: String) -> UInt32 {
        unsafe if_nametoindex(interface)
    }

    /// Get the interface used by the system's default route.
    public static func defaultRouteInterface() -> String? {
        Platform.defaultRouteInterface()
    }

    /// Get the default/best Ethernet interface.
    /// Prefers the default route interface, falls back to first active Ethernet interface.
    public static func defaultEthernetInterface() -> String? {
        defaultEthernetInterface(
            defaultRoute: defaultRouteInterface(), active: activeEthernetInterfaces(),
            hasHardwareAddress: { (try? macAddress(for: $0)) != nil }
        )
    }

    /// With a VPN on, the default route can lead into its tunnel (`utun4`, `wg0`), which carries IP packets and no
    /// Ethernet frames. It has no hardware address, so AppleTalk can't use it.
    static func defaultEthernetInterface(
        defaultRoute: String?, active: [String], hasHardwareAddress: (String) -> Bool
    ) -> String? {
        if let defaultRoute, active.contains(defaultRoute) || hasHardwareAddress(defaultRoute) { return defaultRoute }
        return active.first
    }
}
#endif // !os(WASI)
