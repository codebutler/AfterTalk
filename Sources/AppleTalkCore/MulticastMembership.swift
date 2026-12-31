// MulticastMembership.swift
// AppleTalkCore
//
// Keeps a UDP socket in its IPv4 multicast groups while interfaces come and go. A group is joined on an
// interface (RFC 1112 §7.1), so a socket that was opened before Wi-Fi or Ethernet was up hears nothing
// from there until it joins again. ``LToUDPMulticastSocket`` and ``SLPServiceAgentSocket`` use this.

#if !os(WASI)
import Dispatch
import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The interfaces of this computer that can take part in IPv4 multicast.
enum MulticastInterfaces {
    /// How often sockets look whether the interfaces changed.
    static let checkInterval: DispatchTimeInterval = .seconds(3)

    struct Interface: Equatable, Sendable {
        /// The kernel's number for it. A replaced address keeps it, an adapter plugged in again gets a new one.
        let index: UInt32
        let address: in_addr_t
        let isLoopback: Bool

        static func == (a: Interface, b: Interface) -> Bool { a.index == b.index && a.address == b.address }
    }

    /// Interfaces that are up, can do multicast, and have an IPv4 address. macOS says so of `lo0`; Linux
    /// does not say it of `lo`, but it works there too.
    static func active() -> [Interface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard unsafe getifaddrs(&list) == 0 else { return [] }
        defer { unsafe freeifaddrs(list) }
        var result: [Interface] = []
        var next = unsafe list
        while let entry = unsafe next {
            defer { unsafe next = entry.pointee.ifa_next }
            let flags = Int(unsafe entry.pointee.ifa_flags)
            let isLoopback = flags & Int(IFF_LOOPBACK) != 0
            guard flags & Int(IFF_UP) != 0, isLoopback || flags & Int(IFF_MULTICAST) != 0,
                  let sa = unsafe entry.pointee.ifa_addr, unsafe sa.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            let address = unsafe sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { unsafe $0.pointee.sin_addr.s_addr }
            let index = unsafe if_nametoindex(entry.pointee.ifa_name)
            guard index != 0 else { continue }
            result.append(Interface(index: index, address: address, isLoopback: isLoopback))
        }
        return result
    }

    /// Indexes of the loopback interface and of all others.
    static func all() -> Set<UInt32> { Set(active().map(\.index)) }

    /// Indexes of the loopback interface and of the one that packets for `group` leave on. The others are
    /// left out: with Wi-Fi and Ethernet on one network, each packet would be heard twice.
    static func loopbackAndSending(to group: in_addr) -> Set<UInt32> {
        let interfaces = active()
        var result = Set(interfaces.filter(\.isLoopback).map(\.index))
        if let source = sourceAddress(to: group) {
            result.formUnion(interfaces.filter { $0.address == source }.map(\.index))
        } else {
            #if canImport(Darwin)
            // Without a route macOS sends multicast on its first interface.
            if let first = interfaces.first(where: { !$0.isLoopback }) { result.insert(first.index) }
            #endif
        }
        return result
    }

    /// The address that the kernel would send from to `group`, or `nil` without a route. Connecting a UDP
    /// socket sends nothing.
    private static func sourceAddress(to group: in_addr) -> in_addr_t? {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var target = sockaddr_in()
        #if canImport(Darwin)
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = UInt16(9).bigEndian // Any port will do.
        target.sin_addr = group
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard unsafe withSockAddr(&target, { unsafe connect(fd, $0, size) }) == 0 else { return nil }
        var own = sockaddr_in()
        var length = size
        guard unsafe withMutableSockAddr(&own, { unsafe getsockname(fd, $0, &length) }) == 0,
              own.sin_addr.s_addr != 0 else { return nil }
        return own.sin_addr.s_addr
    }
}

/// The interfaces on which one socket is in one IPv4 multicast group.
struct MulticastMembership {
    let group: in_addr
    private(set) var interfaces: Set<UInt32> = []

    /// - Returns: `nil` if `group` is not a multicast address (224.0.0.0/4, RFC 1112 §4).
    init?(group text: String) {
        var address = in_addr()
        guard unsafe inet_pton(AF_INET, text, &address) == 1,
              UInt32(bigEndian: address.s_addr) & 0xF000_0000 == 0xE000_0000 else { return nil }
        group = address
    }

    /// Leaves the group on interfaces that are not in `wanted` and joins it on those that are new.
    /// One that cannot be joined is tried again at the next call.
    /// - Returns: Whether anything changed.
    @discardableResult
    mutating func update(on fd: Int32, wanted: Set<UInt32>) -> Bool {
        let before = interfaces
        for index in interfaces.subtracting(wanted) {
            // Fails if the interface is gone, and the membership with it.
            _ = change(MCAST_LEAVE_GROUP, on: fd, interface: index)
            interfaces.remove(index)
        }
        // Lowest first: those are the built-in ones, and Linux allows a socket only 20 memberships.
        for index in wanted.subtracting(interfaces).sorted()
        where change(MCAST_JOIN_GROUP, on: fd, interface: index) || errno == EADDRINUSE {
            interfaces.insert(index)
        }
        return interfaces != before
    }

    /// The protocol-independent options of RFC 3678 §5.1, which name the interface by its index. The older
    /// `ip_mreq` names it by its address, and then a group cannot be left once the address is gone.
    private func change(_ option: Int32, on fd: Int32, interface: UInt32) -> Bool {
        var request = group_req()
        request.gr_interface = interface
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = group
        #if canImport(Darwin)
        unsafe withUnsafeMutableBytes(of: &request.gr_group) { target in
            unsafe withUnsafeBytes(of: address) { unsafe target.copyMemory(from: $0) }
        }
        #else
        withUnsafeMutableBytes(of: &request.gr_group) { target in
            withUnsafeBytes(of: address) { unsafe target.copyMemory(from: $0) }
        }
        #endif
        return unsafe setsockopt(fd, Int32(IPPROTO_IP), option, &request, socklen_t(MemoryLayout<group_req>.size)) == 0
    }
}
#endif
