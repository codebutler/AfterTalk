#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
import Foundation
import Darwin
import SystemConfiguration

/// macOS/Darwin implementation of platform services.
public enum DarwinPlatformServices: PlatformServices {

    // MARK: - Platform Constants

    public static var objectTypeErrno: Int32 { EFTYPE }

    public static var xpcAvailable: Bool { true }

    // MARK: - Terminal

    public static func disableTerminalEcho(_ settings: inout termios) {
        settings.c_lflag &= ~UInt(ECHO | ICANON)
    }

    // MARK: - Device Creation

    public static func createRawEthernetDevice(
        interface: String,
        promiscuous: Bool,
        enableSNAPFilter: Bool
    ) throws -> any RawEthernetIO {
        return try BPFDevice(
            interfaceName: interface,
            promiscuous: promiscuous,
            enableSNAPFilter: enableSNAPFilter
        )
    }

    // MARK: - Network Interface

    /// Get the MAC address for the specified network interface.
    /// Uses getifaddrs() and AF_LINK socket family with sockaddr_dl.
    public static func macAddress(for interface: String) throws -> [UInt8] {
        var ifaddrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPointer) == 0, let first = ifaddrsPointer else {
            throw PlatformNetworkingError.failedToQueryInterfaces
        }
        defer { freeifaddrs(ifaddrsPointer) }

        var current = first
        while true {
            let name = String(cString: current.pointee.ifa_name)
            if name == interface,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_LINK) {
                let sdl = addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
                let length = Int(sdl.sdl_alen)
                guard length == 6 else {
                    throw PlatformNetworkingError.invalidMACLength(length)
                }
                let addressStart = Int(sdl.sdl_nlen)
                let bytes = withUnsafePointer(to: sdl.sdl_data) { dataPtr -> [UInt8] in
                    let base = UnsafeRawPointer(dataPtr).assumingMemoryBound(to: UInt8.self)
                    return (0..<length).map { index in
                        base[addressStart + index]
                    }
                }
                return bytes
            }
            guard let next = current.pointee.ifa_next else { break }
            current = next
        }
        throw PlatformNetworkingError.interfaceNotFound(interface)
    }

    /// Get the interface used by the system's default route.
    /// Uses SystemConfiguration framework to query network state.
    public static func defaultRouteInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "ClassicShare" as CFString, nil, nil) else {
            return nil
        }

        // State:/Network/Global/IPv4 contains PrimaryInterface
        guard let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let primaryInterface = global["PrimaryInterface"] as? String else {
            return nil
        }

        return primaryInterface
    }

    /// List active Ethernet interfaces (en*, vmenet*).
    public static func activeEthernetInterfaces() -> [String] {
        var ifaddrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPointer) == 0, let first = ifaddrsPointer else {
            return []
        }
        defer { freeifaddrs(ifaddrsPointer) }

        var interfaces: Set<String> = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let ifaddr = current {
            let flags = ifaddr.pointee.ifa_flags
            let isUp = (flags & UInt32(IFF_UP)) != 0
            let isRunning = (flags & UInt32(IFF_RUNNING)) != 0
            let isLoopback = (flags & UInt32(IFF_LOOPBACK)) != 0

            if isUp && isRunning && !isLoopback {
                let name = String(cString: ifaddr.pointee.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("vmenet") {
                    if let addr = ifaddr.pointee.ifa_addr,
                       addr.pointee.sa_family == UInt8(AF_LINK) {
                        interfaces.insert(name)
                    }
                }
            }
            current = ifaddr.pointee.ifa_next
        }
        return interfaces.sorted()
    }
}

// Legacy alias for backwards compatibility
public typealias DarwinNetworking = DarwinPlatformServices
#endif
