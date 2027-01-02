// AFPQuirkGuards.swift
// AFPServer
//
// What old Macs need from a modern server: a limit on the reported space, login methods for each kind of network, and
// short names for files with long ones.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import Utilities

// MARK: - Legacy Volume Space Capping (Netatalk #3038)

/// The most space that a volume reports in FPOpenVol and FPGetVolParms. Old Macs miscalculate with more (Netatalk #3038).
///
/// - ``none``: the 32-bit numbers stop at `Int32.max`, because System 7 reads them as signed. The 64-bit ones are true
///   (AFP 2.2 and 2.3 clients: free space only).
/// - ``cap2GB``: all numbers stop at `Int32.max`, for System 7.0 and 7.1 and for installers that refuse 2 GB or more.
/// - ``cap4GB``: all numbers stop at `0xFFFF_F000`, the last block below 4 GB, for System 7.5 to Mac OS 9
///   (`gestaltFSSupports4GBVols`, *Inside Macintosh: Operating System Utilities*).
public enum AFPLegacyVolumeSizeCap: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case none = "none"
    case cap2GB = "2gb"
    case cap4GB = "4gb"

    /// 2 GiB − 1 (`0x7FFF_FFFF`, maximum positive signed 32-bit `LongInt` on System 7).
    public static let limit2GB: UInt64 = UInt64(Int32.max)
    /// 4 GiB − 4 KiB (`0xFFFF_F000`, block-aligned unsigned 32-bit ceiling preventing wraparound
    /// in System 7.5–Mac OS 9 allocation-block arithmetic; `Netatalk #3038`).
    public static let limit4GB: UInt64 = 0xFFFF_F000

    /// Human-readable label for CLI/MCP status output.
    public var displayName: String {
        switch self {
        case .none: return "None (64-bit extended, 2 GB 32-bit clamp)"
        case .cap2GB: return "2 GB (System 7 / Legacy Installers)"
        case .cap4GB: return "4 GB (System 7.5 / Mac OS 8–9)"
        }
    }

    /// Parse a case-insensitive CLI/MCP volume cap string (`"none"`, `"2gb"`, `"4gb"`).
    public static func parse(_ raw: String) -> AFPLegacyVolumeSizeCap? {
        switch raw.trimmingWhitespace().lowercased() {
        case "none", "off", "unlimited", "0":
            return AFPLegacyVolumeSizeCap.none
        case "2gb", "2g", "2gib", "system7", "sys7":
            return .cap2GB
        case "4gb", "4g", "4gib", "os8", "os9", "macos9":
            return .cap4GB
        default:
            return nil
        }
    }

    /// Compute consistent `(free32, total32, extFree, extTotal)` values for `FPOpenVol` /
    /// `FPGetVolParms` (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-10, 13-102–13-103;
    /// `ASIP 6.2.0 @ 10078050`; `Netatalk #3038`).
    ///
    /// Guarantees `total >= free` in both 32-bit and 64-bit pairs so Classic Finder's
    /// `used = total - free` calculation can never underflow into multi-exabyte garbage.
    /// Free space is preserved first (so Finder copy pre-checks succeed when the host disk has
    /// room), and used space fills the remaining headroom up to the active cap.
    public func apply(free: UInt64, total: UInt64) -> (free32: UInt32, total32: UInt32, extFree: UInt64, extTotal: UInt64) {
        let safeTotal = max(total, free)
        let used = safeTotal - free

        switch self {
        case .none:
            // Preserve existing universal System 7 safety on 32-bit fields while reporting
            // full 64-bit capacity on AFP 2.2+ / 3.x extended fields.
            let cap32 = Self.limit2GB
            let shownFree32 = min(free, cap32)
            let shownUsed32 = min(used, cap32 - shownFree32)
            return (
                free32: UInt32(shownFree32),
                total32: UInt32(shownFree32 + shownUsed32),
                extFree: free,
                extTotal: safeTotal
            )

        case .cap2GB:
            let cap = Self.limit2GB
            let shownFree = min(free, cap)
            let shownUsed = min(used, cap - shownFree)
            let shownTotal = shownFree + shownUsed
            return (
                free32: UInt32(shownFree),
                total32: UInt32(shownTotal),
                extFree: shownFree,
                extTotal: shownTotal
            )

        case .cap4GB:
            let cap = Self.limit4GB
            let shownFree = min(free, cap)
            let shownUsed = min(used, cap - shownFree)
            let shownTotal = shownFree + shownUsed
            return (
                free32: UInt32(shownFree),
                total32: UInt32(shownTotal),
                extFree: shownFree,
                extTotal: shownTotal
            )
        }
    }
}

// MARK: - Per-Transport UAM Policy (Netatalk #3280)

/// The kind of network a client comes over. Login methods can differ between them (``AFPTransportUAMPolicy``).
public enum AFPTransportKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    /// Non-extended LocalTalk link (TashTalk USB LocalTalk or LToUDP multicast).
    case localTalk = "localtalk"
    /// Extended AppleTalk link (EtherTalk Phase 1/2, AURP, or P2P over ASP).
    case etherTalk = "ethertalk"
    /// AFP-over-TCP/IP (DSI, default TCP port 548).
    case tcp = "tcp"
}

/// The login methods that each kind of network offers and accepts (*Inside AppleTalk, 2nd Ed.*, pp. 13-28 to 13-30;
/// Netatalk #3280).
///
/// With it, old Macs on LocalTalk or EtherTalk can log in the way they know, while TCP asks for `"DHX2"`.
public struct AFPTransportUAMPolicy: Equatable, Hashable, Codable, Sendable {
    /// Allowed UAM names for non-extended LocalTalk (`TashTalk` / `LToUDP`); `nil` inherits `supportedUAMs`.
    public var localTalkUAMs: [String]?
    /// Allowed UAM names for extended AppleTalk (`EtherTalk` / `AURP`); `nil` inherits `supportedUAMs`.
    public var etherTalkUAMs: [String]?
    /// Allowed UAM names for AFP-over-TCP/IP (`DSI`); `nil` inherits `supportedUAMs` without cleartext.
    public var tcpUAMs: [String]?

    /// Uniform policy: every transport uses `AFPServerConfig.supportedUAMs` (default), except that
    /// TCP/IP does not offer unencrypted passwords.
    public static let uniform = AFPTransportUAMPolicy(
        localTalkUAMs: nil,
        etherTalkUAMs: nil,
        tcpUAMs: nil
    )

    /// Classic AppleTalk UAMs (Guest, Cleartext, Randnum, 2-Way Randnum, DHCAST128, DHX2) on
    /// LocalTalk and EtherTalk, while strictly requiring `"DHX2"` on TCP/IP (`Netatalk #3280`).
    public static let strictTCP = AFPTransportUAMPolicy(
        localTalkUAMs: AFPServerUAM.allNames,
        etherTalkUAMs: AFPServerUAM.allNames,
        tcpUAMs: [AFPServerUAM.dhx2.rawValue]
    )

    /// Classic AppleTalk UAMs on LocalTalk and EtherTalk, while allowing only encrypted Diffie-Hellman
    /// UAMs (`"DHX2"` and `"DHCAST128"`) on TCP/IP (for Mac OS 8.6–9.2 AppleShare 3.8.8 + macOS over TCP).
    public static let modernTCP = AFPTransportUAMPolicy(
        localTalkUAMs: AFPServerUAM.allNames,
        etherTalkUAMs: AFPServerUAM.allNames,
        tcpUAMs: [AFPServerUAM.dhx2.rawValue, AFPServerUAM.dhcast128.rawValue]
    )

    /// Create an explicit per-transport UAM policy.
    public init(
        localTalkUAMs: [String]? = nil,
        etherTalkUAMs: [String]? = nil,
        tcpUAMs: [String]? = nil
    ) {
        self.localTalkUAMs = localTalkUAMs
        self.etherTalkUAMs = etherTalkUAMs
        self.tcpUAMs = tcpUAMs
    }

    /// Resolve a named preset (`"uniform"`, `"all"`, `"strict-tcp"`, `"modern-tcp"`).
    public static func preset(named raw: String) -> AFPTransportUAMPolicy? {
        switch raw.trimmingWhitespace().lowercased() {
        case "uniform", "default":
            return .uniform
        case "all":
            return AFPTransportUAMPolicy(tcpUAMs: AFPServerUAM.allNames)
        case "strict-tcp", "strict_tcp", "dhx2-tcp", "dhx2_tcp":
            return .strictTCP
        case "modern-tcp", "modern_tcp", "dhx-tcp", "dhx_tcp":
            return .modernTCP
        default:
            return nil
        }
    }

    /// Parse a comma-separated list of UAM aliases or canonical AFP UAM strings into canonical
    /// ``AFPServerUAM`` wire names (e.g. `"guest,cleartext,2way"` or `"DHX2"`).
    public static func parseUAMList(_ tokens: [String]) -> [String]? {
        var resolved: [String] = []
        for rawToken in tokens {
            let token = rawToken.trimmingWhitespace()
            guard !token.isEmpty else { continue }
            guard let uam = parseSingleUAM(token) else { return nil }
            if !resolved.contains(uam.rawValue) {
                resolved.append(uam.rawValue)
            }
        }
        return resolved.isEmpty ? nil : resolved
    }

    private static func parseSingleUAM(_ token: String) -> AFPServerUAM? {
        if let exact = AFPServerUAM(name: token) {
            return exact
        }
        switch token.lowercased() {
        case "guest", "nouserauthent", "no_user_authent":
            return .guest
        case "cleartext", "cleartxt", "cleartxt_passwrd":
            return .cleartext
        case "randnum", "randnum_exchange":
            return .randnum
        case "2way", "2-way", "twoway", "2way_randnum", "two_way_randnum":
            return .twoWayRandnum
        case "dhx", "dhcast128":
            return .dhcast128
        case "dhx2":
            return .dhx2
        default:
            return nil
        }
    }

    /// `true` when no transport-specific overrides are active.
    public var isUniform: Bool {
        localTalkUAMs == nil && etherTalkUAMs == nil && tcpUAMs == nil
    }

    /// Return the raw candidate UAM list for `transport`, falling back to `fallback`.
    public func candidateUAMs(for transport: AFPTransportKind, fallback: [String]) -> [String] {
        switch transport {
        case .localTalk: return localTalkUAMs ?? fallback
        case .etherTalk: return etherTalkUAMs ?? fallback
        case .tcp:
            // An unencrypted password is not offered on TCP/IP, which reaches further than a
            // LocalTalk or EtherTalk segment, unless `tcpUAMs` names it.
            return tcpUAMs ?? fallback.filter { AFPServerUAM(name: $0) != .cleartext }
        }
    }
}

// MARK: - AFP 2.x Long Filename CNID Mangling & Drag-Move Preservation (Netatalk #3574)

/// Gives files short names for clients before AFP 3.0, and finds the file when a client uses one.
///
/// Such a client knows at most 31 bytes of a name (`LongName`, *Inside AppleTalk, 2nd Ed.*, p. 13-14), and only the
/// characters of its script. A name that doesn't fit is cut and gets the file's ID in hexadecimal, as in
/// `"this file has a very l#789F.txt"`. Without the ID, two files could show the same name.
///
/// `isMangledMoveWithoutRename(...)` notices when the Finder moves a file under its short name, so that it keeps the long
/// one (Netatalk #3574).
public enum AFPLongNameMangler {
    /// Maximum wire byte length of an AFP 1.1–2.x `LongName` (*Inside AppleTalk* Ch. 13 p. 13-14).
    public static let maxLongNameBytes = 31
    /// Maximum byte length of a preserved file extension (including leading `.`) in a mangled name.
    private static let maxExtensionBytes = 12

    /// Encode `hostMacName` to an AFP 2.x `LongName` (`<= 31` bytes in `encoding`), appending
    /// `#<HEX_CNID>[.<ext>]` only when the encoded name exceeds 31 bytes or has characters that
    /// `encoding` lacks.
    public static func mangledWireBytes(
        for hostMacName: String,
        nodeID: UInt32,
        encoding: MacScriptEncoding = .macRoman
    ) -> Data {
        if let fullEncoded = encoding.encode(hostMacName), fullEncoded.count <= maxLongNameBytes {
            return fullEncoded
        }

        // Preserve a short trailing extension (e.g. ".txt", ".sit") when present and ASCII-safe.
        let (stem, ext) = splitStemAndExtension(hostMacName, encoding: encoding)
        let idHex = String(nodeID, radix: 16, uppercase: true)
        let suffix = "#\(idHex)\(ext)"
        let suffixBytes = encoding.encodeWithReplacement(suffix)

        if suffixBytes.count >= maxLongNameBytes {
            return Data(suffixBytes.prefix(maxLongNameBytes))
        }

        let prefixBudget = maxLongNameBytes - suffixBytes.count
        // Truncate stem on whole-character boundaries so Shift-JIS 2-byte characters are never split.
        let stemBytes = encoding.encodeTruncated(stem, maxBytes: prefixBudget)

        var out = Data(capacity: stemBytes.count + suffixBytes.count)
        out.append(stemBytes)
        out.append(suffixBytes)
        return out
    }

    /// Return the decoded Swift string representation of the AFP 2.x `LongName` for `hostMacName`.
    public static func mangledName(
        for hostMacName: String,
        nodeID: UInt32,
        encoding: MacScriptEncoding = .macRoman
    ) -> String {
        let bytes = mangledWireBytes(for: hostMacName, nodeID: nodeID, encoding: encoding)
        return encoding.decodeLossy(bytes)
    }

    /// Extract a trailing CNID hex tag (`#<HEX>` before optional `.ext`) from a mangled AFP 2.x name.
    ///
    /// Returns `nil` if `macName` does not contain a valid `#<1..8 hex digits>` suffix (with
    /// CNID `>= 3`, since `0`/`1`/`2` are reserved invalid/parent/root IDs per Ch. 13 p. 13-15).
    public static func parseMangledCNID(from macName: String) -> UInt32? {
        guard let hashIdx = macName.lastIndex(of: "#") else { return nil }
        let afterHash = macName[macName.index(after: hashIdx)...]
        guard !afterHash.isEmpty else { return nil }

        // Hex digits run from immediately after '#' until the first '.' (extension) or end of string.
        let hexSlice: Substring
        if let dotIdx = afterHash.firstIndex(of: ".") {
            hexSlice = afterHash[..<dotIdx]
        } else {
            hexSlice = afterHash
        }
        guard (1...8).contains(hexSlice.count),
              hexSlice.allSatisfy({ $0.isHexDigit }),
              let value = UInt32(hexSlice, radix: 16),
              value >= 3 else {
            return nil
        }
        return value
    }

    /// The ID in `macName`, if ``mangledWireBytes(for:nodeID:encoding:)`` can have made that name:
    /// it is as long as a cut name, or has a `?` for a character that `encoding` lacks.
    static func mangledCNID(from macName: String, encoding: MacScriptEncoding) -> UInt32? {
        guard let nodeID = parseMangledCNID(from: macName), let bytes = encoding.encode(macName) else { return nil }
        // Up to one byte of the 31 stays free if a two-byte character didn't fit.
        return bytes.count >= maxLongNameBytes - 1 || macName.contains("?") ? nodeID : nil
    }

    /// The ID of the item that a client means by the mangled name `macName`, or `nil` if it is no such name.
    ///
    /// `hostMacName` gives the full name of the item with an ID in the folder where the client looks. A name counts
    /// only if ``mangledName(for:nodeID:encoding:)`` makes exactly it for that item, so a file whose own name
    /// looks like `name#1F.txt` is not taken for another one (Netatalk #3574).
    public static func nodeID(
        forMangledName macName: String,
        encoding: MacScriptEncoding = .macRoman,
        hostMacName: (UInt32) -> String?
    ) -> UInt32? {
        guard let nodeID = parseMangledCNID(from: macName), let full = hostMacName(nodeID) else { return nil }
        return encoding.equal(mangledName(for: full, nodeID: nodeID, encoding: encoding), macName) ? nodeID : nil
    }

    /// Return `true` when an `FPMoveAndRename` request is a pure move (not an intentional user
    /// rename) of an item whose AFP 2.x wire name was CNID-mangled (`Netatalk #3574`).
    public static func isMangledMoveWithoutRename(
        sourceHostMacName: String,
        sourceNodeID: UInt32,
        clientSourceName: String,
        clientNewName: String?,
        encoding: MacScriptEncoding = .macRoman
    ) -> Bool {
        guard let newName = clientNewName, !newName.isEmpty else {
            return true
        }
        // If client passed the exact same name it addressed the source with (including a mangled
        // "#<CNID>" name on AFP 2.x Finder drag-moves), preserve the full host filename! A name
        // that differs in case is a new name.
        if newName == clientSourceName || newName == sourceHostMacName {
            return true
        }
        let mangled = mangledName(for: sourceHostMacName, nodeID: sourceNodeID, encoding: encoding)
        return mangled != sourceHostMacName && encoding.equal(newName, mangled)
    }

    private static func splitStemAndExtension(_ name: String, encoding: MacScriptEncoding) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."),
              dot != name.startIndex,
              name.index(after: dot) != name.endIndex else {
            return (name, "")
        }
        let candidateExt = String(name[dot...])
        let extBytes = encoding.encodeWithReplacement(candidateExt)
        // A "#" in it would hide the ID from ``parseMangledCNID(from:)``, which looks for the last one.
        guard extBytes.count <= maxExtensionBytes, !candidateExt.contains(" "), !candidateExt.contains("#") else {
            return (name, "")
        }
        return (String(name[..<dot]), candidateExt)
    }
}
