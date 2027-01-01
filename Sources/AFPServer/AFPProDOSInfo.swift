// AFPProDOSInfo.swift
// AFPServer
//
// Negotiated AFP server protocol version semantics and 6-byte ProDOS Info
// wire codec + bidirectional FinderInfo <-> ProDOSInfo derivation for
// System 6.0.x (AFP 1.1) and Apple IIgs GS/OS (AFP 1.1 / 2.0+).
//
// Authoritative Specifications:
// - *Inside AppleTalk, Second Edition* (1990), Chapter 13 (AppleTalk Filing Protocol):
//   - Version strings & negotiation: pp. 13-8–13-9, 13-28, 13-104–13-105
//   - ProDOS Information (6-byte wire layout, Figure 13-4) & FinderInfo <-> ProDOSInfo
//     mapping tables: pp. 13-18–13-20
//   - File & Directory attribute bitmasks & AFP 1.1 ReadOnly consistency rule: pp. 13-17, 13-20–13-21
//   - File & Directory parameter bitmaps: pp. 13-83–13-88
//   - Result codes (AFP 1.1 vs 2.0): Appendix C, pp. C-15–C-16
// - *AppleTalk Filing Protocol Version 2.1* (1992): pp. 1–14, 28–30
// - Binary verification (`docs/reverse-engineering/06-afp-appleshare.md` §5.1, §5.5):
//   `ASIP 6.2.0` (`Login__10AFPRequest @ 1007f708`, `AddVolParam__10AFPRequest @ 10078050`).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

// MARK: - Negotiated AFP Server Protocol Version

/// Canonical AFP protocol version negotiated by an ``AFPSessionHandler`` during `FPLogin`.
///
/// Ordered monotonically from oldest (`.afp11`) to newest (`.afp23`) so command gating,
/// bitmap validation, attribute masking, and result-code downgrading (`kFPVolLocked` /
/// `kFPObjectLocked` → `kFPAccessDenied` on AFP 1.1) use exact version comparisons rather
/// than fragile substring checks.
///
/// Spec citations:
/// - *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-8–13-9, 13-28, 13-104–13-105
/// - *AFP Version 2.1* p. 1
/// - `ASIP 6.2.0` (`Login__10AFPRequest @ 1007f708`) & `ASIP 6.3.3` (`100825c4`)
public enum AFPServerProtocolVersion: Int, Comparable, Sendable, CaseIterable {
    /// `"AFPVersion 1.1"` — System 6.0.x (AppleShare 1.1 / 2.0 fallback), Apple IIgs (GS/OS / Workstation Card).
    case afp11 = 11
    /// `"AFPVersion 2.0"` — System 6.0.x AppleShare 2.0, System 7.0, Apple IIgs GS/OS (adds `ProDOSInfo`, `FPGetUserInfo`, `FPChangePassword`, `-5031`/`-5032`).
    case afp20 = 20
    /// `"AFPVersion 2.1"` — System 7.1–7.6 / AppleShare 3.0 (adds `FPGetSrvrMsg`, File IDs, `FPCatSearch`, password expiration codes `-5040..-5045`).
    case afp21 = 21
    /// `"AFP2.2"` / `"AFPVersion 2.2"` — Mac OS 8.1–9.2.2 / AppleShare 3.7–3.9 (adds TCP/DSI, 64-bit volume sizes `0x0200`/`0x0400`, `BlockSize` `0x0800`).
    case afp22 = 22
    /// `"AFP2.3"` — AppleShare IP 6.3.3+.
    case afp23 = 23
    /// `"AFPX03"` / `"AFP3.0"` — Mac OS X 10.0–10.1 (adds TCP-only UTF-8 names, 64-bit file I/O, `FPLoginExt`, `FPEnumerateExt`).
    case afp30 = 30
    /// `"AFP3.1"` — Mac OS X 10.2–10.3 (adds `FPEnumerateExt2`, `FPGetSessionToken` with time/ID, DHX2 UAM).
    case afp31 = 31
    /// `"AFP3.2"` — Mac OS X 10.4–10.6 (adds `FPZzzzz`, `FPSyncDir`/`FPSyncFork`, extended attributes/ACLs optional).
    case afp32 = 32

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// `true` for AFP 3.0+ (`"AFPX03"`, `"AFP3.1"`, `"AFP3.2"`), which run exclusively over TCP/DSI
    /// and enable UTF-8 pathnames, 64-bit fork lengths/offsets, and `FPLoginExt`.
    public var isAFP3: Bool {
        self >= .afp30
    }

    /// Parse a wire `AFPVersion` Pascal string from `FPLogin` (`0x12`) or `FPLoginExt` (`0x3F`),
    /// comparing case-insensitively per *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-28,
    /// *Apple Filing Protocol Reference* (AFP 3.0–3.2), and `ASIP 6.2.0` (`Login__10AFPRequest @ 1007f708`).
    ///
    /// Returns `nil` for unknown or unsupported version strings (caller returns `kFPBadVersNum -5003`).
    public init?(wireString: String) {
        if MacRomanFastRelString.equal(wireString, "AFPVersion 1.1") {
            self = .afp11
        } else if MacRomanFastRelString.equal(wireString, "AFPVersion 2.0")
                    || MacRomanFastRelString.equal(wireString, "AFP2.0") {
            self = .afp20
        } else if MacRomanFastRelString.equal(wireString, "AFPVersion 2.1")
                    || MacRomanFastRelString.equal(wireString, "AFP2.1") {
            self = .afp21
        } else if MacRomanFastRelString.equal(wireString, "AFP2.2")
                    || MacRomanFastRelString.equal(wireString, "AFPVersion 2.2") {
            self = .afp22
        } else if MacRomanFastRelString.equal(wireString, "AFP2.3") {
            self = .afp23
        } else if MacRomanFastRelString.equal(wireString, "AFPX03")
                    || MacRomanFastRelString.equal(wireString, "AFP3.0") {
            self = .afp30
        } else if MacRomanFastRelString.equal(wireString, "AFP3.1") {
            self = .afp31
        } else if MacRomanFastRelString.equal(wireString, "AFP3.2") {
            self = .afp32
        } else {
            return nil
        }
    }

    /// Valid File Bitmap bits for read calls (`FPGetFileDirParms`, `FPEnumerate`, `FPEnumerateExt`,
    /// `FPEnumerateExt2`, `FPOpenFork`, `FPGetForkParms`, `FPGetAPPL`) under this AFP version.
    ///
    /// - AFP 1.1: bits `0..10` (`0x07FF`); bit 13 (`ProDOSInfo`) did not exist yet (*Inside AppleTalk* p. 13-83).
    /// - AFP 2.0–2.3: bits `0..10` plus bit 13 `ProDOSInfo` (`0x27FF`).
    /// - AFP 3.0+: bits `0..11` plus `13..15` (`0xEFFF`), adding bit 11 (`ExtDataForkLen`),
    ///   bit 13 (`UTF8Name`, replacing `ProDOSInfo`), bit 14 (`ExtRsrcForkLen`), and bit 15 (`UnixPrivs`).
    ///   Bit 12 (`0x1000`) is reserved/undefined in the AFP 3.x File Parameters Bitmap (bit 12 is
    ///   `AccessRights` on directories only; verified against *Apple Filing Protocol Reference*
    ///   and Netatalk `afp_spectest` `FPGetFileDirParms:test132`).
    public var validFileBitmapMask: UInt16 {
        if self >= .afp30 { return 0xEFFF }
        return self == .afp11 ? 0x07FF : 0x27FF
    }

    /// Valid Directory Bitmap bits for read calls (`FPGetFileDirParms`, `FPEnumerate`,
    /// `FPEnumerateExt`, `FPEnumerateExt2`) under this AFP version.
    ///
    /// - AFP 1.1: bits `0..12` (`0x1FFF`); bit 13 (`ProDOSInfo`) did not exist yet (*Inside AppleTalk* p. 13-84).
    /// - AFP 2.0–2.3: bits `0..13` (`0x3FFF`).
    /// - AFP 3.0+: bits `0..13` (with bit 13 = `UTF8Name`) plus bit 15 (`UnixPrivs`) → `0xBFFF`
    ///   (bit 14 is undefined on directories).
    public var validDirectoryBitmapMask: UInt16 {
        if self >= .afp30 { return 0xBFFF }
        return self == .afp11 ? 0x1FFF : 0x3FFF
    }

    /// Valid settable bitmap bits for `FPSetFileDirParms` (`0x23`) and `FPSetFileParms` (`0x1E`).
    ///
    /// - Common bits (`0x003D`): Attributes (0), CreationDate (2), ModDate (3), BackupDate (4), FinderInfo (5).
    /// - AFP 2.0–2.3 adds ProDOSInfo (bit 13, `0x2000`) → `0x203D` (*Inside AppleTalk* pp. 13-135, 13-138).
    /// - AFP 3.0+ replaces bit 13 with read-only `UTF8Name` and adds `UnixPrivs` (bit 15, `0x8000`) → `0x803D`.
    public var validSetFileBitmapMask: UInt16 {
        if self >= .afp30 { return 0x803D }
        return self == .afp11 ? 0x003D : 0x203D
    }

    /// Valid settable bitmap bits for `FPSetDirParms` (`0x1D`).
    ///
    /// - AFP 1.1 (`0x1C3D`): Attributes (0), Dates (2..4), FinderInfo (5), OwnerID (10), GroupID (11), AccessRights (12).
    /// - AFP 2.0–2.3 (`0x3C3D`): adds ProDOSInfo (bit 13, `0x2000`) (*Inside AppleTalk* p. 13-132).
    /// - AFP 3.0+ (`0x9C3D`): replaces bit 13 with read-only `UTF8Name` and adds `UnixPrivs` (bit 15, `0x8000`).
    public var validSetDirBitmapMask: UInt16 {
        if self >= .afp30 { return 0x9C3D }
        return self == .afp11 ? 0x1C3D : 0x3C3D
    }

    /// Mask an internal file/directory attributes word for wire encoding to a client
    /// speaking this AFP version (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-17, 13-20–13-21;
    /// *AFP Version 2.1* pp. 5–6).
    ///
    /// - **AFP 1.1 file**: defines ONLY bits 0 (`Invisible`), 1 (`MultiUser`), 3 (`DAlreadyOpen`),
    ///   4 (`RAlreadyOpen`), and 5 (`ReadOnly`). Per p. 13-21, `ReadOnly` MUST be reported as
    ///   `WriteInhibit (0x0020) | RenameInhibit (0x0080) | DeleteInhibit (0x0100)`, and all other
    ///   11 bits MUST be `0`.
    /// - **AFP 1.1 directory**: defines ONLY bit 0 (`Invisible`, `0x0001`).
    /// - **AFP 2.0 directory**: masks out AFP 2.1-only bits (`IsExpFolder`, `Mounted`, `InExpFolder`).
    public func wireAttributes(raw: UInt16, isDirectory: Bool) -> UInt16 {
        if isDirectory {
            switch self {
            case .afp11:
                // AFP 1.1 directories define only bit 0 (Invisible); bits 1..15 must be 0 (p. 13-17).
                return raw & 0x0001
            case .afp20:
                // AFP 2.0 directories: Invisible (0), System (2), BackupNeeded (6), RenameInhibit (7), DeleteInhibit (8).
                return raw & 0x01C5
            case .afp21, .afp22, .afp23, .afp30, .afp31, .afp32:
                // AFP 2.1+ adds IsExpFolder (1), Mounted (3), InExpFolder (4).
                return raw & 0x01DF
            }
        } else {
            switch self {
            case .afp11:
                // AFP 1.1 ReadOnly consistency rule (Inside AppleTalk p. 13-21):
                // ReadOnly (bit 5) = WriteInhibit (5) | RenameInhibit (7) | DeleteInhibit (8).
                let inhibitMask: UInt16 = 0x0020 | 0x0080 | 0x0100
                var out = raw & 0x001B // Invisible (0), MultiUser (1), DAlreadyOpen (3), RAlreadyOpen (4)
                if (raw & inhibitMask) != 0 {
                    out |= 0x0020 // ReadOnly (bit 5)
                }
                return out
            case .afp20, .afp21, .afp22, .afp23, .afp30, .afp31, .afp32:
                // AFP 2.0+ file attributes: bits 0..8 and bit 10 (CopyProtect).
                return raw & 0x05FF
            }
        }
    }

    /// Validate and normalize an incoming wire `Attributes` word from `FPSetFileParms` /
    /// `FPSetDirParms` / `FPSetFileDirParms` for this AFP version.
    ///
    /// - Returns `nil` if the client attempted to set/clear attribute bits undefined in this
    ///   AFP version (caller returns `kFPBitmapErr -5004`).
    /// - On AFP 1.1 files, setting or clearing `ReadOnly` (`0x0020`) expands to all three
    ///   AFP 2.0 inhibit bits (`WriteInhibit 0x0020 | RenameInhibit 0x0080 | DeleteInhibit 0x0100`)
    ///   per *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-21!
    public func normalizedSetAttributes(wireValue: UInt16, isDirectory: Bool) -> UInt16? {
        let setClear = wireValue & 0x8000
        let bits = wireValue & 0x7FFF

        if isDirectory {
            let allowed: UInt16 = (self == .afp11) ? 0x0001 : 0x01C5
            guard (bits & ~allowed) == 0 else { return nil }
            return setClear | bits
        } else {
            if self == .afp11 {
                // AFP 1.1 settable file attributes: Invisible (0x0001), MultiUser (0x0002), ReadOnly (0x0020).
                let allowed: UInt16 = 0x0023
                guard (bits & ~allowed) == 0 else { return nil }
                var expanded = bits
                // Inside AppleTalk p. 13-21: setting/clearing ReadOnly (bit 5) must set/clear
                // WriteInhibit (5), RenameInhibit (7), and DeleteInhibit (8) together.
                if (expanded & 0x0020) != 0 {
                    expanded |= 0x0080 | 0x0100
                }
                return setClear | expanded
            } else {
                // AFP 2.0+ settable file attributes: Invisible (0), MultiUser (1), System (2),
                // WriteInhibit (5), BackupNeeded (6), RenameInhibit (7), DeleteInhibit (8).
                // (DAlreadyOpen 3, RAlreadyOpen 4, and CopyProtect 10 are read-only.)
                let allowed: UInt16 = 0x01E7
                guard (bits & ~allowed) == 0 else { return nil }
                return setClear | bits
            }
        }
    }
}

// MARK: - ProDOS Info (AFP 2.0+ Bit 13, 6 Bytes — Apple IIgs GS/OS)

/// 6-byte ProDOS file/directory type metadata (`ProDOS Info`, bitmap bit 13 `0x2000`)
/// used by Apple IIgs (GS/OS) and Apple II ProDOS workstations over AFP 2.0+.
///
/// Exact 6-byte wire format (*Inside AppleTalk, Second Edition* Ch. 13 p. 13-18, Figure 13-4):
/// ```
/// Offset  Size  Field
/// 0       1     ProDOS File Type (ProDOS-8 1-byte file type; $0F for directories)
/// 1       1     0x00 (reserved high byte of 2-byte File Type)
/// 2       1     ProDOS Aux Type low byte (little-endian 6502 byte order!)
/// 3       1     ProDOS Aux Type high byte
/// 4..5    2     0x00, 0x00 (reserved high bytes of 4-byte Aux Type)
/// ```
///
/// Note: `ProDOS Info` was added in AFP 2.0; on AFP 1.1 sessions, bit 13 (`0x2000`) is
/// invalid and returns `kFPBitmapErr (-5004)`.
public struct AFPProDOSInfo: Sendable, Equatable {
    /// Fixed wire size of the AFP `ProDOS Info` parameter (6 bytes).
    public static let wireLength = 6

    /// Standard ProDOS file type for directories (`$0F`, *Inside AppleTalk* p. 13-18).
    public static let directoryFileType: UInt8 = 0x0F

    /// Default ProDOS auxiliary type for newly created directories (`$0200`, *Inside AppleTalk* p. 13-18).
    public static let defaultDirectoryAuxType: UInt16 = 0x0200

    /// 1-byte ProDOS-8 / GS/OS file type (e.g. `$04` TXT, `$06` BIN, `$0F` DIR, `$B3` S16, `$FF` SYS).
    public var fileType: UInt8
    /// Reserved high byte of the 2-byte File Type field (normally `0x00`).
    public var fileTypeHigh: UInt8
    /// 2-byte ProDOS-8 / GS/OS auxiliary type (encoded little-endian on the wire).
    public var auxType: UInt16
    /// Reserved upper 2 bytes of the 4-byte Aux Type field (normally `0x0000`).
    public var auxTypeHigh: UInt16

    public init(
        fileType: UInt8,
        auxType: UInt16,
        fileTypeHigh: UInt8 = 0,
        auxTypeHigh: UInt16 = 0
    ) {
        self.fileType = fileType
        self.fileTypeHigh = fileTypeHigh
        self.auxType = auxType
        self.auxTypeHigh = auxTypeHigh
    }

    /// Default directory ProDOS Info (`fileType = $0F`, `auxType = $0200`; *Inside AppleTalk* p. 13-18).
    public static let defaultDirectory = AFPProDOSInfo(
        fileType: directoryFileType,
        auxType: defaultDirectoryAuxType
    )

    /// Decode a 6-byte wire `ProDOS Info` block (Figure 13-4, little-endian 6502 byte order).
    public init?(wireData: Data) {
        guard wireData.count == Self.wireLength else { return nil }
        let b = wireData.startIndex
        self.fileType = wireData[b]
        self.fileTypeHigh = wireData[b + 1]
        // Little-endian 2-byte aux type at bytes 2..3 (Figure 13-4, p. 13-18).
        self.auxType = UInt16(wireData[b + 2]) | (UInt16(wireData[b + 3]) << 8)
        self.auxTypeHigh = UInt16(wireData[b + 4]) | (UInt16(wireData[b + 5]) << 8)
    }

    /// Encode to the exact 6-byte wire `ProDOS Info` block (Figure 13-4, p. 13-18).
    public var wireData: Data {
        Data([
            fileType,
            fileTypeHigh,
            UInt8(auxType & 0xFF),
            UInt8((auxType >> 8) & 0xFF),
            UInt8(auxTypeHigh & 0xFF),
            UInt8((auxTypeHigh >> 8) & 0xFF),
        ])
    }

    /// Derive `AFPProDOSInfo` from 32-byte Macintosh `FinderInfo` per the Finder-to-ProDOS
    /// mapping table in *Inside AppleTalk, Second Edition* Ch. 13 pp. 13-19–13-20.
    ///
    /// Mapping rules:
    /// - `fdType == 'TEXT'` (any creator) → `fileType = $04`, `auxType = $0000`
    /// - `fdCreator == 'pdos'` & `fdType == 'PSYS'` → `$FF`, `existingAuxType`
    /// - `fdCreator == 'pdos'` & `fdType == 'PS16'` → `$B3`, `existingAuxType`
    /// - `fdCreator == 'pdos'` & `fdType == 'BINA'` → `$00`, `existingAuxType`
    /// - `fdCreator == 'pdos'` & `fdType == 'p' X Y1 Y2` (Special Format #1) → `fileType = X`, `auxType = (Y1 << 8) | Y2`
    /// - `fdCreator == 'pdos'` & `fdType == 'XX  '` (Special Format #2, 2 ASCII hex digits + 2 spaces) → `fileType = 0xXX`, `existingAuxType`
    /// - All others → `fileType = $00`, `auxType = $0000`
    public static func derivedFromFinderInfo(_ finderInfo: Data, existingAuxType: UInt16 = 0) -> AFPProDOSInfo {
        guard finderInfo.count >= 8 else {
            return AFPProDOSInfo(fileType: 0x00, auxType: 0x0000)
        }
        let b = finderInfo.startIndex
        let t0 = finderInfo[b]
        let t1 = finderInfo[b + 1]
        let t2 = finderInfo[b + 2]
        let t3 = finderInfo[b + 3]
        let c0 = finderInfo[b + 4]
        let c1 = finderInfo[b + 5]
        let c2 = finderInfo[b + 6]
        let c3 = finderInfo[b + 7]

        // 'TEXT' with any creator -> ProDOS text ($04 / $0000)
        if t0 == 0x54 && t1 == 0x45 && t2 == 0x58 && t3 == 0x54 {
            return AFPProDOSInfo(fileType: 0x04, auxType: 0x0000)
        }

        // Remaining rules require fdCreator == 'pdos' (0x70 0x64 0x6F 0x73)
        let isPDOS = (c0 == 0x70 && c1 == 0x64 && c2 == 0x6F && c3 == 0x73)
        if isPDOS {
            // 'PSYS' -> ProDOS-8 application ($FF, aux unchanged)
            if t0 == 0x50 && t1 == 0x53 && t2 == 0x59 && t3 == 0x53 {
                return AFPProDOSInfo(fileType: 0xFF, auxType: existingAuxType)
            }
            // 'PS16' -> ProDOS-16 / GS/OS application ($B3, aux unchanged)
            if t0 == 0x50 && t1 == 0x53 && t2 == 0x31 && t3 == 0x36 {
                return AFPProDOSInfo(fileType: 0xB3, auxType: existingAuxType)
            }
            // 'BINA' -> Unknown ($00, aux unchanged)
            if t0 == 0x42 && t1 == 0x49 && t2 == 0x4E && t3 == 0x41 {
                return AFPProDOSInfo(fileType: 0x00, auxType: existingAuxType)
            }
            // Special Format #1: 'p' X Y1 Y2 (high order byte first, p. 13-20)
            if t0 == 0x70 {
                let aux = (UInt16(t2) << 8) | UInt16(t3)
                return AFPProDOSInfo(fileType: t1, auxType: aux)
            }
            // Special Format #2: 'XX  ' (two ASCII hex digits followed by two spaces, p. 13-20)
            if t2 == 0x20 && t3 == 0x20,
               let hi = Self.hexNibble(t0),
               let lo = Self.hexNibble(t1) {
                return AFPProDOSInfo(fileType: (hi << 4) | lo, auxType: existingAuxType)
            }
        }

        return AFPProDOSInfo(fileType: 0x00, auxType: 0x0000)
    }

    /// Derive `AFPProDOSInfo` for a file, falling back to its name when it has no Finder type.
    ///
    /// Files copied from an archive or a Linux folder have no type. ProDOS 8 will only start a program
    /// of type `$FF` (SYS), and its own convention names those programs `*.SYSTEM` (*ProDOS 8 Technical
    /// Reference Manual*, "Writing a ProDOS System Program"; they load at `$2000`); the kernel itself is `PRODOS`. Without
    /// the type, Apple's File Server Log On V1.5 stops with "This path does not contain a ProDOS 8
    /// startup application".
    public static func derived(fromFinderInfo finderInfo: Data, fileName: String) -> AFPProDOSInfo {
        let name = fileName.uppercased()
        if !finderInfo.prefix(8).contains(where: { $0 != 0 }), name == "PRODOS" || name.hasSuffix(".SYSTEM") {
            return AFPProDOSInfo(fileType: 0xFF, auxType: 0x2000)
        }
        return derivedFromFinderInfo(finderInfo)
    }

    /// Derive a 32-byte Macintosh `FinderInfo` block from this `AFPProDOSInfo` per the
    /// ProDOS-to-Finder mapping table in *Inside AppleTalk, Second Edition* Ch. 13 p. 13-19,
    /// preserving bytes `8..<32` (Finder flags, coordinates, FXInfo) from `existingFinderInfo`.
    ///
    /// - Parameter keepingAuxType: The Finder type is all that gets stored. The table's names for applications and for
    ///   the unknown type have no room for an auxiliary type, so one that isn't zero then goes into the general form
    ///   `'p' X YY`, which ``derivedFromFinderInfo(_:existingAuxType:)`` reads for every type.
    public func applyingToFinderInfo(_ existingFinderInfo: Data, keepingAuxType: Bool = false) -> Data {
        var out = Data(existingFinderInfo.prefix(32))
        if out.count < 32 {
            out.append(Data(count: 32 - out.count))
        }

        let fdType: [UInt8]
        // A file that has the general form keeps it, or a server that stores both would keep the old auxiliary type when
        // a zero replaces it. Only 'TEXT' always means zero.
        let hasGeneralForm = out.prefix(1) == Data([0x70]) && out.dropFirst(4).prefix(4) == Data([0x70, 0x64, 0x6F, 0x73])
        switch (fileType, auxType) {
        case _ where keepingAuxType && (auxType != 0 || hasGeneralForm && fileType != 0x04):
            fdType = [0x70, fileType, UInt8(auxType >> 8), UInt8(auxType & 0xFF)]
        case (0x04, 0x0000):
            // ProDOS text -> 'TEXT'
            fdType = [0x54, 0x45, 0x58, 0x54]
        case (0xFF, _):
            // ProDOS-8 application -> 'PSYS'
            fdType = [0x50, 0x53, 0x59, 0x53]
        case (0xB3, _):
            // ProDOS-16 / GS/OS application -> 'PS16'
            fdType = [0x50, 0x53, 0x31, 0x36]
        case (0x00, _):
            // Unknown -> 'BINA'
            fdType = [0x42, 0x49, 0x4E, 0x41]
        default:
            // All others -> 'p' X YY (auxType high-order byte first, p. 13-19)
            fdType = [0x70, fileType, UInt8((auxType >> 8) & 0xFF), UInt8(auxType & 0xFF)]
        }

        // All ProDOS-to-Finder mappings set fdCreator to 'pdos' (0x70 0x64 0x6F 0x73).
        let fdCreator: [UInt8] = [0x70, 0x64, 0x6F, 0x73]
        for i in 0..<4 {
            out[out.startIndex + i] = fdType[i]
            out[out.startIndex + 4 + i] = fdCreator[i]
        }
        return out
    }

    private static func hexNibble(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case 0x30...0x39: return ascii - 0x30          // '0'..'9'
        case 0x41...0x46: return ascii - 0x41 + 10     // 'A'..'F'
        case 0x61...0x66: return ascii - 0x61 + 10     // 'a'..'f'
        default: return nil
        }
    }
}
