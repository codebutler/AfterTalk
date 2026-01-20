#if os(Linux)
import Foundation
import Glibc

/// Linux implementation of platform services.
public enum LinuxPlatformServices: PlatformServices {

    // MARK: - Platform Constants

    public static var objectTypeErrno: Int32 { EIO }  // EFTYPE doesn't exist on Linux

    public static var xpcAvailable: Bool { false }

    // MARK: - Terminal

    public static func disableTerminalEcho(_ settings: inout termios) {
        settings.c_lflag &= ~UInt32(ECHO | ICANON)
    }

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

    /// List active Ethernet interfaces (eth*, ens*, enp*, eno*).
    public static func activeEthernetInterfaces() -> [String] {
        let sysNetPath = "/sys/class/net"
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: sysNetPath) else {
            return []
        }
        return contents.filter { name in
            // Skip loopback
            if name == "lo" { return false }
            // Include common Ethernet naming patterns
            if name.hasPrefix("eth") || name.hasPrefix("ens") ||
               name.hasPrefix("enp") || name.hasPrefix("eno") ||
               name.hasPrefix("en") {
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

// Legacy alias for backwards compatibility
public typealias LinuxNetworking = LinuxPlatformServices
#endif
