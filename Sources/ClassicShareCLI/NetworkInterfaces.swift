import Foundation
import Darwin

enum NetworkInterfaces {
    /// Returns the best ethernet interface for AppleTalk traffic.
    /// Prioritizes interfaces with an IPv4 address assigned (more likely to be the primary/active interface).
    static func activeEthernetInterface() -> String? {
        var ifaddrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPointer) == 0, let first = ifaddrsPointer else {
            return nil
        }
        defer { freeifaddrs(ifaddrsPointer) }

        // First pass: collect all active ethernet interfaces
        var activeInterfaces: Set<String> = []
        var interfacesWithIP: Set<String> = []

        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let ifaddr = current {
            let flags = ifaddr.pointee.ifa_flags
            let isUp = (flags & UInt32(IFF_UP)) != 0
            let isRunning = (flags & UInt32(IFF_RUNNING)) != 0
            let isLoopback = (flags & UInt32(IFF_LOOPBACK)) != 0

            if isUp && isRunning && !isLoopback {
                let name = String(cString: ifaddr.pointee.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("vmenet") {
                    if let addr = ifaddr.pointee.ifa_addr {
                        // Track interfaces with link-layer addresses (confirms they exist)
                        if addr.pointee.sa_family == UInt8(AF_LINK) {
                            activeInterfaces.insert(name)
                        }
                        // Track interfaces with IPv4 addresses (more likely to be primary)
                        if addr.pointee.sa_family == UInt8(AF_INET) {
                            interfacesWithIP.insert(name)
                        }
                    }
                }
            }
            current = ifaddr.pointee.ifa_next
        }

        // Prefer en* interfaces with IP addresses (primary network interface)
        for name in interfacesWithIP.sorted() where name.hasPrefix("en") {
            return name
        }
        // Then vmenet* with IP
        for name in interfacesWithIP.sorted() where name.hasPrefix("vmenet") {
            return name
        }
        // Fall back to any active en* interface
        for name in activeInterfaces.sorted() where name.hasPrefix("en") {
            return name
        }
        // Finally any vmenet*
        for name in activeInterfaces.sorted() where name.hasPrefix("vmenet") {
            return name
        }

        return nil
    }

    static func defaultEthernetInterface() -> String {
        activeEthernetInterface() ?? "en0"
    }

    static func macAddress(for interface: String) -> [UInt8]? {
        var ifaddrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPointer) == 0, let first = ifaddrsPointer else {
            return nil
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
                guard length == 6 else { return nil }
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

        return nil
    }
}
