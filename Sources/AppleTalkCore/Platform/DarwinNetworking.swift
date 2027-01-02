#if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
import Foundation
import Darwin
import SystemConfiguration

/// macOS/Darwin implementation of platform services.
public enum DarwinPlatformServices: PlatformServices {

    // MARK: - Platform Constants

    public static var objectTypeErrno: Int32 { EFTYPE }

    public static var xpcAvailable: Bool { true }

    internal static var terminalEchoAndCanonicalMask: UInt { UInt(ECHO | ICANON) }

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

    public static func openIPv4Device(interface: String) throws -> any RawEthernetIO & IPv4FilteringDevice {
        let device = try BPFDevice(interfaceName: interface, promiscuous: false, enableSNAPFilter: false)
        do {
            try device.setFilter(IPv4FrameFilter(addresses: []))
        } catch {
            device.close()
            throw error
        }
        return device
    }

    // MARK: - Network Interface

    public static func ipv4Address(of interface: String) -> InterfaceIPv4Address? { .first(of: interface) }

    /// Each network service keeps its router under `State:/Network/Service/<ID>/IPv4`, with the interface it uses.
    public static func ipv4Router(on interface: String) -> UInt32? {
        guard let store = SCDynamicStoreCreate(nil, "AfterTalk" as CFString, nil, nil) else { return nil }
        let pattern = "State:/Network/Service/[^/]+/IPv4" as CFString
        let keys = SCDynamicStoreCopyKeyList(store, pattern) as? [String] ?? []
        for key in keys.sorted() {
            guard let service = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any],
                  service["InterfaceName"] as? String == interface, let router = service["Router"] as? String
            else { continue }
            var address = in_addr()
            guard unsafe inet_pton(AF_INET, router, &address) == 1 else { continue }
            return UInt32(bigEndian: address.s_addr)
        }
        return nil
    }

    /// Get the MAC address for the specified network interface.
    /// Uses getifaddrs() and AF_LINK socket family with sockaddr_dl.
    public static func macAddress(for interface: String) throws -> [UInt8] {
        var ifaddrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard unsafe getifaddrs(&ifaddrsPointer) == 0, let first = unsafe ifaddrsPointer else {
            throw PlatformNetworkingError.failedToQueryInterfaces
        }
        defer { unsafe freeifaddrs(ifaddrsPointer) }

        var current = unsafe first
        while true {
            let name = unsafe String(cString: current.pointee.ifa_name)
            if name == interface,
               let addr = unsafe current.pointee.ifa_addr,
               unsafe addr.pointee.sa_family == UInt8(AF_LINK) {
                let rawAddr = UnsafeRawPointer(addr)
                // `getifaddrs` returns `sockaddr *` (1-byte aligned in C); use unaligned load.
                let sdl = unsafe rawAddr.loadUnaligned(as: sockaddr_dl.self)
                let length = Int(sdl.sdl_alen)
                guard length == 6 else {
                    throw PlatformNetworkingError.invalidMACLength(length)
                }
                guard let dataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) else {
                    throw PlatformNetworkingError.failedToQueryInterfaces
                }
                let addressStart = dataOffset + Int(sdl.sdl_nlen)
                let totalLen = Int(sdl.sdl_len)
                guard addressStart >= dataOffset, addressStart + length <= totalLen else {
                    throw PlatformNetworkingError.invalidMACLength(length)
                }
                let base = unsafe rawAddr.assumingMemoryBound(to: UInt8.self)
                return (0..<length).map { index in
                    unsafe base[addressStart + index]
                }
            }
            guard let next = unsafe current.pointee.ifa_next else { break }
            unsafe current = next
        }
        throw PlatformNetworkingError.interfaceNotFound(interface)
    }

    /// Get the interface used by the system's default route.
    /// Uses SystemConfiguration framework to query network state.
    public static func defaultRouteInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "AfterTalk" as CFString, nil, nil) else {
            return nil
        }

        // State:/Network/Global/IPv4 contains PrimaryInterface
        guard let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let primaryInterface = global["PrimaryInterface"] as? String else {
            return nil
        }

        return primaryInterface
    }

    /// List active Ethernet/Wi-Fi and virtual Ethernet interfaces (en*, vmenet*).
    /// Filters physical `en*` interfaces to real Ethernet/Wi-Fi interfaces with an active link
    /// (excluding cable-less Thunderbolt-bridge members), while always keeping UP+RUNNING `vmenet*`.
    public static func activeEthernetInterfaces() -> [String] {
        var ifaddrsPointer: UnsafeMutablePointer<ifaddrs>?
        guard unsafe getifaddrs(&ifaddrsPointer) == 0, let first = unsafe ifaddrsPointer else {
            return []
        }
        defer { unsafe freeifaddrs(ifaddrsPointer) }

        let knownTypes = scInterfaceTypes()
        var interfaces: Set<String> = []
        var current: UnsafeMutablePointer<ifaddrs>? = unsafe first
        while let ifaddr = unsafe current {
            let flags = unsafe ifaddr.pointee.ifa_flags
            let isUp = (flags & UInt32(IFF_UP)) != 0
            let isRunning = (flags & UInt32(IFF_RUNNING)) != 0
            let isLoopback = (flags & UInt32(IFF_LOOPBACK)) != 0

            if isUp && isRunning && !isLoopback {
                let name = unsafe String(cString: ifaddr.pointee.ifa_name)
                if let addr = unsafe ifaddr.pointee.ifa_addr,
                   unsafe addr.pointee.sa_family == UInt8(AF_LINK) {
                    if name.hasPrefix("vmenet") {
                        interfaces.insert(name)
                    } else if name.hasPrefix("en") {
                        if isLinkActiveEthernetOrWiFi(name: name, knownTypes: knownTypes) {
                            interfaces.insert(name)
                        }
                    }
                }
            }
            unsafe current = ifaddr.pointee.ifa_next
        }
        return interfaces.sorted()
    }

    private static func scInterfaceTypes() -> [String: String] {
        var map: [String: String] = [:]
        guard let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else {
            return map
        }
        for iface in list {
            guard let bsd = SCNetworkInterfaceGetBSDName(iface) as String?,
                  let kind = SCNetworkInterfaceGetInterfaceType(iface) as String? else {
                continue
            }
            map[bsd] = kind
        }
        return map
    }

    private static func isLinkActiveEthernetOrWiFi(name: String, knownTypes: [String: String]) -> Bool {
        // Filter out non-Ethernet/Wi-Fi SCNetworkInterface types when known (e.g., FireWire, WWAN)
        if let kind = knownTypes[name] {
            let ethType = kSCNetworkInterfaceTypeEthernet as String
            let wifiType = kSCNetworkInterfaceTypeIEEE80211 as String
            if kind != ethType && kind != wifiType {
                return false
            }
        }
        // Check physical link status via SIOCGIFMEDIA (IFM_AVALID | IFM_ACTIVE).
        // Drops cable-less Thunderbolt/USB Ethernet ports that stay UP+RUNNING in macOS.
        let sock = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return true }
        defer { Darwin.close(sock) }

        var ifmr = unsafe ifmediareq()
        unsafe withCStringCompat(name) { cName in
            unsafe withUnsafeMutableBytes(of: &ifmr.ifm_name) { buf in
                let maxLen = buf.count - 1
                var i = 0
                while i < maxLen && (unsafe cName[i]) != 0 {
                    unsafe buf[i] = UInt8(bitPattern: cName[i])
                    i += 1
                }
                unsafe buf[i] = 0
            }
        }
        // SIOCGIFMEDIA = _IOWR('i', 56, struct ifmediareq) = 0xC02C6938 on 64-bit Darwin
        let siocgifmedia: UInt = 0xC02C6938
        if unsafe Darwin.ioctl(sock, siocgifmedia, &ifmr) == 0 {
            let ifmAvalid: Int32 = 0x00000001
            let ifmActive: Int32 = 0x00000002
            let status = unsafe ifmr.ifm_status
            if (status & ifmAvalid) != 0 {
                return (status & ifmActive) != 0
            }
        }
        return true
    }
}

/// Reports when a network interface of this Mac appears, disappears or changes its link status.
///
/// It watches these `SCDynamicStore` keys: `State:/Network/Interface`, `State:/Network/Global/IPv4` and
/// `State:/Network/Interface/.*/Link`.
///
/// `Sendable` without a check: `SCDynamicStore` is an Apple class, and everything that changes is only used on `queue`.
public final class DarwinNetworkInterfaceMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.aftertalk.network-monitor")
    /// Set on `queue`, to tell whether the code runs on it.
    private let queueKey = DispatchSpecificKey<Bool>()
    private let onChange: @Sendable () -> Void
    private var store: SCDynamicStore?
    private var pendingDebounce: DispatchWorkItem?

    public init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        queue.setSpecific(key: queueKey, value: true)
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, self.store == nil else { return }
            var context = unsafe SCDynamicStoreContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )
            guard let scStore = unsafe SCDynamicStoreCreate(
                nil,
                "AfterTalk.NetworkInterfaceMonitor" as CFString,
                { _, _, info in
                    guard let info = unsafe info else { return }
                    let monitor = unsafe Unmanaged<DarwinNetworkInterfaceMonitor>.fromOpaque(info).takeUnretainedValue()
                    monitor.scheduleNotification()
                },
                &context
            ) else {
                return
            }

            let keys = [
                "State:/Network/Interface" as CFString,
                "State:/Network/Global/IPv4" as CFString,
            ] as CFArray
            let patterns = [
                "State:/Network/Interface/.*/Link" as CFString,
            ] as CFArray

            SCDynamicStoreSetNotificationKeys(scStore, keys, patterns)
            SCDynamicStoreSetDispatchQueue(scStore, self.queue)
            self.store = scStore
        }
    }

    public func stop() {
        // Work on `queue` can hold the last reference, so that `deinit` runs there. Waiting for the
        // queue on itself ends the program.
        if DispatchQueue.getSpecific(key: queueKey) == true {
            tearDown()
        } else {
            queue.sync { tearDown() }
        }
    }

    /// Runs on `queue`.
    private func tearDown() {
        pendingDebounce?.cancel()
        pendingDebounce = nil
        if let scStore = store {
            SCDynamicStoreSetDispatchQueue(scStore, nil)
            store = nil
        }
    }

    private func scheduleNotification() {
        pendingDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onChange()
        }
        pendingDebounce = work
        queue.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
    }

    deinit {
        stop()
    }
}
#endif
