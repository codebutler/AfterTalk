#if !os(WASI)
// PlatformServices.swift
// AppleTalkCore
//
// Protocol defining platform-specific services.
// Implementations are in DarwinNetworking.swift and LinuxNetworking.swift.

import Foundation
#if canImport(Darwin)
public import struct Darwin.termios
#elseif canImport(Glibc)
public import struct Glibc.termios
#endif

/// Protocol for platform-specific networking services.
/// Implemented by DarwinPlatformServices (macOS) and LinuxPlatformServices (Linux).
public protocol PlatformServices {
    /// Get the MAC address for the specified network interface.
    static func macAddress(for interface: String) throws -> [UInt8]

    /// List active Ethernet interfaces.
    static func activeEthernetInterfaces() -> [String]

    /// Get the interface used by the system's default route.
    static func defaultRouteInterface() -> String?

    /// Create a raw Ethernet I/O device for the specified interface.
    static func createRawEthernetDevice(
        interface: String,
        promiscuous: Bool,
        enableSNAPFilter: Bool
    ) throws -> any RawEthernetIO

    /// Opens `interface` for what is sent to a few IPv4 addresses. The device receives for none until
    /// `setFilter(_:)` names them.
    static func openIPv4Device(interface: String) throws -> any RawEthernetIO & IPv4FilteringDevice

    /// The address of this computer on `interface`, if it has an IPv4 one.
    static func ipv4Address(of interface: String) -> InterfaceIPv4Address?

    /// The router that IPv4 packets to other networks go to through `interface`, in host byte order.
    static func ipv4Router(on interface: String) -> UInt32?

    /// Errno for "wrong object type" errors.
    /// EFTYPE on macOS (BSD), EIO on Linux.
    static var objectTypeErrno: Int32 { get }

    /// Whether XPC services are available on this platform.
    static var xpcAvailable: Bool { get }

    /// Disable terminal echo and canonical mode for raw input.
    static func disableTerminalEcho(_ settings: inout termios)
}
#endif // !os(WASI)
