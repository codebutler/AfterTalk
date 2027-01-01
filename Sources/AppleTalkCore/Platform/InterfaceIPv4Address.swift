// InterfaceIPv4Address.swift
// AppleTalkCore

#if !os(WASI)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// An IPv4 address of this computer, in host byte order, and the mask of its network.
public struct InterfaceIPv4Address: Equatable, Sendable {
    public let address: UInt32
    public let mask: UInt32

    public init(address: UInt32, mask: UInt32) {
        self.address = address
        self.mask = mask
    }

    /// The first address of `interface` that `getifaddrs(3)` lists, which is its primary one.
    static func first(of interface: String) -> InterfaceIPv4Address? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard unsafe getifaddrs(&list) == 0 else { return nil }
        defer { unsafe freeifaddrs(list) }
        func read(_ address: UnsafeMutablePointer<sockaddr>) -> UInt32 {
            let address = unsafe UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in.self)
            return UInt32(bigEndian: address.sin_addr.s_addr)
        }
        var next = unsafe list
        while let entry = unsafe next {
            unsafe next = entry.pointee.ifa_next
            guard unsafe String(cString: entry.pointee.ifa_name) == interface,
                  let address = unsafe entry.pointee.ifa_addr, let mask = unsafe entry.pointee.ifa_netmask,
                  unsafe Int32(address.pointee.sa_family) == AF_INET else { continue }
            return InterfaceIPv4Address(address: unsafe read(address), mask: unsafe read(mask))
        }
        return nil
    }
}
#endif
