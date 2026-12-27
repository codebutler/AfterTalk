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

    /// Errno for "wrong object type" errors.
    /// EFTYPE on macOS (BSD), EIO on Linux.
    static var objectTypeErrno: Int32 { get }

    /// Whether XPC services are available on this platform.
    static var xpcAvailable: Bool { get }

    /// Disable terminal echo and canonical mode for raw input.
    static func disableTerminalEcho(_ settings: inout termios)
}
#endif // !os(WASI)
