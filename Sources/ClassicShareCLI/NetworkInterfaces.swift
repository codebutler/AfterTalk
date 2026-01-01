import Foundation
import Darwin

enum NetworkInterfaces {
    static func activeEthernetInterface() -> String? {
        var ifaddrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrsPointer) == 0, let first = ifaddrsPointer else {
            return nil
        }
        defer { freeifaddrs(ifaddrsPointer) }

        var current = first
        while true {
            let flags = current.pointee.ifa_flags
            let isUp = (flags & UInt32(IFF_UP)) != 0
            let isRunning = (flags & UInt32(IFF_RUNNING)) != 0
            let isLoopback = (flags & UInt32(IFF_LOOPBACK)) != 0
            if isUp && isRunning && !isLoopback {
                if let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK) {
                    let name = String(cString: current.pointee.ifa_name)
                    if name.hasPrefix("en") {
                        return name
                    }
                }
            }
            guard let next = current.pointee.ifa_next else { break }
            current = next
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
