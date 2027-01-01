#if os(Linux)
import Foundation
import Glibc

/// Linux implementation of platform services.
public enum LinuxPlatformServices: PlatformServices {

    // MARK: - Platform Constants

    public static var objectTypeErrno: Int32 { EIO }  // EFTYPE doesn't exist on Linux

    public static var xpcAvailable: Bool { false }

    internal static var terminalEchoAndCanonicalMask: UInt32 { UInt32(ECHO | ICANON) }

    // MARK: - Device Creation

    public static func createRawEthernetDevice(
        interface: String,
        promiscuous: Bool,
        enableSNAPFilter: Bool
    ) throws -> any RawEthernetIO {
        return try AFPacketDevice(
            interfaceName: interface,
            promiscuous: promiscuous,
            enableSNAPFilter: enableSNAPFilter
        )
    }

    public static func openIPv4Device(interface: String) throws -> any RawEthernetIO & IPv4FilteringDevice {
        let device = try AFPacketDevice(interfaceName: interface, promiscuous: false, enableSNAPFilter: false)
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

    /// Reads the default routes of `/proc/net/route`. The lowest metric wins.
    public static func ipv4Router(on interface: String) -> UInt32? {
        guard let contents = try? String(contentsOfFile: "/proc/net/route", encoding: .utf8) else { return nil }
        return ipv4Router(on: interface, inRoutes: contents)
    }

    static func ipv4Router(on interface: String, inRoutes table: String) -> UInt32? {
        // Iface Destination Gateway Flags RefCnt Use Metric Mask. The addresses are the numbers that the
        // network byte order makes on this computer.
        let routes = table.split(separator: "\n").dropFirst().compactMap { line -> (metric: Int, router: UInt32)? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            // RTF_UP and RTF_GATEWAY.
            guard fields.count >= 8, fields[0] == interface, fields[1] == "00000000", fields[7] == "00000000",
                  let flags = UInt32(fields[3], radix: 16), flags & 3 == 3,
                  let gateway = UInt32(fields[2], radix: 16), let metric = Int(fields[6]) else { return nil }
            return (metric, UInt32(bigEndian: gateway))
        }
        return routes.min { $0.metric < $1.metric }?.router
    }

    /// Get the MAC address for the specified network interface.
    /// Reads from /sys/class/net/<interface>/address.
    public static func macAddress(for interface: String) throws -> [UInt8] {
        // Prevent path traversal via crafted interface names
        guard !interface.isEmpty,
              interface != ".",
              interface != "..",
              !interface.contains("/"),
              !interface.contains("\0"),
              !interface.contains("..") else {
            throw PlatformNetworkingError.interfaceNotFound(interface)
        }
        let path = "/sys/class/net/\(interface)/address"
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw PlatformNetworkingError.interfaceNotFound(interface)
        }
        let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":")
        guard parts.count == 6 else {
            throw PlatformNetworkingError.invalidMACLength(parts.count)
        }
        var bytes: [UInt8] = []
        for part in parts {
            guard let byte = UInt8(part, radix: 16) else {
                throw PlatformNetworkingError.invalidMACFormat
            }
            bytes.append(byte)
        }
        return bytes
    }

    /// Get the interface used by the system's default route.
    /// Reads from /proc/net/route - default route has destination "00000000", mask "00000000", and RTF_UP flag.
    public static func defaultRouteInterface() -> String? {
        guard let contents = try? String(contentsOfFile: "/proc/net/route", encoding: .utf8) else {
            return nil
        }

        // Format: Iface Destination Gateway Flags RefCnt Use Metric Mask MTU Window IRTT
        // Default route has Destination = 00000000, Mask = 00000000, Flags & RTF_UP (0x1) != 0
        for line in contents.split(separator: "\n").dropFirst() {  // skip header
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            if fields.count >= 8,
               fields[1] == "00000000",
               fields[7] == "00000000",
               let flags = UInt32(fields[3], radix: 16),
               (flags & 0x0001) != 0 {
                return String(fields[0])
            }
        }
        return nil
    }

    /// The Ethernet and Wi-Fi interfaces that are up, under any name, such as `eth0`, `wlan0`, `br0` or `tap0`.
    ///
    /// Left out are interfaces without Ethernet frames (a VPN tunnel), those that belong to a bridge or bond, because
    /// the bridge or bond is the one to use, and the private networks that Docker makes for containers.
    public static func activeEthernetInterfaces() -> [String] { activeEthernetInterfaces(in: "/sys/class/net") }

    /// - Parameter folder: Laid out as `/sys/class/net`, which has one folder for each interface.
    static func activeEthernetInterfaces(in folder: String) -> [String] {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: folder) else { return [] }
        return names.filter { name in
            func value(_ file: String) -> String? {
                (try? String(contentsOfFile: "\(folder)/\(name)/\(file)", encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // ARPHRD_ETHER in <linux/if_arp.h>. A VPN has another number, and so has the loopback interface.
            guard value("type") == "1", ["up", "unknown"].contains(value("operstate")) else { return false }
            let isPart = ["brport", "bonding_slave"].contains { files.fileExists(atPath: "\(folder)/\(name)/\($0)") }
            // A bridge with its own name is Docker's if only containers are connected to it, and not, for example,
            // a network card or a virtual Mac.
            let ports = (try? files.contentsOfDirectory(atPath: "\(folder)/\(name)/brif")) ?? []
            return !isPart && !isMadeByDocker(name) && (ports.isEmpty || !ports.allSatisfy(isMadeByDocker))
        }.sorted()
    }

    /// Docker names its networks `docker0`, or `br-` and 12 digits of the network's id, and a container's end of one
    /// `veth` and 7 digits.
    private static func isMadeByDocker(_ name: String) -> Bool {
        func hasID(after prefix: String, digits: Int) -> Bool {
            let id = name.dropFirst(prefix.count)
            return name.hasPrefix(prefix) && id.count == digits && id.allSatisfy(\.isHexDigit)
        }
        return name == "docker0" || hasID(after: "br-", digits: 12) || hasID(after: "veth", digits: 7)
    }
}
#endif
