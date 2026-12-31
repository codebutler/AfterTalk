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

    // MARK: - Network Interface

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

    /// List active Ethernet and Wi-Fi interfaces (`eth*`, `en*`, `wl*`), and the one of the default route
    /// under any name, such as a bridge, unless it is a tunnel without Ethernet frames.
    public static func activeEthernetInterfaces() -> [String] {
        let sysNetPath = "/sys/class/net"
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: sysNetPath) else {
            return []
        }
        let defaultRoute = defaultRouteInterface()
        return contents.filter { name in
            // Skip loopback
            if name == "lo" { return false }
            // Include common Ethernet naming patterns
            if name.hasPrefix("eth") || name.hasPrefix("ens") ||
               name.hasPrefix("enp") || name.hasPrefix("eno") ||
               name.hasPrefix("en") || name.hasPrefix("wl") || name == defaultRoute {
                // ARPHRD_ETHER in <linux/if_arp.h>. A VPN has another number.
                let type = try? String(contentsOfFile: "\(sysNetPath)/\(name)/type", encoding: .utf8)
                guard type?.trimmingCharacters(in: .whitespacesAndNewlines) == "1" else { return false }
                // Verify it's actually up by checking operstate
                let operstatePath = "\(sysNetPath)/\(name)/operstate"
                if let operstate = try? String(contentsOfFile: operstatePath, encoding: .utf8) {
                    let state = operstate.trimmingCharacters(in: .whitespacesAndNewlines)
                    return state == "up" || state == "unknown"
                }
            }
            return false
        }.sorted()
    }
}
#endif
