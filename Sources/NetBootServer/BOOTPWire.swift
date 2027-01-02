// BOOTPWire.swift
// NetBootServer
//
// Pure-Swift, WASI-safe BOOTP / DHCP (RFC 951, RFC 2131, RFC 2132), Apple BSDP
// (Boot Service Discovery Protocol, `AAPLBSDPC`), and Classic NetBoot 1.0 (`macnc`)
// wire codec and ProxyDHCP / filtered BOOTP responder state machine.
//
// Authoritative Specifications:
// - RFC 951: Bootstrap Protocol (BOOTP), September 1985 (§3 packet format)
// - RFC 1542: Clarifications and Extensions for BOOTP, October 1993 (minimum 300B packet)
// - RFC 2131: Dynamic Host Configuration Protocol (DHCP), March 1997 (§2, §4.3.5 DHCPINFORM)
// - RFC 2132: DHCP Options and BOOTP Vendor Extensions, March 1997 (§2, §3, §8.4, §9)
// - Apple BSDP Specification (`BSDP.doc` / Darwin `bootp/bootplib/bsdp.h`) &
//   verified Classic Mac OS 9.2.2 `Startup Disk 9.2.6` (`FUN_1001a174`, `FUN_1001a278`,
//   `FUN_1001b5d4`, `FUN_1001b7cc`):
//   Vendor Class `AAPLBSDPC/<arch>/<sys-id>`, Option 43 sub-options 1–11, 128–130,
//   32-bit `bsdp_image_id` layout, ProxyDHCP (`yiaddr == 0.0.0.0`) coexistence,
//   and complete-sub-option boundary chunking for >255B Option 43 replies.
// - Classic Apple NetBoot 1.0 (`macnc`) & Classic Mac OS 9 BSDP (`kind == 0`) verified
//   against `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf`: `FUN_0020c788` `TakeApartFilenameTags`,
//   `FUN_0020c980` DHCP/BSDP tag parser, `FUN_0020d234` `/chosen` reader) and
//   `NetBoot Desktop Admin 1.2` (`.CopyAFPPath @ 0x100795e8`, `.DecodeDHCP_Tags @ 0x1007980c`,
//   reference BOOTP packet `@ 0xB0CF0`):
//   Top-level DHCP options `230–239` (`0xE6–0xEF`, NEVER nested in Option 43) and
//   binary `AFPImagePath` wire layout (`[4B IP][2B Port][1B volLen][volName][4B dirID][1B 0x02][1B pathLen][NUL-sep path]`).

public import Foundation
public import Utilities

// MARK: - NetBoot 1.0 Options of a Packet

extension BOOTPPacket {
    /// Return the payload of a top-level Classic Mac NetBoot (`macnc`) DHCP option `230–239` (`0xE6–0xEF`),
    /// per `Mac OS ROM 9.6.1` (`FUN_0020c980`) and `NetBoot Desktop Admin 1.2` (`DecodeDHCP_Tags @ 0x1007980c`).
    public func optionValue(_ tag: MacNCTag) -> Data? {
        optionValue(tag.rawValue)
    }

    /// Decoded top-level Classic Mac NetBoot (`macnc`) DHCP options `230–239` (`0xE6–0xEF`) from this packet.
    public var macNCOptions: MacNCOptions {
        MacNCOptions.parse(from: options)
    }
}

// MARK: - Apple BSDP (Boot Service Discovery Protocol, AAPLBSDPC)

/// Apple BSDP Option 43 sub-option tag codes (Apple `BSDP.doc` / Darwin `bootp/bootplib/bsdp.h`).
public enum BSDPTag: UInt8, Sendable, Equatable {
    /// BSDP Message Type (1B: `1` = LIST, `2` = SELECT, `3` = FAILED).
    case messageType = 1
    /// BSDP Protocol Version (2B BE: `0x0101` = v1.1, `0x0100` = v1.0).
    case version = 2
    /// BSDP Server Identifier (4B IPv4).
    case serverIdentifier = 3
    /// BSDP Server Priority (2B BE `0...65535`, higher preferred).
    case serverPriority = 4
    /// Optional client unicast reply port (2B BE; overrides UDP port 68 when non-zero).
    case replyPort = 5
    /// Optional external Boot Image List path (ASCII).
    case bootImageListPath = 6
    /// Server's default boot image identifier (4B BE ``BSDPImageID``).
    case defaultBootImageID = 7
    /// Client's requested / server's confirmed boot image identifier (4B BE ``BSDPImageID``).
    case selectedBootImageID = 8
    /// Concatenated list of available boot images (`[4B BE imageID][1B nameLen][name bytes]`).
    case bootImageList = 9
    /// Presence indicator (0B) sent by clients running NetBoot 1.x firmware.
    case netBoot1Firmware = 10
    /// Client-supplied filter of acceptable 2-byte image attribute masks (`[attrByte, 0x00]`).
    case bootImageAttributesFilterList = 11
    /// Server-supplied AFP/NFS URL for mounting the writable shadow volume (ASCII).
    case shadowMountPath = 128
    /// Server-supplied relative path to this client's writable shadow image file (ASCII).
    case shadowFilePath = 129
    /// Server-assigned machine name for the booting Mac (ASCII).
    case machineName = 130
}

/// BSDP sub-option 1 Message Type values (Apple `BSDP.doc` / `bsdp.h`).
public enum BSDPMessageType: UInt8, Sendable, Equatable {
    /// Client requests available images; server replies with image list & priority.
    case list = 1
    /// Client selects a specific image ID; server replies with booter, root path, and shadow info.
    case select = 2
    /// Server reports that image selection or provisioning failed.
    case failed = 3
}

/// Operating system kind encoded in bits `30..24` (low 7 bits of MSB) of ``BSDPImageID`` (Apple `bsdp.h`).
public enum BSDPImageKind: UInt8, Sendable, Equatable, CaseIterable {
    /// Classic Mac OS 9 / Mac OS 8.6 NetBoot image (`kind = 0`).
    case macOS9 = 0
    /// Mac OS X Client NetBoot image (`kind = 1`).
    case macOSX = 1
    /// Mac OS X Server NetBoot image (`kind = 2`).
    case macOSXServer = 2
    /// Apple Hardware Diagnostics image (`kind = 3`).
    case diagnostics = 3

    /// Human-readable label for CLI and Platinum GUI tables.
    public var displayName: String {
        switch self {
        case .macOS9: return "Mac OS 9"
        case .macOSX: return "Mac OS X"
        case .macOSXServer: return "Mac OS X Server"
        case .diagnostics: return "Diagnostics"
        }
    }
}

/// 32-bit Apple BSDP Boot Image Identifier (`bsdp_image_id_t`, Apple `BSDP.doc` / `bsdp.h`).
///
/// Big-endian wire layout (4 bytes):
/// ```
///  Bit 31       Bits 30..24    Bits 23..16   Bits 15..0
/// +-----------+--------------+-------------+-------------------+
/// | isInstall | kind (7-bit) | reserved(0) | index (1..65535)  |
/// +-----------+--------------+-------------+-------------------+
/// ```
/// - `index` `1...4095` (`0x0001...0x0FFF`): server-local image index
/// - `index` `4096...65535` (`0x1000...0xFFFF`): globally unique load-balanced image index
public struct BSDPImageID: Sendable, Hashable, Equatable, CustomStringConvertible {
    /// Raw 32-bit big-endian identifier value.
    public let rawValue: UInt32

    /// Create from a raw 32-bit wire identifier.
    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    /// Construct a BSDP image ID from its structured bitfields (Apple `bsdp.h`).
    ///
    /// - Parameters:
    ///   - index: 16-bit image index (`1...4095` local, `4096...65535` global).
    ///   - kind: OS image kind (`.macOS9` = `0` for Classic Mac NetBoot).
    ///   - isInstall: `true` for NetInstall/NetRestore images (sets MSB bit 31 = `0x8000_0000`).
    public init(index: UInt16, kind: BSDPImageKind = .macOS9, isInstall: Bool = false) {
        let attrByte: UInt32 = (isInstall ? 0x80 : 0x00) | UInt32(kind.rawValue & 0x7F)
        self.rawValue = (attrByte << 24) | UInt32(index)
    }

    /// Whether the Install flag (bit 31, `0x8000_0000`) is set.
    public var isInstall: Bool { (rawValue & 0x8000_0000) != 0 }

    /// 7-bit OS kind extracted from bits `30..24`.
    public var kindRaw: UInt8 { UInt8((rawValue >> 24) & 0x7F) }

    /// Typed ``BSDPImageKind`` if recognized.
    public var kind: BSDPImageKind? { BSDPImageKind(rawValue: kindRaw) }

    /// High 16-bit attributes word (`[isInstall|kind, reserved]`) matched against BSDP sub-option 11 filter lists.
    public var attributesWord: UInt16 { UInt16((rawValue >> 16) & 0xFFFF) }

    /// Low 16-bit image index (`1...4095` local, `4096...65535` global).
    public var index: UInt16 { UInt16(rawValue & 0xFFFF) }

    /// Whether this image ID is in the global load-balanced range (`>= 4096`).
    public var isGlobal: Bool { index >= 4096 }

    /// Four bytes in network (big-endian) byte order.
    public var bigEndianBytes: [UInt8] {
        [
            UInt8((rawValue >> 24) & 0xFF),
            UInt8((rawValue >> 16) & 0xFF),
            UInt8((rawValue >> 8) & 0xFF),
            UInt8(rawValue & 0xFF),
        ]
    }

    public var description: String {
        let kindLabel = kind?.displayName ?? "Kind \(kindRaw)"
        return "\(kindLabel)#\(index)\(isInstall ? " (Install)" : "")"
    }
}

/// Single entry inside BSDP Option 43 sub-option 9 (`Boot Image List`, Apple `BSDP.doc`).
///
/// Wire layout:
/// ```
/// [4B big-endian BSDPImageID][1B nameLength (0..255)][nameLength UTF-8/ASCII bytes]
/// ```
public struct BSDPImageListEntry: Sendable, Equatable {
    /// Unique 32-bit BSDP image identifier.
    public var imageID: BSDPImageID
    /// Human-readable display name presented in Startup Disk / Open Firmware boot picker.
    public var name: String

    /// Create a BSDP Boot Image List entry.
    public init(imageID: BSDPImageID, name: String) {
        self.imageID = imageID
        self.name = name
    }
}

/// Parsed Apple BSDP Vendor Class Identifier from DHCP Option 60 (`AAPLBSDPC/<arch>/<sys-id>`).
public struct BSDPVendorClass: Sendable, Equatable {
    /// CPU architecture segment (e.g. `"ppc"` for G3/G4/G5, `"i386"` for Intel Macs).
    public let architecture: String
    /// Hardware model identifier (e.g. `"PowerMac3,1"`, `"PowerMac1,1"`, `"iMac,1"`), if present.
    public let systemIdentifier: String?

    /// Parse a DHCP Option 60 Vendor Class Identifier string.
    ///
    /// Returns `nil` for non-Apple strings so non-Apple DHCP clients are strictly ignored.
    public static func parse(_ vendorClass: String) -> BSDPVendorClass? {
        // Apple BSDP client format: "AAPLBSDPC/<arch>/<system-id>" (or bare "AAPLBSDPC" from servers).
        let parts = vendorClass.split(separator: "/", omittingEmptySubsequences: false)
        guard let first = parts.first, first == BOOTPConstants.bsdpVendorClassPrefix else {
            return nil
        }
        let arch = parts.count >= 2 ? String(parts[1]) : ""
        let sysID: String? = parts.count >= 3 && !parts[2].isEmpty ? String(parts[2]) : nil
        return BSDPVendorClass(architecture: arch, systemIdentifier: sysID)
    }
}

/// Structured representation of Apple BSDP sub-options encapsulated inside DHCP Option 43.
public struct BSDPOptions: Sendable, Equatable {
    /// Sub-option 1: Message Type (`LIST`, `SELECT`, `FAILED`).
    public var messageType: BSDPMessageType?
    /// Sub-option 2: BSDP Version (`0x0101` = 1.1, `0x0100` = 1.0).
    public var version: UInt16?
    /// Sub-option 3: BSDP Server Identifier IPv4.
    public var serverIdentifier: NetBootIPv4?
    /// Sub-option 4: Server Priority (`0...65535`).
    public var serverPriority: UInt16?
    /// Sub-option 5: Client unicast Reply Port (overrides port 68 when present).
    public var replyPort: UInt16?
    /// Sub-option 6: External Boot Image List Path.
    public var bootImageListPath: String?
    /// Sub-option 7: Default Boot Image ID.
    public var defaultBootImageID: BSDPImageID?
    /// Sub-option 8: Selected Boot Image ID.
    public var selectedBootImageID: BSDPImageID?
    /// Sub-option 9: Boot Image List entries.
    public var bootImageList: [BSDPImageListEntry]
    /// Sub-option 10: NetBoot 1.x Firmware presence flag.
    public var hasNetBoot1Firmware: Bool
    /// Sub-option 11: Boot Image Attributes Filter List (2-byte BE attribute words).
    public var attributesFilterList: [UInt16]
    /// Sub-option 128: Shadow Mount Path URL (e.g. `afp://...`).
    public var shadowMountPath: String?
    /// Sub-option 129: Shadow File Path relative to shadow mount.
    public var shadowFilePath: String?
    /// Sub-option 130: Assigned Machine Name.
    public var machineName: String?

    /// Create a structured BSDP Option 43 payload.
    public init(
        messageType: BSDPMessageType? = nil,
        version: UInt16? = nil,
        serverIdentifier: NetBootIPv4? = nil,
        serverPriority: UInt16? = nil,
        replyPort: UInt16? = nil,
        bootImageListPath: String? = nil,
        defaultBootImageID: BSDPImageID? = nil,
        selectedBootImageID: BSDPImageID? = nil,
        bootImageList: [BSDPImageListEntry] = [],
        hasNetBoot1Firmware: Bool = false,
        attributesFilterList: [UInt16] = [],
        shadowMountPath: String? = nil,
        shadowFilePath: String? = nil,
        machineName: String? = nil
    ) {
        self.messageType = messageType
        self.version = version
        self.serverIdentifier = serverIdentifier
        self.serverPriority = serverPriority
        self.replyPort = replyPort
        self.bootImageListPath = bootImageListPath
        self.defaultBootImageID = defaultBootImageID
        self.selectedBootImageID = selectedBootImageID
        self.bootImageList = bootImageList
        self.hasNetBoot1Firmware = hasNetBoot1Firmware
        self.attributesFilterList = attributesFilterList
        self.shadowMountPath = shadowMountPath
        self.shadowFilePath = shadowFilePath
        self.machineName = machineName
    }

    /// Decode BSDP sub-options from a DHCP Option 43 byte payload (Apple `BSDP.doc` / `bsdp.h`).
    public static func parse(_ option43: Data) throws -> BSDPOptions {
        let tlvs = try BOOTPPacket.parseTLVList(Array(option43))
        var result = BSDPOptions()

        for tlv in tlvs {
            guard let tag = BSDPTag(rawValue: tlv.code) else { continue }
            let bytes = Array(tlv.value)
            switch tag {
            case .messageType:
                if bytes.count == 1 {
                    result.messageType = BSDPMessageType(rawValue: bytes[0])
                }
            case .version:
                if bytes.count == 2 {
                    result.version = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
                }
            case .serverIdentifier:
                result.serverIdentifier = NetBootIPv4(bytes: bytes)
            case .serverPriority:
                if bytes.count == 2 {
                    result.serverPriority = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
                }
            case .replyPort:
                if bytes.count == 2 {
                    result.replyPort = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
                }
            case .bootImageListPath:
                result.bootImageListPath = String(decoding: bytes, as: UTF8.self)
            case .defaultBootImageID:
                if bytes.count == 4 {
                    let rawID = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                        | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
                    result.defaultBootImageID = BSDPImageID(rawValue: rawID)
                }
            case .selectedBootImageID:
                if bytes.count == 4 {
                    let rawID = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                        | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
                    result.selectedBootImageID = BSDPImageID(rawValue: rawID)
                }
            case .bootImageList:
                // Sub-option 9 may appear multiple times if the list exceeds 255 bytes; append entries.
                var cursor = 0
                while cursor + 5 <= bytes.count {
                    let rawID = (UInt32(bytes[cursor]) << 24) | (UInt32(bytes[cursor + 1]) << 16)
                        | (UInt32(bytes[cursor + 2]) << 8) | UInt32(bytes[cursor + 3])
                    let nameLen = Int(bytes[cursor + 4])
                    cursor += 5
                    guard cursor + nameLen <= bytes.count else { break }
                    let name = String(decoding: bytes[cursor..<(cursor + nameLen)], as: UTF8.self)
                    cursor += nameLen
                    result.bootImageList.append(
                        BSDPImageListEntry(imageID: BSDPImageID(rawValue: rawID), name: name)
                    )
                }
            case .netBoot1Firmware:
                result.hasNetBoot1Firmware = true
            case .bootImageAttributesFilterList:
                // Sub-option 11: sequence of 2-byte big-endian attribute filter words.
                var cursor = 0
                while cursor + 2 <= bytes.count {
                    let word = (UInt16(bytes[cursor]) << 8) | UInt16(bytes[cursor + 1])
                    result.attributesFilterList.append(word)
                    cursor += 2
                }
            case .shadowMountPath:
                result.shadowMountPath = String(decoding: bytes, as: UTF8.self)
            case .shadowFilePath:
                result.shadowFilePath = String(decoding: bytes, as: UTF8.self)
            case .machineName:
                result.machineName = String(decoding: bytes, as: UTF8.self)
            }
        }
        return result
    }

    /// Encode this ``BSDPOptions`` payload into one or more DHCP Option 43 chunks of at most
    /// `maxChunkSize` bytes (default 255), splitting **only** on complete sub-option TLV boundaries.
    ///
    /// Mac OS 9.2.2 `Startup Disk 9.2.6` (`FUN_1001a174` line 77 -> `FUN_1001a278`) invokes its
    /// Option 43 sub-option parser independently on each Option 43 TLV without RFC 3396
    /// pre-concatenation. Packing every sub-option (including sub-option 9 Boot Image List chunks)
    /// to fit completely within a single `<= 255`-byte Option 43 chunk guarantees interoperability
    /// with both `Startup Disk 9.2.6` and RFC 3396-concatenating Open Firmware / OS X clients.
    public func encodeOption43Chunks(maxChunkSize: Int = 255) -> [Data] {
        let effectiveMax = max(16, min(255, maxChunkSize))
        let maxSubValue = effectiveMax - 2 // 253 bytes max value so 2B TLV header + value <= 255B

        var chunks: [Data] = []
        var currentChunk = Data()

        func appendSubOption(code: UInt8, value: Data) {
            let clamped = value.count > maxSubValue ? Data(value.prefix(maxSubValue)) : value
            let tlvSize = 2 + clamped.count
            if !currentChunk.isEmpty && currentChunk.count + tlvSize > effectiveMax {
                chunks.append(currentChunk)
                currentChunk = Data()
            }
            currentChunk.append(code)
            currentChunk.append(UInt8(clamped.count))
            currentChunk.append(clamped)
        }

        if let messageType {
            appendSubOption(code: BSDPTag.messageType.rawValue, value: Data([messageType.rawValue]))
        }
        if let version {
            appendSubOption(
                code: BSDPTag.version.rawValue,
                value: Data([UInt8((version >> 8) & 0xFF), UInt8(version & 0xFF)])
            )
        }
        if let serverIdentifier {
            appendSubOption(code: BSDPTag.serverIdentifier.rawValue, value: Data(serverIdentifier.bytes))
        }
        if let serverPriority {
            appendSubOption(
                code: BSDPTag.serverPriority.rawValue,
                value: Data([UInt8((serverPriority >> 8) & 0xFF), UInt8(serverPriority & 0xFF)])
            )
        }
        if let replyPort {
            appendSubOption(
                code: BSDPTag.replyPort.rawValue,
                value: Data([UInt8((replyPort >> 8) & 0xFF), UInt8(replyPort & 0xFF)])
            )
        }
        if let bootImageListPath {
            appendSubOption(
                code: BSDPTag.bootImageListPath.rawValue,
                value: Data(bootImageListPath.utf8.prefix(maxSubValue))
            )
        }
        if let defaultBootImageID {
            appendSubOption(code: BSDPTag.defaultBootImageID.rawValue, value: Data(defaultBootImageID.bigEndianBytes))
        }
        if let selectedBootImageID {
            appendSubOption(code: BSDPTag.selectedBootImageID.rawValue, value: Data(selectedBootImageID.bigEndianBytes))
        }
        if !bootImageList.isEmpty {
            // Pack sub-option 9 entries directly against the remaining byte budget of the current
            // Option 43 chunk so no sub-option 9 TLV is ever split across an Option 43 boundary.
            var listChunk = Data()
            let maxNameBytes = max(0, maxSubValue - 5) // 4B imageID + 1B nameLen + name <= 253B

            for entry in bootImageList {
                let nameBytes = Array(entry.name.utf8.prefix(maxNameBytes))
                let entrySize = 5 + nameBytes.count

                // Remaining payload bytes available for a sub-option 9 TLV inside `currentChunk`.
                var availableForList = effectiveMax - currentChunk.count - 2
                if listChunk.isEmpty && !currentChunk.isEmpty && entrySize > availableForList {
                    // Flush current Option 43 chunk so sub-option 9 starts fresh in the next chunk.
                    chunks.append(currentChunk)
                    currentChunk = Data()
                    availableForList = maxSubValue
                } else if !listChunk.isEmpty && listChunk.count + entrySize > availableForList {
                    // Finish current sub-option 9 TLV, flush current Option 43 chunk, and start a new one.
                    currentChunk.append(BSDPTag.bootImageList.rawValue)
                    currentChunk.append(UInt8(listChunk.count))
                    currentChunk.append(listChunk)
                    chunks.append(currentChunk)
                    currentChunk = Data()
                    listChunk = Data()
                }

                listChunk.append(contentsOf: entry.imageID.bigEndianBytes)
                listChunk.append(UInt8(nameBytes.count))
                listChunk.append(contentsOf: nameBytes)
            }
            if !listChunk.isEmpty {
                appendSubOption(code: BSDPTag.bootImageList.rawValue, value: listChunk)
            }
        }
        if hasNetBoot1Firmware {
            appendSubOption(code: BSDPTag.netBoot1Firmware.rawValue, value: Data())
        }
        if !attributesFilterList.isEmpty {
            var filterData = Data()
            filterData.reserveCapacity(attributesFilterList.count * 2)
            for word in attributesFilterList {
                filterData.append(UInt8((word >> 8) & 0xFF))
                filterData.append(UInt8(word & 0xFF))
            }
            appendSubOption(code: BSDPTag.bootImageAttributesFilterList.rawValue, value: filterData)
        }
        if let shadowMountPath {
            appendSubOption(
                code: BSDPTag.shadowMountPath.rawValue,
                value: Data(shadowMountPath.utf8.prefix(maxSubValue))
            )
        }
        if let shadowFilePath {
            appendSubOption(
                code: BSDPTag.shadowFilePath.rawValue,
                value: Data(shadowFilePath.utf8.prefix(maxSubValue))
            )
        }
        if let machineName {
            appendSubOption(
                code: BSDPTag.machineName.rawValue,
                value: Data(machineName.utf8.prefix(maxSubValue))
            )
        }

        if !currentChunk.isEmpty {
            chunks.append(currentChunk)
        }
        return chunks
    }

    /// Encode this ``BSDPOptions`` payload as one or more top-level DHCP Option 43 (`0x2B`)
    /// ``DHCPRawOption`` entries, each containing only complete sub-option TLVs (<= 255 bytes).
    public func encodeDHCPOptions() -> [DHCPRawOption] {
        let chunks = encodeOption43Chunks(maxChunkSize: 255)
        if chunks.isEmpty {
            return [DHCPRawOption(code: .vendorSpecificInformation, value: Data())]
        }
        return chunks.map { DHCPRawOption(code: .vendorSpecificInformation, value: $0) }
    }

    /// Encode this ``BSDPOptions`` payload into a contiguous DHCP Option 43 TLV byte stream (Apple `BSDP.doc`).
    ///
    /// Note: When placing BSDP options into a ``BOOTPPacket``, prefer ``encodeDHCPOptions()`` (or rely on
    /// ``BOOTPPacket/encode()``, which splits oversized Option 43 payloads strictly on sub-option boundaries
    /// for `Startup Disk 9.2.6` compatibility).
    public func encode() -> Data {
        var combined = Data()
        for chunk in encodeOption43Chunks(maxChunkSize: 255) {
            combined.append(chunk)
        }
        return combined
    }
}

// MARK: - Classic Mac OS 9 / NetBoot 1.0 (`macnc`) Top-Level DHCP Options (230–239)

/// Classic Apple NetBoot (`macnc`) **top-level** DHCP option codes `230–239` (`0xE6–0xEF`).
///
/// **CRITICAL WIRE INVARIANT:** Verified against `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf`
/// `FUN_0020c980` & `FUN_0020d234`), `Mac OS ROM 7.8.1` (`MacOS_NB2_2001.elf`), and
/// `NetBoot Desktop Admin 1.2` (`.DecodeDHCP_Tags @ 0x1007980c`, reference BOOTP packet `@ 0xB0CF0`):
/// - Tags `230–239` are **TOP-LEVEL DHCP options** starting at offset `240` (`0xF0`), **NEVER**
///   nested inside DHCP Option 43 (`0x2B`)! `Mac OS ROM` explicitly ignores Option 43 and Option 17.
/// - `Mac OS ROM` reads these top-level options from `/chosen/bootp-response` (NetBoot 1.0) **and**
///   from `/chosen/bsdp-response` (NetBoot 2.0 BSDP `SELECT` ACK for `kind == 0` Classic Mac OS 9).
public enum MacNCTag: UInt8, Sendable, Equatable, CaseIterable {
    /// Top-level DHCP option 230 (`0xE6`, `DHCP_TAG_SERVER_VERS`):
    /// Server NetBoot protocol version (`4B` big-endian `UInt32`, `0x00000000` in Apple reference packet `@ 0xB0CF0`).
    case serverVersion = 230
    /// Top-level DHCP option 231 (`0xE7`, `DHCP_TAG_SERVER_INFO`):
    /// Server metadata / info payload (recognized & logged by `Mac OS ROM` `FUN_0020c980` and `NetBoot Desktop Admin`).
    case serverInfo = 231
    /// Top-level DHCP option 232 (`0xE8`, `DHCP_TAG_USER_NAME`):
    /// ASCII AFP username (`<= 31` bytes; `Mac OS ROM` copies `[tagLen][bytes]` as Pascal string into 32B `local_88`).
    case userName = 232
    /// Top-level DHCP option 233 (`0xE9`, `DHCP_TAG_PASSWORD`):
    /// ASCII AFP password (`<= 8` bytes; `Mac OS ROM` zero-pads into 8B C buffer `auStack_60` for `"Cleartxt Passwrd"`).
    case password = 233
    /// Top-level DHCP option 234 (`0xEA`, `DHCP_TAG_SSW_BOOT` / `DHCP_TAG_SSW_BOOT_VOL`):
    /// Binary ``MacNCAFPPath`` for slot 0 BOOT system image (e.g. `NetBoot HD.img`; sets `hasShadow = 0`, mask `|= 1`).
    case bootImagePath = 234
    /// Top-level DHCP option 235 (`0xEB`, `DHCP_TAG_SSW_PRIVATE` / `DHCP_TAG_SSW_SECONDARY`):
    /// Binary ``MacNCAFPPath`` for slot 1 PRIVATE/extra image (e.g. `Applications HD.img`; sets `hasShadow = 0`, mask `|= 2`).
    case privateImagePath = 235
    /// Top-level DHCP option 236 (`0xEC`, `DHCP_TAG_VM_FILE` / `DHCP_TAG_SSW_VM_FILE`):
    /// Binary ``MacNCAFPPath`` for slot 2 PAGING/VM volume (sets `hasShadow = 0`, mask `|= 4`).
    case vmFilePath = 236
    /// Top-level DHCP option 237 (`0xED`, `DHCP_TAG_MACOS_MACHINE_NAME`):
    /// ASCII machine name (`<= 63` bytes -> `/chosen/AAPL,MacOSMachineName`; shares handler with Option 12).
    case machineName = 237
    /// Top-level DHCP option 238 (`0xEE`, `DHCP_TAG_SSW_SHADOW_BOOT` / `DHCP_TAG_SSW_SHADOW_SYSTEM`):
    /// Binary ``MacNCAFPPath`` for slot 0 writable COW shadow `.img` (sets slot 0 `hasShadow = 1` in `AAPL,LANDiskInfo`).
    case shadowBootImagePath = 238
    /// Top-level DHCP option 239 (`0xEF`, `DHCP_TAG_SSW_SHADOW_PRIVATE`):
    /// Binary ``MacNCAFPPath`` for slot 1 writable COW shadow `.img` (sets slot 1 `hasShadow = 1` in `AAPL,LANDiskInfo`).
    case shadowPrivateImagePath = 239
}

/// Tells a starting Mac where on a file server an image is.
///
/// It is the value of the top-level DHCP options `234`, `235`, `236`, `238` and `239` (`0xEA–0xEC`,
/// `0xEE–0xEF`), called `AFPImagePath` by Apple.
///
/// Exact wire layout independently verified across three authentic Apple binaries:
/// 1. `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf` `FUN_0020c788` `TakeApartFilenameTags`, `0x0020c7b8–0x0020c8a0`)
/// 2. `NetBoot Desktop Admin 1.2` (`.CopyAFPPath__FPvP12AFPImagePath @ 0x100795e8`)
/// 3. Apple's hardcoded reference BOOTP packet in `NetBoot Desktop Admin 1.2` `@ 0xB0CF0`:
///    `ea 19 11 c9 16 58 02 24 06 4e 43 52 6f 6f 74 00 00 00 02 02 06 53 68 61 72 65 64`
///
/// ```
/// Offset   Size   Field         Description
/// ------   ----   -----         -----------
/// +0       4      serverIP      4B IPv4 address in network byte order (NO leading 0x00 byte!)
/// +4       2      serverPort    2B big-endian TCP port (0x0224 = 548)
/// +6       1      volNameLen    1B Pascal length V of AFP volume name (V <= 27)
/// +7       V      volName       V bytes MacRoman/ASCII AFP volume name (e.g. "NetBootImages")
/// +7+V     4      directoryID   4B big-endian AFP DirID (0x00000002 = volume root)
/// +11+V    1      pathType      1B AFP PathType = 0x02 (kFPLongName; Inside AppleTalk Ch. 13)
/// +12+V    1      pathLen       1B length P of NUL-separated AFP path bytes
/// +13+V    P      pathBytes     P bytes NUL-separated AFP path components (e.g. "MacOS9.nbi\0NetBoot HD.img")
/// ```
public struct MacNCAFPPath: Sendable, Equatable {
    /// AFP-over-TCP server IPv4 address.
    /// Note: `.LANDisk` (`LANDisk_922.pef` `.GetSession @ 0x10001c54`) shares one AFP session across
    /// boot + shadow images on the same IP.
    public var serverIP: NetBootIPv4
    /// AFP-over-TCP (DSI) port (default `548` / `0x0224`).
    /// Note: `.LANDisk` (`.afp_login @ 0x10002840`) hardcodes TCP port `548`.
    public var serverPort: UInt16
    /// AFP volume name (`<= 27` bytes per Inside AppleTalk Ch. 13 & `Mac OS ROM` `0x1C` Pascal clamp).
    public var volumeName: String
    /// Starting AFP directory ID (`2` = AFP volume root per Inside AppleTalk Ch. 13).
    public var directoryID: UInt32
    /// 1-byte AFP PathType following `directoryID` (mandatory `0x02` = `kFPLongName` per
    /// `NetBoot Desktop Admin` `.CopyAFPPath @ 0x100795e8` & reference packet `@ 0xB0CF0`).
    public var pathType: UInt8
    /// Path components relative to `directoryID` (encoded NUL-separated on the wire).
    public var pathComponents: [String]

    /// Create a Classic Mac NetBoot binary `AFPImagePath` descriptor.
    public init(
        serverIP: NetBootIPv4,
        serverPort: UInt16 = 548,
        volumeName: String,
        directoryID: UInt32 = 2,
        pathType: UInt8 = BOOTPConstants.afpLongNamePathType,
        pathComponents: [String]
    ) {
        self.serverIP = serverIP
        self.serverPort = serverPort
        self.volumeName = volumeName
        self.directoryID = directoryID
        self.pathType = pathType
        self.pathComponents = pathComponents
    }

    /// Encode this `AFPImagePath` descriptor into its authentic Classic Mac binary wire layout
    /// (`[4B IP][2B Port][1B volLen][volName][4B dirID][1B pathType=0x02][1B pathLen][NUL-sep path]`).
    public func encode() -> Data {
        // Inside AppleTalk Ch. 13 & `Mac OS ROM` `FUN_0020c788`: volume names are clamped to 27 bytes (0x1C w/ length byte).
        // Names are Mac Roman, as everywhere in AFP 2.x.
        let volBytes = Array(MacRomanCodec.encodeWithReplacement(volumeName).prefix(27))
        var pathBytes: [UInt8] = []
        for (i, comp) in pathComponents.enumerated() {
            if i > 0 { pathBytes.append(0x00) }
            pathBytes.append(contentsOf: MacRomanCodec.encodeWithReplacement(comp))
        }
        // Keep the total DHCP option payload <= 255 bytes (`13 + volBytes.count + pathBytes.count <= 255`).
        let maxPathLen = max(0, min(255, 255 - 13 - volBytes.count))
        let clampedPath = Array(pathBytes.prefix(maxPathLen))

        var out = Data()
        out.reserveCapacity(13 + volBytes.count + clampedPath.count)
        // +0..+3: 4B IPv4 address in network byte order (NO leading 0x00 byte).
        out.append(contentsOf: serverIP.bytes)
        // +4..+5: 2B big-endian TCP port (0x0224 = 548).
        out.append(UInt8((serverPort >> 8) & 0xFF))
        out.append(UInt8(serverPort & 0xFF))
        // +6..+6+V: 1B Pascal length + AFP volume name bytes.
        out.append(UInt8(volBytes.count))
        out.append(contentsOf: volBytes)
        // +7+V..+10+V: 4B big-endian AFP DirID (2 = volume root).
        out.append(UInt8((directoryID >> 24) & 0xFF))
        out.append(UInt8((directoryID >> 16) & 0xFF))
        out.append(UInt8((directoryID >> 8) & 0xFF))
        out.append(UInt8(directoryID & 0xFF))
        // +11+V: Mandatory 1B AFP PathType = 0x02 (kFPLongName) per CopyAFPPath @ 0x100795e8.
        out.append(pathType)
        // +12+V..: 1B pathLen + NUL-separated AFP path components.
        out.append(UInt8(clampedPath.count))
        out.append(contentsOf: clampedPath)
        return out
    }

    /// Decode a binary `AFPImagePath` descriptor from top-level DHCP option `234`, `235`, `236`, `238`, or `239`
    /// (`TakeApartFilenameTags @ 0x0020c788`, `CopyAFPPath @ 0x100795e8`).
    public static func parse(_ data: Data) -> MacNCAFPPath? {
        let raw = Array(data)
        // Minimum layout: 4B IP + 2B port + 1B volLen + 4B dirID + 1B pathType + 1B pathLen = 13 bytes.
        guard raw.count >= 13 else { return nil }
        let ip = NetBootIPv4(raw[0], raw[1], raw[2], raw[3])
        let port = (UInt16(raw[4]) << 8) | UInt16(raw[5])
        let volLen = Int(raw[6])
        guard 7 + volLen + 6 <= raw.count else { return nil }
        let volName = MacRomanCodec.decode(Array(raw[7..<(7 + volLen)])) ?? ""
        let dirOffset = 7 + volLen
        let dirID = (UInt32(raw[dirOffset]) << 24)
            | (UInt32(raw[dirOffset + 1]) << 16)
            | (UInt32(raw[dirOffset + 2]) << 8)
            | UInt32(raw[dirOffset + 3])
        // +11+V: 1B AFP PathType (0x02 = kFPLongName).
        let pathType = raw[dirOffset + 4]
        let pathLen = Int(raw[dirOffset + 5])
        let pathStart = dirOffset + 6
        guard pathStart + pathLen <= raw.count else { return nil }
        let pathSlice = raw[pathStart..<(pathStart + pathLen)]
        let components: [String]
        if pathSlice.isEmpty {
            components = []
        } else {
            components = pathSlice.split(separator: 0x00, omittingEmptySubsequences: false)
                .map { MacRomanCodec.decode(Array($0)) ?? "" }
                .filter { !$0.isEmpty }
        }
        return MacNCAFPPath(
            serverIP: ip,
            serverPort: port,
            volumeName: volName,
            directoryID: dirID,
            pathType: pathType,
            pathComponents: components
        )
    }
}

/// Structured Classic Mac NetBoot (`macnc`) **top-level** DHCP options (`230–239` / `0xE6–0xEF`).
///
/// Emitted directly as top-level DHCP options in both:
/// 1. NetBoot 2.0 BSDP `SELECT` ACK for Classic Mac OS 9 (`kind == 0`, stored in `/chosen/bsdp-response`), and
/// 2. NetBoot 1.0 BOOTP/DHCP replies (`macnc`, stored in `/chosen/bootp-response`).
///
/// Verified against `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf` `FUN_0020d234` + `FUN_0020c980`) and
/// `NetBoot Desktop Admin 1.2` (`.DecodeDHCP_Tags @ 0x1007980c`).
///
/// Text is Mac Roman, as in the paths of the same reply: the boot client passes the user name and password on to
/// the AFP server as they are, and that compares Mac Roman bytes (*Inside AppleTalk, 2nd Ed.*, Ch. 13, FPLogin).
public struct MacNCOptions: Sendable, Equatable {
    /// Top-level DHCP option 230 (`0xE6`, `DHCP_TAG_SERVER_VERS`): 4B BE `UInt32` (`0x00000000`).
    public var serverVersion: UInt32?
    /// Top-level DHCP option 231 (`0xE7`, `DHCP_TAG_SERVER_INFO`): optional Mac Roman server info payload.
    public var serverInfo: String?
    /// Top-level DHCP option 232 (`0xE8`, `DHCP_TAG_USER_NAME`): Mac Roman AFP username (`<= 31` bytes).
    public var userName: String?
    /// Top-level DHCP option 233 (`0xE9`, `DHCP_TAG_PASSWORD`): Mac Roman AFP password (`<= 8` bytes).
    public var password: String?
    /// Top-level DHCP option 234 (`0xEA`, `DHCP_TAG_SSW_BOOT`): slot 0 shared boot system `.img` path.
    public var bootImagePath: MacNCAFPPath?
    /// Top-level DHCP option 235 (`0xEB`, `DHCP_TAG_SSW_PRIVATE`): slot 1 optional private/extra `.img` path (e.g. `Applications HD.img`).
    public var privateImagePath: MacNCAFPPath?
    /// Top-level DHCP option 236 (`0xEC`, `DHCP_TAG_VM_FILE`): slot 2 optional VM/paging `.img` path.
    public var vmFilePath: MacNCAFPPath?
    /// Top-level DHCP option 237 (`0xED`, `DHCP_TAG_MACOS_MACHINE_NAME`): Mac Roman machine name (`<= 63` bytes).
    public var machineName: String?
    /// Top-level DHCP option 238 (`0xEE`, `DHCP_TAG_SSW_SHADOW_BOOT`): slot 0 writable COW shadow `.img` path.
    public var shadowBootImagePath: MacNCAFPPath?
    /// Top-level DHCP option 239 (`0xEF`, `DHCP_TAG_SSW_SHADOW_PRIVATE`): slot 1 writable COW shadow `.img` path.
    public var shadowPrivateImagePath: MacNCAFPPath?

    /// Create structured Classic Mac NetBoot top-level DHCP options (`230–239`).
    public init(
        serverVersion: UInt32? = nil,
        serverInfo: String? = nil,
        userName: String? = nil,
        password: String? = nil,
        bootImagePath: MacNCAFPPath? = nil,
        privateImagePath: MacNCAFPPath? = nil,
        vmFilePath: MacNCAFPPath? = nil,
        machineName: String? = nil,
        shadowBootImagePath: MacNCAFPPath? = nil,
        shadowPrivateImagePath: MacNCAFPPath? = nil
    ) {
        self.serverVersion = serverVersion
        self.serverInfo = serverInfo
        self.userName = userName
        self.password = password
        self.bootImagePath = bootImagePath
        self.privateImagePath = privateImagePath
        self.vmFilePath = vmFilePath
        self.machineName = machineName
        self.shadowBootImagePath = shadowBootImagePath
        self.shadowPrivateImagePath = shadowPrivateImagePath
    }

    /// True if at least one `macnc` option (`230–239`) is present.
    public var hasAnyOption: Bool {
        serverVersion != nil || serverInfo != nil || userName != nil || password != nil
            || bootImagePath != nil || privateImagePath != nil || vmFilePath != nil
            || machineName != nil || shadowBootImagePath != nil || shadowPrivateImagePath != nil
    }

    /// Parse top-level `macnc` DHCP options (`230–239`) from a ``BOOTPPacket``'s top-level `options` array
    /// (`Mac OS ROM 9.6.1` `FUN_0020c980`, `NetBoot Desktop Admin` `.DecodeDHCP_Tags @ 0x1007980c`).
    public static func parse(from options: [DHCPRawOption]) -> MacNCOptions {
        var result = MacNCOptions()
        for opt in options {
            guard let tag = MacNCTag(rawValue: opt.code) else { continue }
            let bytes = Array(opt.value)
            switch tag {
            case .serverVersion:
                if bytes.count == 4 {
                    result.serverVersion = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16)
                        | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
                }
            case .serverInfo:
                result.serverInfo = MacRomanCodec.decode(bytes)
            case .userName:
                result.userName = MacRomanCodec.decode(bytes)
            case .password:
                result.password = MacRomanCodec.decode(bytes)
            case .bootImagePath:
                result.bootImagePath = MacNCAFPPath.parse(opt.value)
            case .privateImagePath:
                result.privateImagePath = MacNCAFPPath.parse(opt.value)
            case .vmFilePath:
                result.vmFilePath = MacNCAFPPath.parse(opt.value)
            case .machineName:
                result.machineName = MacRomanCodec.decode(bytes)
            case .shadowBootImagePath:
                result.shadowBootImagePath = MacNCAFPPath.parse(opt.value)
            case .shadowPrivateImagePath:
                result.shadowPrivateImagePath = MacNCAFPPath.parse(opt.value)
            }
        }
        return result
    }

    /// Parse top-level `macnc` DHCP options (`230–239`) directly from a ``BOOTPPacket``.
    public static func parse(from packet: BOOTPPacket) -> MacNCOptions {
        parse(from: packet.options)
    }

    /// Encode populated `macnc` tags (`230–239`) as **top-level** ``DHCPRawOption`` entries
    /// (NEVER encapsulated inside DHCP Option 43!).
    public func encodeOptions() -> [DHCPRawOption] {
        var out: [DHCPRawOption] = []
        if let serverVersion {
            out.append(DHCPRawOption(code: MacNCTag.serverVersion.rawValue, value: Self.be32Data(serverVersion)))
        }
        if let serverInfo {
            out.append(DHCPRawOption(code: MacNCTag.serverInfo.rawValue, value: MacRomanCodec.encodeWithReplacement(serverInfo).prefix(255)))
        }
        if let userName {
            // `Mac OS ROM` `FUN_0020c980`: copies `[tagLen][bytes]` as Pascal string into 32B `local_88` (max 31 chars).
            out.append(DHCPRawOption(code: MacNCTag.userName.rawValue, value: MacRomanCodec.encodeWithReplacement(userName).prefix(31)))
        }
        if let password {
            // `Mac OS ROM` `FUN_0020c980`: zero-pads into 8B C buffer `auStack_60` (max 8 bytes for Cleartxt Passwrd).
            out.append(DHCPRawOption(code: MacNCTag.password.rawValue, value: MacRomanCodec.encodeWithReplacement(password).prefix(8)))
        }
        if let bootImagePath {
            out.append(DHCPRawOption(code: MacNCTag.bootImagePath.rawValue, value: bootImagePath.encode()))
        }
        if let privateImagePath {
            out.append(DHCPRawOption(code: MacNCTag.privateImagePath.rawValue, value: privateImagePath.encode()))
        }
        if let vmFilePath {
            out.append(DHCPRawOption(code: MacNCTag.vmFilePath.rawValue, value: vmFilePath.encode()))
        }
        if let machineName {
            // `Mac OS ROM` `FUN_0020c980`: max 63 bytes -> `/chosen/AAPL,MacOSMachineName`.
            out.append(DHCPRawOption(code: MacNCTag.machineName.rawValue, value: MacRomanCodec.encodeWithReplacement(machineName).prefix(63)))
        }
        if let shadowBootImagePath {
            out.append(DHCPRawOption(code: MacNCTag.shadowBootImagePath.rawValue, value: shadowBootImagePath.encode()))
        }
        if let shadowPrivateImagePath {
            out.append(DHCPRawOption(
                code: MacNCTag.shadowPrivateImagePath.rawValue,
                value: shadowPrivateImagePath.encode()
            ))
        }
        return out
    }

    private static func be32Data(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ])
    }
}
