// OUIVendorLookup.swift
// AfterTalkClient
//
// Built-in IEEE 802 Organizationally Unique Identifier (OUI) vendor lookup for
// Apple, classic Macintosh Ethernet/LocalTalk bridge NICs, vintage printers, and
// common VM hypervisors. Zero external files, regexes, or Foundation dependencies;
// 100% WASI-safe and 32-bit `Int` safe.
//
// Authoritative reference:
// - IEEE 802.3 / IEEE Registration Authority MA-L (24-bit OUI) registry
// - IEEE 802 Universal/Local (U/L) bit (`byte0 & 0x02`) for locally administered MACs.

/// Pure-Swift built-in IEEE OUI vendor lookup tuned for Classic Macintosh & AppleTalk LANs.
///
/// Maps the first 3 octets (24-bit OUI) of a 48-bit Ethernet MAC address to its hardware
/// manufacturer name (e.g., Apple, Asante, Farallon, Dayna, Shiva, Sonic, Hewlett-Packard,
/// QEMU/KVM) and detects IEEE 802 locally administered addresses (`byte0 & 0x02 != 0`).
public enum OUIVendorLookup: Sendable {
    /// Curated 24-bit OUI (`(b0 << 16) | (b1 << 8) | b2`) -> human-readable vendor name table.
    private static let table: [UInt32: String] = [
        // MARK: Apple, Inc. (Classic 68k/PPC built-in Ethernet, AAUI, NuBus, AirPort, Mac)
        0x080007: "Apple",       // Classic Macintosh built-in Ethernet / EtherTalk NB / Quadra / Power Mac
        0x000502: "Apple",       // Classic Power Mac / PowerBook / iMac G3
        0x000A27: "Apple",       // Power Mac G4 / iBook / AirPort
        0x000A95: "Apple",       // Power Mac G4/G5 / PowerBook G4
        0x000393: "Apple",       // Power Mac G4 / iMac / PowerBook
        0x000D93: "Apple",       // Power Mac G5 / iBook G4
        0x001124: "Apple",
        0x001451: "Apple",
        0x0016CB: "Apple",
        0x0017F2: "Apple",
        0x0019E3: "Apple",
        0x001B63: "Apple",
        0x001CB3: "Apple",
        0x001D4F: "Apple",
        0x001E52: "Apple",
        0x001EC2: "Apple",
        0x001F5B: "Apple",
        0x001FF3: "Apple",
        0x0021E9: "Apple",
        0x002241: "Apple",
        0x002312: "Apple",
        0x002332: "Apple",
        0x00236C: "Apple",
        0x0023DF: "Apple",
        0x002436: "Apple",
        0x002500: "Apple",
        0x00254B: "Apple",
        0x0025BC: "Apple",
        0x002608: "Apple",
        0x00264A: "Apple",
        0x0026B0: "Apple",
        0x0026BB: "Apple",
        0x003065: "Apple",       // iMac G3 / Power Mac G3 Blue & White / AirPort
        0x0050E4: "Apple",       // Power Mac G3/G4 / iBook Clamshell
        0x00A040: "Apple",       // Apple Network Server / PCI Macs

        // MARK: Classic Mac Ethernet, NuBus/PDS/CommSlot NICs & LocalTalk Bridges
        0x000094: "Asante",          // Asante MacCon / FriendlyNet / AsanteTalk bridge
        0x0000C5: "Farallon",        // Farallon EtherMac / EtherWave / iPrint LT
        0x008019: "Dayna",           // DaynaPORT / EtherPrint LocalTalk-to-Ethernet bridge
        0x0000A7: "Shiva",           // Shiva FastPath / EtherGate / LanRover
        0x004010: "Sonic Systems",   // Sonic EtherTwP / MicroBridge
        0x0020A6: "Focus Enhancements", // Focus EtherLAN
        0x000089: "Cayman / Kinetics",  // Kinetics FastPath
        0x00008F: "Cayman Systems",     // GatorBox AppleTalk router
        0x00001D: "Cabletron",
        0x000093: "Proteon",
        0x0000C0: "Western Digital / SMC",
        0x00006B: "MIPS / SGI",
        0x004005: "ANI / D-Link",
        0x006097: "3Com",
        0x0020AF: "3Com",
        0x006008: "3Com",
        0x00A024: "3Com",
        0x02608C: "3Com",
        0x00A0C9: "Intel",
        0x00AA00: "Intel",
        0x00E04C: "Realtek",
        0x00105A: "3Com",
        0x00C04F: "Dell",

        // MARK: Classic Network Printers, Routers & Unix Workstations
        0x080009: "Hewlett-Packard", // HP JetDirect / LaserJet / DeskWriter
        0x0060B0: "Hewlett-Packard", // HP JetDirect
        0x001083: "Hewlett-Packard",
        0x0030C1: "Hewlett-Packard",
        0x0000AA: "Xerox",
        0x000000: "Xerox",
        0x00000C: "Cisco",
        0x080020: "Sun Microsystems",
        0x08002B: "DEC",
        0x000048: "Epson",
        0x008077: "Brother",
        0x000085: "Canon",
        0x002000: "Lexmark",
        0x000400: "Lexmark",
        0x000074: "Ricoh",
        0x080011: "Tektronix",       // Tektronix Phaser AppleTalk printers
        0x000061: "Gateway",

        // MARK: Virtual Machines & Emulators (QEMU, UTM, SheepShaver, VMware, VirtualBox, Parallels)
        0x525400: "QEMU / KVM",      // QEMU / UTM Classic Mac VMs (e.g. Mac OS 9.2.2)
        0x000C29: "VMware",
        0x005056: "VMware",
        0x000569: "VMware",
        0x080027: "VirtualBox",
        0x001C42: "Parallels",
        0x00155D: "Hyper-V",
        0xB827EB: "Raspberry Pi",    // Netatalk / TashTalk / BlueSCSI Raspberry Pi hosts
        0xDC4A3E: "Hewlett-Packard",
        0xDCA632: "Raspberry Pi",
        0xE45F01: "Raspberry Pi",
        0x28CDC1: "Raspberry Pi",
    ]

    /// Parses a 48-bit MAC address string (`"AA:BB:CC:DD:EE:FF"`, `"AA-BB-CC-DD-EE-FF"`, or
    /// 12 contiguous hex digits) into its 6 octets, returning `nil` if malformed.
    public static func parseMACBytes(_ mac: String) -> [UInt8]? {
        var hexNibbles: [UInt8] = []
        hexNibbles.reserveCapacity(12)
        for byte in mac.utf8 {
            switch byte {
            case 0x30...0x39: hexNibbles.append(byte - 0x30)           // '0'...'9'
            case 0x41...0x46: hexNibbles.append(byte - 0x41 + 10)      // 'A'...'F'
            case 0x61...0x66: hexNibbles.append(byte - 0x61 + 10)      // 'a'...'f'
            case 0x3A, 0x2D, 0x2E, 0x20: continue                      // ':', '-', '.', ' '
            default: return nil
            }
        }
        guard hexNibbles.count == 12 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        for idx in 0..<6 {
            let hi = hexNibbles[idx * 2]
            let lo = hexNibbles[idx * 2 + 1]
            bytes.append((hi << 4) | lo)
        }
        return bytes
    }

    /// Formats 6 MAC address bytes into canonical uppercase colon-separated hex (`"00:05:02:1A:2B:3C"`).
    public static func formatMAC(_ bytes: [UInt8]) -> String? {
        guard bytes.count == 6 else { return nil }
        let digits: [UInt8] = Array("0123456789ABCDEF".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(17)
        for (i, b) in bytes.enumerated() {
            if i > 0 { out.append(0x3A) } // ':'
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Looks up the IEEE OUI hardware vendor for a 6-byte Ethernet MAC address.
    ///
    /// Returns `nil` for all-zero or broadcast MACs. Checks the built-in OUI table first
    /// (so well-known locally administered OUIs like QEMU's `52:54:00` and 3Com's `02:60:8C`
    /// resolve to their exact names), then falls back to `"Locally Administered"` when IEEE
    /// 802 U/L bit 1 (`bytes[0] & 0x02`) is set.
    public static func vendor(forMACBytes bytes: [UInt8]) -> String? {
        guard bytes.count == 6 else { return nil }
        let allZero = bytes.allSatisfy { $0 == 0x00 }
        let allFF = bytes.allSatisfy { $0 == 0xFF }
        guard !allZero && !allFF else { return nil }

        let oui = (UInt32(bytes[0]) << 16) | (UInt32(bytes[1]) << 8) | UInt32(bytes[2])
        if let matched = table[oui] {
            return matched
        }
        // IEEE 802.3 §3.2.3: bit 1 of first octet indicates a locally administered address (LAA),
        // used by macOS Virtualization.framework (`vmenet`), SheepShaver, and custom bridges.
        if (bytes[0] & 0x02) != 0 {
            return "Locally Administered"
        }
        return nil
    }

    /// Looks up the IEEE OUI vendor name from a formatted MAC address string.
    public static func vendor(forMAC mac: String) -> String? {
        guard let bytes = parseMACBytes(mac) else { return nil }
        return vendor(forMACBytes: bytes)
    }

    /// Formats a MAC address string with its OUI vendor suffix when known
    /// (e.g. `"08:00:07:12:34:56 (Apple)"`).
    public static func formattedMACWithVendor(_ mac: String) -> String {
        guard let bytes = parseMACBytes(mac),
              let canonical = formatMAC(bytes) else {
            return mac
        }
        if let vendor = vendor(forMACBytes: bytes) {
            return "\(canonical) (\(vendor))"
        }
        return canonical
    }
}
