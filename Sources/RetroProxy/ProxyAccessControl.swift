// ProxyAccessControl.swift
// RetroProxy
//
// Decides which clients may use the HTTP proxy and which destinations it connects to.
// The proxy listens on the LAN and runs with the user's network position, so without these
// checks any device could reach services meant only for this computer.

import Foundation

#if !os(WASI)
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Classification of numeric IP addresses for ``RetroHTTPProxyServer``.
enum ProxyAddressRules {
    /// Raw address bytes in network order (4 for IPv4, 16 for IPv6), with IPv4 addresses
    /// embedded in IPv6 (`::ffff:0:0/96`, the deprecated `::/96`, and NAT64 `64:ff9b::/96`,
    /// RFC 4291 §2.5.5 and RFC 6052 §2.1) reduced to their 4 bytes.
    static func bytes(of address: SocketAddress) -> [UInt8]? {
        switch address {
        case .v4(let v4):
            return withUnsafeBytes(of: v4.address.sin_addr) { Array($0) }
        case .v6(let v6):
            let raw = withUnsafeBytes(of: v6.address.sin6_addr) { Array($0) }
            let embeddingPrefixes: [[UInt8]] = [
                Array(repeating: 0, count: 10) + [0xFF, 0xFF],
                Array(repeating: 0, count: 12),
                [0x00, 0x64, 0xFF, 0x9B] + Array(repeating: 0, count: 8),
            ]
            // `::` and `::1` lie in `::/96` but are not IPv4 addresses.
            let isUnspecifiedOrLoopback = raw.dropLast().allSatisfy { $0 == 0 } && raw[15] <= 1
            if !isUnspecifiedOrLoopback, embeddingPrefixes.contains(where: { raw.starts(with: $0) }) {
                return Array(raw.suffix(4))
            }
            return raw
        case .unixDomainSocket:
            return nil
        }
    }

    /// Loopback, unspecified, link-local, multicast and reserved addresses: never the address
    /// of a web server on the network (RFC 6890, RFC 4291 §2.4). Link-local includes the
    /// `169.254.169.254` metadata service of cloud hosts.
    static func isNonRoutable(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 {
            return bytes[0] == 127 || bytes[0] == 0 || (bytes[0] == 169 && bytes[1] == 254) || bytes[0] >= 224
        }
        guard bytes.count == 16 else { return false }
        let isUnspecifiedOrLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] <= 1
        return isUnspecifiedOrLoopback || bytes[0] == 0xFF || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)
    }

    /// RFC 1918 and RFC 4193 private addresses.
    static func isPrivate(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 {
            return bytes[0] == 10 || (bytes[0] == 172 && bytes[1] & 0xF0 == 16) || (bytes[0] == 192 && bytes[1] == 168)
        }
        return bytes.count == 16 && bytes[0] & 0xFE == 0xFC
    }

    /// The addresses, with their netmasks, of this computer's network interfaces.
    static func localInterfaces() -> [(address: [UInt8], netmask: [UInt8]?)] {
        ((try? System.enumerateDevices()) ?? []).compactMap { device in
            guard let address = device.address.flatMap(bytes(of:)) else { return nil }
            // The mask is a pattern, not an address, so no embedded-IPv4 reduction applies.
            let mask: [UInt8]? = switch device.netmask {
            case .v4(let v4): withUnsafeBytes(of: v4.address.sin_addr) { Array($0) }
            case .v6(let v6): withUnsafeBytes(of: v6.address.sin6_addr) { Array($0) }
            default: nil
            }
            return (address, mask)
        }
    }

    /// `true` for this computer itself, private addresses, and hosts on a directly attached
    /// network (some LANs use public addresses).
    static func isLocalClient(_ address: SocketAddress) -> Bool {
        guard let client = bytes(of: address) else { return true }
        if isNonRoutable(client) || isPrivate(client) { return true }
        return localInterfaces().contains { interface in
            guard interface.address.count == client.count else { return false }
            if interface.address == client { return true }
            guard let mask = interface.netmask, mask.count == client.count, mask.contains(where: { $0 != 0 }) else {
                return false
            }
            return zip(zip(interface.address, client), mask).allSatisfy { ($0.0 ^ $0.1) & $1 == 0 }
        }
    }
}

/// Destination rules for one upstream connection.
struct UpstreamAccess: Sendable {
    /// Why an address may not be connected to.
    enum Refusal: Sendable, Equatable {
        /// The proxy's own listener.
        case proxyItself
        /// Loopback, link-local, or another address of this computer.
        case localAddress
    }

    /// ``RetroHTTPProxyConfiguration/allowLocalDestinations``.
    let allowLocalDestinations: Bool
    /// The proxy's own listening port.
    let proxyPort: UInt16

    /// Checks a numeric address, as resolved or as connected to.
    func refusal(for address: SocketAddress) -> Refusal? {
        guard let bytes = ProxyAddressRules.bytes(of: address) else { return .localAddress }
        let nonRoutable = ProxyAddressRules.isNonRoutable(bytes)
        let isThisComputer = nonRoutable || ProxyAddressRules.localInterfaces().contains { $0.address == bytes }
        if isThisComputer, address.port == Int(proxyPort) { return .proxyItself }
        return isThisComputer && !allowLocalDestinations ? .localAddress : nil
    }
}

/// Resolver for `ClientBootstrap` that offers only permitted addresses.
///
/// The connection is made to exactly the addresses checked here, so neither a name that points
/// to `127.0.0.1` nor one whose answer changes between check and use (DNS rebinding) gets
/// through. Happy Eyeballs (RFC 8305) still chooses among the remaining addresses.
final class PermittedAddressResolver: Resolver, @unchecked Sendable {
    private let access: UpstreamAccess
    private let v4: EventLoopPromise<[SocketAddress]>
    private let v6: EventLoopPromise<[SocketAddress]>
    private let lock = NSLock()
    /// Guarded by `lock`.
    private var refused: UpstreamAccess.Refusal?

    init(access: UpstreamAccess, eventLoop: any EventLoop) {
        self.access = access
        self.v4 = eventLoop.makePromise()
        self.v6 = eventLoop.makePromise()
    }

    /// Set when an address of the host was left out.
    var refusal: UpstreamAccess.Refusal? {
        lock.withLock { refused }
    }

    func initiateAQuery(host: String, port: Int) -> EventLoopFuture<[SocketAddress]> {
        v4.futureResult
    }

    /// Happy Eyeballs asks for the AAAA records first; one lookup answers both queries.
    func initiateAAAAQuery(host: String, port: Int) -> EventLoopFuture<[SocketAddress]> {
        // `getaddrinfo` blocks, so it must not run on the event loop.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var allowed4: [SocketAddress] = []
            var allowed6: [SocketAddress] = []
            for address in Self.lookUp(host: host, port: port) {
                if let refusal = access.refusal(for: address) {
                    lock.withLock { refused = refused == .proxyItself ? .proxyItself : refusal }
                } else if case .v4 = address {
                    allowed4.append(address)
                } else {
                    allowed6.append(address)
                }
            }
            v6.succeed(allowed6)
            v4.succeed(allowed4)
        }
        return v6.futureResult
    }

    func cancelQueries() {}

    private static func lookUp(host: String, port: Int) -> [SocketAddress] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_protocol = Int32(IPPROTO_TCP)
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        var addresses: [SocketAddress] = []
        var next = list
        while let info = next?.pointee {
            next = info.ai_next
            guard let raw = UnsafeRawPointer(info.ai_addr) else { continue }
            if info.ai_family == AF_INET {
                addresses.append(SocketAddress(raw.loadUnaligned(as: sockaddr_in.self), host: host))
            } else if info.ai_family == AF_INET6 {
                addresses.append(SocketAddress(raw.loadUnaligned(as: sockaddr_in6.self), host: host))
            }
        }
        return addresses
    }
}
#endif
