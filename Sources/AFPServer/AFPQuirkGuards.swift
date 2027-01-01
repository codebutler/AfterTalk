// AFPQuirkGuards.swift
// AFPServer
//
// Pure-Swift, WASI-safe Classic AFP real-hardware interoperability quirk guards:
// - Per-volume legacy 2 GB / 4 GB free-space capping for System 7 & Mac OS 8–9 (`Netatalk #3038`)
// - Per-transport UAM policies (LocalTalk / EtherTalk vs TCP/IP; `Netatalk #3280`)
// - AFP 2.x >31-char host filename CNID mangling, demangling, and drag-move preservation (`Netatalk #3574`)
//
// Authoritative references:
// - *Inside AppleTalk, Second Edition* (1990), Ch. 13:
//   - pp. 13-10, 13-102–13-103 (`FPGetVolParms` / `FPOpenVol` 32-bit Bytes Free & Bytes Total)
//   - pp. 13-14–13-16 (31-byte Mac HFS LongName limit & permanent Fixed Directory IDs / CNIDs)
//   - pp. 13-28–13-30, 13-95–13-97, 13-104–13-105 (`FPGetSrvrInfo` UAMs & `FPLogin`)
//   - pp. 13-111–13-113 (`FPMoveAndRename`)
// - *AppleTalk Filing Protocol Version 2.1* (pp. 3–8)
// - *Inside Macintosh: Operating System Utilities*, Gestalt Manager (`gestaltFSSupports4GBVols`)
// - `docs/reverse-engineering/06-afp-appleshare.md` (§2, §5.4, §5.5)

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import Utilities

// MARK: - Legacy Volume Space Capping (Netatalk #3038)

/// Per-volume legacy free-space / total-space cap reported in `FPOpenVol` (`0x18`) and
/// `FPGetVolParms` (`0x11`) to prevent integer overflow or implausible free-space calculations
/// on vintage Macintosh clients (`Netatalk #3038`).
///
/// - ``none``: Default. 32-bit `BytesFree`/`BytesTotal` clamp safely to `Int32.max` (~2 GiB − 1)
///   for System 7 signed `LongInt` compatibility, while the 64-bit `ExtBytesFree`/
///   `ExtBytesTotal` report true host capacity (to AFP 2.2/2.3 clients, free space only).
/// - ``cap2GB``: Caps BOTH 32-bit AND 64-bit `BytesFree`/`BytesTotal` to `Int32.max`
///   (`0x7FFF_FFFF` = 2,147,483,647 bytes) for System 7.0–7.1 and vintage installers that
///   reject volumes reporting >= 2 GiB free.
/// - ``cap4GB``: Caps BOTH 32-bit AND 64-bit `BytesFree`/`BytesTotal` to `0xFFFF_F000`
///   (`4 GiB - 4 KiB` = 4,294,963,200 bytes, block-aligned below `UInt32.max`) for
///   System 7.5–Mac OS 9 / AppleShare 3.7.4 clients (`gestaltFSSupports4GBVols`).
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
        switch trimWhitespace(raw).lowercased() {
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

/// Underlying wire transport class of an AFP session or `FPGetSrvrInfo` query, used to enforce
/// per-transport UAM security policies (`Netatalk #3280`).
public enum AFPTransportKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    /// Non-extended LocalTalk link (TashTalk USB LocalTalk or LToUDP multicast).
    case localTalk = "localtalk"
    /// Extended AppleTalk link (EtherTalk Phase 1/2, AURP, or P2P over ASP).
    case etherTalk = "ethertalk"
    /// AFP-over-TCP/IP (DSI, default TCP port 548).
    case tcp = "tcp"
}

/// Per-transport User Authentication Method (UAM) policy controlling which UAMs are advertised
/// in `FPGetSrvrInfo` and accepted in `FPLogin` / `FPLoginExt` / `FPChangePassword` on each
/// transport (`Netatalk #3280`; *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-28–13-30, 13-95, 13-104).
///
/// Enables real-world mixed retro/modern deployments where vintage System 6/7/8 Macs on a
/// physical LocalTalk/EtherTalk segment can use `"No User Authent"`, `"Cleartxt Passwrd"`, or
/// `"2-Way Randnum exchange"` while TCP/IP (port 548) strictly requires `"DHX2"`.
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
        switch trimWhitespace(raw).lowercased() {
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
            let token = trimWhitespace(rawToken)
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

/// Deterministic AFP 2.x ≤31-byte CNID filename mangler and demangler (`Netatalk #3574`).
///
/// Per *Inside AppleTalk, Second Edition* Ch. 13 (p. 13-14), AFP 1.1–2.x `LongName` fields are
/// capped at **31 bytes**. When a host POSIX directory contains a file or folder whose encoded
/// Mac script name exceeds 31 bytes (e.g. `"this file has a very long name with more than 30 characters.txt"`):
/// The same goes for a name with characters that the script lacks: shown with `?` for each, two
/// files could get one name, and the server could not tell which file a client means.
/// 1. `mangledName(for:nodeID:encoding:)` produces a unique, deterministic ≤31-byte name carrying
///    the item's hex CNID suffix `#<HEX>[.<ext>]` (e.g. `"this file has a very l#789F.txt"`),
///    never splitting multi-byte Shift-JIS characters.
/// 2. `parseMangledCNID(from:)` extracts the hex CNID so AFP 2.x lookups, fork opens, deletes,
///    and moves resolve directly back to the real host >31-char entry.
/// 3. `isMangledMoveWithoutRename(...)` detects when an AFP 2.x Finder drag-move sends
///    `FPMoveAndRename` with `newName == oldMangledName` so the server preserves the full
///    >31-char host filename instead of overwriting it with the mangled `#<HEX>` name (`Netatalk #3574`).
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

private func trimWhitespace(_ s: String) -> String {
    var slice = s[...]
    while let f = slice.first, f.isWhitespace { slice = slice.dropFirst() }
    while let l = slice.last, l.isWhitespace { slice = slice.dropLast() }
    return String(slice)
}
