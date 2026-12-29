// AFPCatSearch.swift
// AFPProtocol
//
// Wire codec and search-specification models for `FPCatSearch` (opcode 43 / 0x2B, AFP 2.1+)
// and `FPCatSearchExt` (opcode 67 / 0x43, AFP 3.0+).
//
// Authoritative Specifications:
// - *AppleTalk Filing Protocol Version 2.1* (1992):
//   - `SupportsCatSearch` volume attribute bit 3 (`0x0008`): p. 8 (PDF p. 12)
//   - `afpCatSearch` request/reply layout, bitmaps, `CatPosition`, `Spec1`/`Spec2`, and
//     error semantics (`kFPEOFError` -5009, `kFPCatalogChanged` -5037): pp. 22–28
// - *Inside AppleTalk, Second Edition* (1990), Chapter 13:
//   - Attributes, dates (signed seconds since 2000-01-01 00:00:00), and parameter packing
//     order: pp. 13-17, 13-20–13-22, 13-46–13-47, 13-83–13-88
// - *Apple Filing Protocol Reference* (AFP 3.0+):
//   - `FPCatSearchExt` (opcode 67): 2-byte `StructLength` in `Spec1`/`Spec2` and reply records,
//     `kFPUTF8NameBit` (bit 13, `0x2000`), `kFPExtDataForkLenBit` (bit 11, `0x0800`),
//     `kFPExtRsrcForkLenBit` (bit 14, `0x4000`), and full AFP 3.x result bitmaps.
// - Cross-verified against Netatalk `etc/afpd/catsearch.c` and Wireshark
//   `epan/dissectors/packet-afp.c` (`catsearch_spec`, `query_catsearch`, `reply_catsearch`,
//   `loop_record`, and `parse_UTF8_filename` OS X `spec2` quirks).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

// MARK: - Decode Errors

/// Errors produced when decoding an `FPCatSearch` or `FPCatSearchExt` request or reply.
///
/// Maps directly to AFP result codes defined in *AFP Version 2.1* pp. 23–24, 28 and
/// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-47.
public enum AFPCatSearchCodecError: Error, Sendable, Equatable {
    /// Invalid or malformed wire parameters, truncated buffer, non-zero `Reserved`,
    /// `ReqMatches == 0`, or out-of-bounds specification offset/length (`kFPParamErr`, `-5019`).
    case paramErr(String)
    /// Invalid bit combination in `FileRsltBitmap`, `DirRsltBitmap`, or `RequestBitmap`
    /// (`kFPBitmapErr`, `-5004`).
    case bitmapErr(String)
}

// MARK: - Bitmaps & Wire Constants

/// Bitmap constants and validation masks for `FPCatSearch` (`0x2B`) and `FPCatSearchExt` (`0x43`).
///
/// Spec citations:
/// - *AFP Version 2.1* pp. 24–26 (result bitmaps & three `RequestBitmap` mode tables)
/// - *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-83–13-84 (File/Directory parameter bit positions)
/// - *Apple Filing Protocol Reference* (AFP 3.0+ extended fork lengths and UTF-8 names)
public enum AFPCatSearchBitmap {
    /// `FPCatSearch` command opcode (`43` / `0x2B`, AFP 2.1+; *AFP Version 2.1* p. 27).
    public static let catSearchOpcode: UInt8 = 43
    /// `FPCatSearchExt` command opcode (`67` / `0x43`, AFP 3.0+; *Apple Filing Protocol Reference*).
    public static let catSearchExtOpcode: UInt8 = 67

    /// High-word `RequestBitmap` bit 31 (`0x80000000`): `0` = full name match, `1` = partial
    /// (substring) name match (*AFP Version 2.1* pp. 24, 26).
    public static let partialName: UInt32 = 0x8000_0000

    // Low-word `RequestBitmap` / ResultBitmap bits (ascending wire packing order):
    /// Bit 0 (`0x0001`): File or Directory Attributes (2B `UInt16`; invalid when searching both files & dirs).
    public static let attributes: UInt16 = 0x0001
    /// Bit 1 (`0x0002`): Parent Directory ID (4B `UInt32`).
    public static let parentDirID: UInt16 = 0x0002
    /// Bit 2 (`0x0004`): Creation Date (4B signed `Int32`, seconds since 2000-01-01 00:00:00).
    public static let creationDate: UInt16 = 0x0004
    /// Bit 3 (`0x0008`): Modification Date (4B signed `Int32`, seconds since 2000-01-01 00:00:00).
    public static let modificationDate: UInt16 = 0x0008
    /// Bit 4 (`0x0010`): Backup Date (4B signed `Int32`; `0x80000000` = never backed up).
    public static let backupDate: UInt16 = 0x0010
    /// Bit 5 (`0x0020`): Finder Info (32 raw bytes, masked bit-for-bit by `Spec2`).
    public static let finderInfo: UInt16 = 0x0020
    /// Bit 6 (`0x0040`): MacRoman Long Name (2B offset to 1B-length Pascal string).
    public static let longName: UInt16 = 0x0040
    /// Bit 7 (`0x0080`): Short Name (result bitmap only; never valid in `RequestBitmap`).
    public static let shortName: UInt16 = 0x0080
    /// Bit 8 (`0x0100`): Node ID (result bitmap only; never valid in `RequestBitmap`).
    public static let nodeID: UInt16 = 0x0100
    /// Bit 9 (`0x0200`): Data Fork Length (4B `UInt32`, files only) OR Offspring Count (2B `UInt16`, dirs only).
    public static let dataForkLenOrOffspringCount: UInt16 = 0x0200
    /// Bit 10 (`0x0400`): Resource Fork Length (4B `UInt32`, files only) OR Owner ID (4B, dir result only).
    public static let rsrcForkLen: UInt16 = 0x0400
    /// Bit 11 (`0x0800`): AFP 3.0+ Extended Data Fork Length (8B `UInt64`, files only).
    public static let extDataForkLen: UInt16 = 0x0800
    /// Bit 13 (`0x2000`): AFP 3.0+ UTF-8 Name (6B slot: 2B offset + 4B pad → 4B hint + 2B length + UTF-8).
    public static let utf8Name: UInt16 = 0x2000
    /// Bit 14 (`0x4000`): AFP 3.0+ Extended Resource Fork Length (8B `UInt64`, files only).
    public static let extRsrcForkLen: UInt16 = 0x4000
    /// Bit 15 (`0x8000`): AFP 3.0+ UNIX Privileges (16B, result bitmap only).
    public static let unixPrivs: UInt16 = 0x8000

    /// Valid result bitmap bits for classic `FPCatSearch` (`0x2B`): ONLY `ParentDirID` (`0x0002`)
    /// and `LongName` (`0x0040`) (*AFP Version 2.1* p. 24).
    public static let classicResultMask: UInt16 = parentDirID | longName // 0x0042

    /// Valid `RequestBitmap` low-word mask when searching **directories only** (`FPCatSearch`, *AFP 2.1* p. 25).
    public static let classicDirsOnlyRequestMask: UInt16 = 0x027F
    /// Valid `RequestBitmap` low-word mask when searching **files only** (`FPCatSearch`, *AFP 2.1* p. 25).
    public static let classicFilesOnlyRequestMask: UInt16 = 0x067F
    /// Valid `RequestBitmap` low-word mask when searching **both files & directories** (`FPCatSearch`, *AFP 2.1* p. 25).
    /// Note: Bit 0 (`Attributes`) is explicitly disallowed when searching both.
    public static let classicBothRequestMask: UInt16 = 0x007E

    /// Valid `RequestBitmap` low-word mask when searching **directories only** (`FPCatSearchExt`, AFP 3.0+).
    public static let extDirsOnlyRequestMask: UInt16 = classicDirsOnlyRequestMask | utf8Name // 0x227F
    /// Valid `RequestBitmap` low-word mask when searching **files only** (`FPCatSearchExt`, AFP 3.0+).
    public static let extFilesOnlyRequestMask: UInt16 = classicFilesOnlyRequestMask | extDataForkLen | utf8Name | extRsrcForkLen // 0x6E7F
    /// Valid `RequestBitmap` low-word mask when searching **both files & directories** (`FPCatSearchExt`, AFP 3.0+).
    public static let extBothRequestMask: UInt16 = classicBothRequestMask | utf8Name // 0x207E

    /// Default AFP 3.0+ UTF-8 `TextEncodingHint` (`kTextEncodingMacRoman` UTF-8 hint `0x08000103`).
    public static let defaultUTF8TextEncodingHint: UInt32 = 0x0800_0103

    /// Returns the valid low-16-bit `RequestBitmap` mask for the given search mode and command variant.
    public static func validRequestMask(
        searchingFiles: Bool,
        searchingDirs: Bool,
        isExtended: Bool
    ) -> UInt16 {
        switch (searchingFiles, searchingDirs) {
        case (true, false):
            return isExtended ? extFilesOnlyRequestMask : classicFilesOnlyRequestMask
        case (false, true):
            return isExtended ? extDirsOnlyRequestMask : classicDirsOnlyRequestMask
        case (true, true):
            return isExtended ? extBothRequestMask : classicBothRequestMask
        case (false, false):
            return 0
        }
    }
}

// MARK: - Search Specification Record (`Spec1` / `Spec2`)

/// Parsed or encodable `Specification1` (lower bounds / target values) or `Specification2`
/// (upper bounds / bitwise masks) record for `FPCatSearch` / `FPCatSearchExt`.
///
/// Only fields whose corresponding bit is set in `RequestBitmap` are serialized on the wire,
/// in strict ascending bit order (*AFP Version 2.1* pp. 23, 26; *Inside AppleTalk* p. 13-47).
public struct AFPCatSearchSpec: Sendable, Equatable {
    /// Bit 0 (`0x0001`): File or Directory attributes word (`Spec1` = target bits, `Spec2` = bitmask).
    public var attributes: UInt16
    /// Bit 1 (`0x0002`): Parent Directory ID (`Spec1` = target/min, `Spec2` = max or 0 for exact).
    public var parentDirID: UInt32
    /// Bit 2 (`0x0004`): Creation Date (signed seconds since 2000-01-01 00:00:00 UTC).
    public var creationDate: Int32
    /// Bit 3 (`0x0008`): Modification Date (signed seconds since 2000-01-01 00:00:00 UTC).
    public var modificationDate: Int32
    /// Bit 4 (`0x0010`): Backup Date (signed seconds since 2000-01-01 00:00:00 UTC).
    public var backupDate: Int32
    /// Bit 5 (`0x0020`): 32-byte FinderInfo (`Spec1` = target values, `Spec2` = 32-byte bitmask).
    public var finderInfo: Data
    /// Bit 6 (`0x0040`): Raw MacRoman LongName bytes (populated in `Spec1`; nil/empty in `Spec2`).
    public var longNameBytes: [UInt8]
    /// Bit 9 (`0x0200`, dirs only): Directory Offspring Count bound (`UInt16`).
    public var offspringCount: UInt16
    /// Bit 9 (`0x0200`, files only): 32-bit Data Fork Length bound (`UInt32`).
    public var dataForkLen: UInt32
    /// Bit 10 (`0x0400`, files only): 32-bit Resource Fork Length bound (`UInt32`).
    public var rsrcForkLen: UInt32
    /// Bit 11 (`0x0800`, `FPCatSearchExt` files only): 64-bit Extended Data Fork Length bound (`UInt64`).
    public var extDataForkLen: UInt64
    /// Bit 13 (`0x2000`, `FPCatSearchExt`): UTF-8 Name string (populated in `Spec1`; nil/empty in `Spec2`).
    public var utf8Name: String
    /// Bit 13 (`0x2000`, `FPCatSearchExt`): 4-byte `TextEncodingHint` preceding the UTF-8 length.
    public var utf8EncodingHint: UInt32
    /// Bit 14 (`0x4000`, `FPCatSearchExt` files only): 64-bit Extended Resource Fork Length bound (`UInt64`).
    public var extRsrcForkLen: UInt64

    /// Convenience MacRoman string view of `longNameBytes`.
    public var longName: String {
        get { MacRomanCodec.decode(longNameBytes) ?? String(decoding: longNameBytes, as: UTF8.self) }
        set {
            let encoded = MacRomanCodec.encode(newValue) ?? MacRomanCodec.encodeWithReplacement(newValue)
            longNameBytes = Array(encoded.prefix(31))
        }
    }

    public init(
        attributes: UInt16 = 0,
        parentDirID: UInt32 = 0,
        creationDate: Int32 = 0,
        modificationDate: Int32 = 0,
        backupDate: Int32 = 0,
        finderInfo: Data = Data(count: 32),
        longName: String? = nil,
        longNameBytes: [UInt8] = [],
        offspringCount: UInt16 = 0,
        dataForkLen: UInt32 = 0,
        rsrcForkLen: UInt32 = 0,
        extDataForkLen: UInt64 = 0,
        utf8Name: String = "",
        utf8EncodingHint: UInt32 = AFPCatSearchBitmap.defaultUTF8TextEncodingHint,
        extRsrcForkLen: UInt64 = 0
    ) {
        self.attributes = attributes
        self.parentDirID = parentDirID
        self.creationDate = creationDate
        self.modificationDate = modificationDate
        self.backupDate = backupDate
        self.finderInfo = finderInfo.count == 32 ? finderInfo : Self.normalizedFinderInfo32(finderInfo)
        if let longName {
            let encoded = MacRomanCodec.encode(longName) ?? MacRomanCodec.encodeWithReplacement(longName)
            self.longNameBytes = Array(encoded.prefix(31))
        } else {
            self.longNameBytes = longNameBytes
        }
        self.offspringCount = offspringCount
        self.dataForkLen = dataForkLen
        self.rsrcForkLen = rsrcForkLen
        self.extDataForkLen = extDataForkLen
        self.utf8Name = utf8Name
        self.utf8EncodingHint = utf8EncodingHint
        self.extRsrcForkLen = extRsrcForkLen
    }

    /// Ensures a 32-byte FinderInfo buffer (zero-padded or truncated to exactly 32 bytes).
    static func normalizedFinderInfo32(_ data: Data) -> Data {
        if data.count == 32 { return data }
        var out = Data(count: 32)
        let count = min(data.count, 32)
        if count > 0 {
            out.replaceSubrange(0..<count, with: data.prefix(count))
        }
        return out
    }

    /// Encodes the specification struct body (WITHOUT the leading 2-byte `StructLength` header)
    /// in strict ascending bitmap order (*AFP Version 2.1* pp. 23, 26).
    ///
    /// Variable-length fields (`LongName`, `UTF8Name`) are appended after all fixed fields with
    /// offsets measured from byte 0 of the returned struct body (excluding the 2-byte spec header).
    ///
    /// - Parameters:
    ///   - requestBitmap: Full 32-bit `RequestBitmap` (low 16 bits determine fields).
    ///   - searchingFiles: `true` when `FileRsltBitmap != 0`.
    ///   - searchingDirs: `true` when `DirRsltBitmap != 0`.
    ///   - isExtended: `true` for `FPCatSearchExt`, `false` for `FPCatSearch`.
    ///   - isSpec2: When `true`, encodes nil name payloads per *AFP Version 2.1* p. 23.
    public func encodeBody(
        requestBitmap: UInt32,
        searchingFiles: Bool,
        searchingDirs: Bool,
        isExtended: Bool,
        isSpec2: Bool
    ) -> Data {
        let low = UInt16(requestBitmap & 0xFFFF)
        let dirsOnly = !searchingFiles && searchingDirs
        let filesOnly = searchingFiles && !searchingDirs
        var body = Data()

        if low & AFPCatSearchBitmap.attributes != 0 {
            body.append(contentsOf: attributes.bigEndianBytes)
        }
        if low & AFPCatSearchBitmap.parentDirID != 0 {
            body.append(contentsOf: parentDirID.bigEndianBytes)
        }
        if low & AFPCatSearchBitmap.creationDate != 0 {
            body.append(contentsOf: UInt32(bitPattern: creationDate).bigEndianBytes)
        }
        if low & AFPCatSearchBitmap.modificationDate != 0 {
            body.append(contentsOf: UInt32(bitPattern: modificationDate).bigEndianBytes)
        }
        if low & AFPCatSearchBitmap.backupDate != 0 {
            body.append(contentsOf: UInt32(bitPattern: backupDate).bigEndianBytes)
        }
        if low & AFPCatSearchBitmap.finderInfo != 0 {
            body.append(Self.normalizedFinderInfo32(finderInfo))
        }

        // Bit 6 (0x0040): LongName 2-byte offset placeholder patched after all fixed fields.
        var longNameOffsetPos: Int?
        if low & AFPCatSearchBitmap.longName != 0 {
            longNameOffsetPos = body.count
            body.append(contentsOf: [0, 0])
        }

        // Bit 9 (0x0200): OffspringCount (2B, dirs-only) or DataForkLen (4B, files-only).
        if low & AFPCatSearchBitmap.dataForkLenOrOffspringCount != 0 {
            if dirsOnly {
                body.append(contentsOf: offspringCount.bigEndianBytes)
            } else if filesOnly {
                body.append(contentsOf: dataForkLen.bigEndianBytes)
            }
        }

        // Bit 10 (0x0400): Resource Fork Length (4B, files-only).
        if filesOnly && (low & AFPCatSearchBitmap.rsrcForkLen != 0) {
            body.append(contentsOf: rsrcForkLen.bigEndianBytes)
        }

        // Bit 11 (0x0800): AFP 3.0+ Extended Data Fork Length (8B, files-only).
        if isExtended && filesOnly && (low & AFPCatSearchBitmap.extDataForkLen != 0) {
            body.append(contentsOf: extDataForkLen.bigEndianBytes)
        }

        // Bit 13 (0x2000): AFP 3.0+ UTF8Name 6-byte slot (2B BE offset + 4B zero pad;
        // matches Netatalk `catsearch.c` & `FPGetFileDirParms` / `FPEnumerateExt`).
        var utf8NameOffsetPos: Int?
        if isExtended && (low & AFPCatSearchBitmap.utf8Name != 0) {
            utf8NameOffsetPos = body.count
            body.append(contentsOf: [0, 0, 0, 0, 0, 0])
        }

        // Bit 14 (0x4000): AFP 3.0+ Extended Resource Fork Length (8B, files-only).
        if isExtended && filesOnly && (low & AFPCatSearchBitmap.extRsrcForkLen != 0) {
            body.append(contentsOf: extRsrcForkLen.bigEndianBytes)
        }

        // Append variable-length LongName (Pascal string) and patch offset relative to byte 0 of `body`.
        if let pos = longNameOffsetPos {
            let relOffset = UInt16(body.count)
            body[pos] = UInt8((relOffset >> 8) & 0xFF)
            body[pos + 1] = UInt8(relOffset & 0xFF)
            if isSpec2 {
                // AFP 2.1 p. 23: Specification2 must always have a nil name field.
                body.append(0x00)
            } else {
                let nameSlice = longNameBytes.prefix(255)
                body.append(UInt8(nameSlice.count))
                body.append(contentsOf: nameSlice)
            }
        }

        // Append variable-length UTF8Name (4B TextEncodingHint + 2B length + UTF-8 bytes).
        if let pos = utf8NameOffsetPos {
            let relOffset = UInt16(body.count)
            body[pos] = UInt8((relOffset >> 8) & 0xFF)
            body[pos + 1] = UInt8(relOffset & 0xFF)
            body.append(contentsOf: utf8EncodingHint.bigEndianBytes)
            if isSpec2 {
                body.append(contentsOf: UInt16(0).bigEndianBytes)
            } else {
                let utf8Bytes = Array(utf8Name.utf8.prefix(Int(UInt16.max)))
                body.append(contentsOf: UInt16(utf8Bytes.count).bigEndianBytes)
                body.append(contentsOf: utf8Bytes)
            }
        }

        // Pad Spec Struct to even length for clean 16-bit alignment on the wire.
        if body.count % 2 != 0 {
            body.append(0x00)
        }

        return body
    }

    /// Decodes one `Specification1` or `Specification2` struct body (after its 2-byte length header)
    /// with strict bounds checking on every fixed field and variable-length offset.
    ///
    /// Interoperability notes:
    /// - Tolerates both the standard 6-byte `UTF8Name` slot (`2B offset + 4B pad`, Netatalk & AFP 3.x)
    ///   and compact 2-byte `UTF8Name` slots sent by some Mac OS X `FPCatSearchExt` clients
    ///   (Wireshark `packet-afp.c:1505-1522`).
    /// - For `Spec2`, skips reading variable-length name payloads because *AFP Version 2.1* p. 23
    ///   mandates a nil name in `Spec2` and macOS X `FPCatSearchExt` has a known off-by-2 bug
    ///   on `Spec2`'s `UTF8Name` offset (Wireshark `packet-afp.c:1508`).
    public static func decodeBody(
        _ bytes: [UInt8],
        requestBitmap: UInt32,
        searchingFiles: Bool,
        searchingDirs: Bool,
        isExtended: Bool,
        isSpec2: Bool
    ) throws -> AFPCatSearchSpec {
        let low = UInt16(requestBitmap & 0xFFFF)
        let dirsOnly = !searchingFiles && searchingDirs
        let filesOnly = searchingFiles && !searchingDirs
        var spec = AFPCatSearchSpec()
        var cursor = 0

        func readUInt16() throws -> UInt16 {
            guard cursor + 2 <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("truncated UInt16 in CatSearch spec")
            }
            let val = (UInt16(bytes[cursor]) << 8) | UInt16(bytes[cursor + 1])
            cursor += 2
            return val
        }

        func readUInt32() throws -> UInt32 {
            guard cursor + 4 <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("truncated UInt32 in CatSearch spec")
            }
            let val = (UInt32(bytes[cursor]) << 24)
                | (UInt32(bytes[cursor + 1]) << 16)
                | (UInt32(bytes[cursor + 2]) << 8)
                | UInt32(bytes[cursor + 3])
            cursor += 4
            return val
        }

        func readUInt64() throws -> UInt64 {
            let hi = UInt64(try readUInt32())
            let lo = UInt64(try readUInt32())
            return (hi << 32) | lo
        }

        if low & AFPCatSearchBitmap.attributes != 0 {
            spec.attributes = try readUInt16()
        }
        if low & AFPCatSearchBitmap.parentDirID != 0 {
            spec.parentDirID = try readUInt32()
        }
        if low & AFPCatSearchBitmap.creationDate != 0 {
            spec.creationDate = Int32(bitPattern: try readUInt32())
        }
        if low & AFPCatSearchBitmap.modificationDate != 0 {
            spec.modificationDate = Int32(bitPattern: try readUInt32())
        }
        if low & AFPCatSearchBitmap.backupDate != 0 {
            spec.backupDate = Int32(bitPattern: try readUInt32())
        }
        if low & AFPCatSearchBitmap.finderInfo != 0 {
            guard cursor + 32 <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("truncated FinderInfo in CatSearch spec")
            }
            spec.finderInfo = Data(bytes[cursor..<(cursor + 32)])
            cursor += 32
        }

        var longNameOffset: UInt16?
        if low & AFPCatSearchBitmap.longName != 0 {
            longNameOffset = try readUInt16()
        }

        if low & AFPCatSearchBitmap.dataForkLenOrOffspringCount != 0 {
            if dirsOnly {
                spec.offspringCount = try readUInt16()
            } else if filesOnly {
                spec.dataForkLen = try readUInt32()
            }
        }

        if filesOnly && (low & AFPCatSearchBitmap.rsrcForkLen != 0) {
            spec.rsrcForkLen = try readUInt32()
        }

        if isExtended && filesOnly && (low & AFPCatSearchBitmap.extDataForkLen != 0) {
            spec.extDataForkLen = try readUInt64()
        }

        var utf8NameOffset: UInt16?
        var utf8SlotStart = 0
        if isExtended && (low & AFPCatSearchBitmap.utf8Name != 0) {
            utf8SlotStart = cursor
            let offset = try readUInt16()
            utf8NameOffset = offset
            let hasExtRsrc = filesOnly && (low & AFPCatSearchBitmap.extRsrcForkLen != 0)
            if hasExtRsrc {
                // Distinguish standard 6-byte UTF8Name slot (2B offset + 4B pad, total +14 before var data)
                // from compact 2-byte slot (+10 before var data) when ExtRsrcForkLen (8B) follows.
                let isCompactSlot = (offset != 0 && Int(offset) >= utf8SlotStart + 10 && Int(offset) < utf8SlotStart + 14)
                    || (utf8SlotStart + 14 > bytes.count)
                if !isCompactSlot {
                    guard cursor + 4 <= bytes.count else {
                        throw AFPCatSearchCodecError.paramErr("truncated UTF8Name pad in CatSearchExt spec")
                    }
                    cursor += 4
                }
            } else if cursor + 4 <= bytes.count && (offset == 0 || Int(offset) >= utf8SlotStart + 6) {
                cursor += 4
            }
        }

        if isExtended && filesOnly && (low & AFPCatSearchBitmap.extRsrcForkLen != 0) {
            spec.extRsrcForkLen = try readUInt64()
        }

        // Only Spec1 carries the target name strings (AFP 2.1 p. 23: Spec2 has nil name).
        if !isSpec2 {
            if let rel = longNameOffset {
                let off = Int(rel)
                guard off < bytes.count else {
                    throw AFPCatSearchCodecError.paramErr("LongName offset out of bounds")
                }
                let nameLen = Int(bytes[off])
                guard off + 1 + nameLen <= bytes.count else {
                    throw AFPCatSearchCodecError.paramErr("LongName length out of bounds")
                }
                spec.longNameBytes = Array(bytes[(off + 1)..<(off + 1 + nameLen)])
            }

            if let rel = utf8NameOffset {
                let off = Int(rel)
                guard off >= utf8SlotStart + 2, off + 6 <= bytes.count else {
                    throw AFPCatSearchCodecError.paramErr("UTF8Name offset out of bounds")
                }
                let hint = (UInt32(bytes[off]) << 24)
                    | (UInt32(bytes[off + 1]) << 16)
                    | (UInt32(bytes[off + 2]) << 8)
                    | UInt32(bytes[off + 3])
                let nameLen = (Int(bytes[off + 4]) << 8) | Int(bytes[off + 5])
                guard off + 6 + nameLen <= bytes.count else {
                    throw AFPCatSearchCodecError.paramErr("UTF8Name length out of bounds")
                }
                let rawUTF8 = Array(bytes[(off + 6)..<(off + 6 + nameLen)])
                guard let decoded = String(bytes: rawUTF8, encoding: .utf8) else {
                    throw AFPCatSearchCodecError.paramErr("invalid UTF-8 bytes in CatSearchExt spec")
                }
                spec.utf8EncodingHint = hint
                spec.utf8Name = decoded
            }
        }

        return spec
    }
}

// MARK: - Request (`FPCatSearch` / `FPCatSearchExt`)

/// Decoded or encodable `FPCatSearch` (`0x2B` / `43`) or `FPCatSearchExt` (`0x43` / `67`) request.
///
/// Wire header (36 bytes, big-endian; *AFP Version 2.1* pp. 22, 26; *Apple Filing Protocol Reference*):
/// ```
/// Offset  Size  Field
/// 0       1     CommandCode (43 = FPCatSearch, 67 = FPCatSearchExt)
/// 1       1     Pad (0x00)
/// 2       2     VolumeID (UInt16 BE)
/// 4       4     ReqMatches (UInt32 BE, > 0)
/// 8       4     Reserved (UInt32 BE, must be 0)
/// 12      16    CatPosition (opaque 16-byte cursor; bytes 0..1 == 0 starts new search)
/// 28      2     FileRsltBitmap (UInt16 BE; 0 = do not search files)
/// 30      2     DirRsltBitmap (UInt16 BE; 0 = do not search directories)
/// 32      4     RequestBitmap (UInt32 BE; bit 31 = partial name, low 16 bits = criteria)
/// 36      var   Specification1 (1B len + 1B pad + body in FPCatSearch; 2B len + body in FPCatSearchExt)
/// ...     var   Specification2 (same container framing)
/// ```
public struct AFPCatSearchRequest: Sendable, Equatable {
    /// Fixed 16-byte initial `CatPosition` (all zeros — start from beginning of volume).
    public static let initialCatPosition = Data(count: 16)

    /// `true` for `FPCatSearchExt` (opcode `67`), `false` for `FPCatSearch` (opcode `43`).
    public var isExtended: Bool
    /// Open AFP volume identifier from `FPOpenVol`.
    public var volumeID: UInt16
    /// Maximum number of matches requested in this reply (`> 0`).
    public var requestedMatches: UInt32
    /// Reserved field (must be `0` per *AFP Version 2.1* p. 23).
    public var reserved: UInt32
    /// 16-byte catalog position cursor (`catPosition[0..1] == 0x0000` starts a new search).
    public var catPosition: Data
    /// Result bitmap for matched files (`0` = do not search files).
    public var fileResultBitmap: UInt16
    /// Result bitmap for matched directories (`0` = do not search directories).
    public var dirResultBitmap: UInt16
    /// 32-bit request criteria bitmap (bit 31 = partial name, bits 0..15 = criteria fields).
    public var requestBitmap: UInt32
    /// Lower-bound / target-value specification record.
    public var spec1: AFPCatSearchSpec
    /// Upper-bound / bitwise-mask specification record.
    public var spec2: AFPCatSearchSpec

    /// `true` when `FileRsltBitmap != 0`.
    public var searchesFiles: Bool { fileResultBitmap != 0 }
    /// `true` when `DirRsltBitmap != 0`.
    public var searchesDirectories: Bool { dirResultBitmap != 0 }
    /// `true` when `RequestBitmap` bit 31 (`0x80000000`) requests partial (substring) name matching.
    public var isPartialNameMatch: Bool { (requestBitmap & AFPCatSearchBitmap.partialName) != 0 }
    /// `true` when the first 2 bytes of `catPosition` are zero (start new search; *AFP 2.1* p. 23).
    public var isFreshSearch: Bool {
        catPosition.count < 2 || (catPosition[catPosition.startIndex] == 0 && catPosition[catPosition.startIndex + 1] == 0)
    }

    public init(
        isExtended: Bool = false,
        volumeID: UInt16,
        requestedMatches: UInt32,
        reserved: UInt32 = 0,
        catPosition: Data = AFPCatSearchRequest.initialCatPosition,
        fileResultBitmap: UInt16,
        dirResultBitmap: UInt16,
        requestBitmap: UInt32,
        spec1: AFPCatSearchSpec = AFPCatSearchSpec(),
        spec2: AFPCatSearchSpec = AFPCatSearchSpec()
    ) {
        self.isExtended = isExtended
        self.volumeID = volumeID
        self.requestedMatches = requestedMatches
        self.reserved = reserved
        if catPosition.count == 16 {
            self.catPosition = catPosition
        } else {
            var padded = Data(count: 16)
            let n = min(catPosition.count, 16)
            if n > 0 { padded.replaceSubrange(0..<n, with: catPosition.prefix(n)) }
            self.catPosition = padded
        }
        self.fileResultBitmap = fileResultBitmap
        self.dirResultBitmap = dirResultBitmap
        self.requestBitmap = requestBitmap
        self.spec1 = spec1
        self.spec2 = spec2
    }

    /// Encodes the full wire command block (starting at byte 0 `CommandCode`).
    public func encode() -> Data {
        var out = Data(capacity: 128)
        out.append(isExtended ? AFPCatSearchBitmap.catSearchExtOpcode : AFPCatSearchBitmap.catSearchOpcode)
        out.append(0x00) // Pad
        out.append(contentsOf: volumeID.bigEndianBytes)
        out.append(contentsOf: requestedMatches.bigEndianBytes)
        out.append(contentsOf: reserved.bigEndianBytes)
        if catPosition.count == 16 {
            out.append(catPosition)
        } else {
            var pos = Data(count: 16)
            let n = min(catPosition.count, 16)
            if n > 0 { pos.replaceSubrange(0..<n, with: catPosition.prefix(n)) }
            out.append(pos)
        }
        out.append(contentsOf: fileResultBitmap.bigEndianBytes)
        out.append(contentsOf: dirResultBitmap.bigEndianBytes)
        out.append(contentsOf: requestBitmap.bigEndianBytes)

        let body1 = spec1.encodeBody(
            requestBitmap: requestBitmap,
            searchingFiles: searchesFiles,
            searchingDirs: searchesDirectories,
            isExtended: isExtended,
            isSpec2: false
        )
        let body2 = spec2.encodeBody(
            requestBitmap: requestBitmap,
            searchingFiles: searchesFiles,
            searchingDirs: searchesDirectories,
            isExtended: isExtended,
            isSpec2: true
        )

        if isExtended {
            // FPCatSearchExt: 2-byte big-endian StructLength (no extra pad byte) + body.
            out.append(contentsOf: UInt16(body1.count).bigEndianBytes)
            out.append(body1)
            out.append(contentsOf: UInt16(body2.count).bigEndianBytes)
            out.append(body2)
        } else {
            // FPCatSearch: 1-byte StructLength + 1-byte pad (0x00) + body (*AFP 2.1* p. 26).
            out.append(UInt8(clamping: body1.count))
            out.append(0x00)
            out.append(body1)
            out.append(UInt8(clamping: body2.count))
            out.append(0x00)
            out.append(body2)
        }

        return out
    }

    /// Decodes and validates an incoming `FPCatSearch` (`0x2B`) or `FPCatSearchExt` (`0x43`) request block.
    ///
    /// Performs full header, bitmap, and bounds validation:
    /// - Rejects truncated buffers, `ReqMatches == 0`, or non-zero `Reserved` with `.paramErr` (`-5019`).
    /// - Rejects null result bitmaps, unsupported result/request bitmap bits, or `Attributes`
    ///   when searching both files & directories with `.bitmapErr` (`-5004`).
    /// - Validates `Spec1` and `Spec2` length headers against remaining payload bytes before reading.
    ///
    /// - Parameters:
    ///   - payload: Full AFP command block starting at `CommandCode`.
    ///   - validFileResultMask: Allowed file result bitmap bits (defaults to `0x0042` for `FPCatSearch`,
    ///     `0xEFFF` for `FPCatSearchExt`).
    ///   - validDirResultMask: Allowed directory result bitmap bits (defaults to `0x0042` for `FPCatSearch`,
    ///     `0xBFFF` for `FPCatSearchExt`).
    public static func decode(
        from payload: Data,
        validFileResultMask: UInt16? = nil,
        validDirResultMask: UInt16? = nil
    ) throws -> AFPCatSearchRequest {
        let bytes = [UInt8](payload)
        // Minimum: 36-byte fixed header + at least 2 bytes for Spec1 length header.
        guard bytes.count >= 38 else {
            throw AFPCatSearchCodecError.paramErr("CatSearch request shorter than 38 bytes")
        }

        let opcode = bytes[0]
        let isExtended: Bool
        switch opcode {
        case AFPCatSearchBitmap.catSearchOpcode:
            isExtended = false
        case AFPCatSearchBitmap.catSearchExtOpcode:
            isExtended = true
        default:
            throw AFPCatSearchCodecError.paramErr("unexpected opcode \(opcode) for CatSearch")
        }

        func u16(at i: Int) -> UInt16 {
            (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
        }
        func u32(at i: Int) -> UInt32 {
            (UInt32(bytes[i]) << 24)
                | (UInt32(bytes[i + 1]) << 16)
                | (UInt32(bytes[i + 2]) << 8)
                | UInt32(bytes[i + 3])
        }

        let volumeID = u16(at: 2)
        let reqMatches = u32(at: 4)
        let reserved = u32(at: 8)
        let catPosition = Data(bytes[12..<28])
        let fileBitmap = u16(at: 28)
        let dirBitmap = u16(at: 30)
        let reqBitmap = u32(at: 32)

        // AFP 2.1 p. 23: Reserved must be 0 and ReqMatches must be > 0.
        guard reserved == 0, reqMatches > 0 else {
            throw AFPCatSearchCodecError.paramErr("invalid Reserved or ReqMatches")
        }

        // AFP 2.1 p. 24: at least one of FileRsltBitmap / DirRsltBitmap must be non-zero.
        let searchingFiles = fileBitmap != 0
        let searchingDirs = dirBitmap != 0
        guard searchingFiles || searchingDirs else {
            throw AFPCatSearchCodecError.bitmapErr("both FileRsltBitmap and DirRsltBitmap are zero")
        }

        // Validate result bitmaps against protocol-allowed masks.
        let allowedFileResult = validFileResultMask ?? (isExtended ? 0xEFFF : AFPCatSearchBitmap.classicResultMask)
        let allowedDirResult = validDirResultMask ?? (isExtended ? 0xBFFF : AFPCatSearchBitmap.classicResultMask)
        if (fileBitmap & ~allowedFileResult) != 0 || (dirBitmap & ~allowedDirResult) != 0 {
            throw AFPCatSearchCodecError.bitmapErr("unsupported bits in result bitmap")
        }

        // Validate RequestBitmap: bits 16..30 must be 0 (bit 31 = partial name; AFP 2.1 p. 24).
        if (reqBitmap & 0x7FFF_0000) != 0 {
            throw AFPCatSearchCodecError.bitmapErr("unsupported high bits in RequestBitmap")
        }
        let lowReq = UInt16(reqBitmap & 0xFFFF)
        let allowedReq = AFPCatSearchBitmap.validRequestMask(
            searchingFiles: searchingFiles,
            searchingDirs: searchingDirs,
            isExtended: isExtended
        )
        if (lowReq & ~allowedReq) != 0 {
            throw AFPCatSearchCodecError.bitmapErr("unsupported bits 0x\(String(lowReq, radix: 16)) in RequestBitmap")
        }

        // Parse Specification1 container header (2 bytes: 1B len + 1B pad in FPCatSearch; 2B BE len in FPCatSearchExt).
        var offset = 36
        let spec1Len: Int
        if isExtended {
            spec1Len = Int(u16(at: offset))
        } else {
            spec1Len = Int(bytes[offset])
        }
        offset += 2
        guard offset + spec1Len <= bytes.count else {
            throw AFPCatSearchCodecError.paramErr("Specification1 exceeds request payload")
        }
        let spec1Bytes = Array(bytes[offset..<(offset + spec1Len)])
        offset += spec1Len

        let spec1 = try AFPCatSearchSpec.decodeBody(
            spec1Bytes,
            requestBitmap: reqBitmap,
            searchingFiles: searchingFiles,
            searchingDirs: searchingDirs,
            isExtended: isExtended,
            isSpec2: false
        )

        // Parse Specification2 container (required when any ranged/masked criteria bit is set;
        // diagram on AFP 2.1 p. 26 notes "Spec 2 (if any)" when only name-only criteria are used).
        let needsSpec2 = (lowReq & ~(AFPCatSearchBitmap.longName | AFPCatSearchBitmap.utf8Name)) != 0
        let spec2: AFPCatSearchSpec
        if offset + 2 <= bytes.count {
            let spec2Len: Int
            if isExtended {
                spec2Len = Int(u16(at: offset))
            } else {
                spec2Len = Int(bytes[offset])
            }
            offset += 2
            guard offset + spec2Len <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("Specification2 exceeds request payload")
            }
            let spec2Bytes = Array(bytes[offset..<(offset + spec2Len)])
            spec2 = try AFPCatSearchSpec.decodeBody(
                spec2Bytes,
                requestBitmap: reqBitmap,
                searchingFiles: searchingFiles,
                searchingDirs: searchingDirs,
                isExtended: isExtended,
                isSpec2: true
            )
        } else if !needsSpec2 {
            spec2 = AFPCatSearchSpec()
        } else {
            throw AFPCatSearchCodecError.paramErr("missing Specification2 for ranged/masked criteria")
        }

        return AFPCatSearchRequest(
            isExtended: isExtended,
            volumeID: volumeID,
            requestedMatches: reqMatches,
            reserved: reserved,
            catPosition: catPosition,
            fileResultBitmap: fileBitmap,
            dirResultBitmap: dirBitmap,
            requestBitmap: reqBitmap,
            spec1: spec1,
            spec2: spec2
        )
    }
}

// MARK: - Reply (`FPCatSearch` / `FPCatSearchExt`)

/// One decoded match record from an `FPCatSearch` or `FPCatSearchExt` reply.
public struct AFPCatSearchMatchEntry: Sendable, Equatable {
    /// `true` if `FileDirFlag` bit 7 (`0x80`) is set (directory), `false` for file.
    public var isDirectory: Bool
    /// Bit 0 (`0x0001`): File or Directory attributes, if requested.
    public var attributes: UInt16?
    /// Bit 1 (`0x0002`): Parent Directory ID, if requested.
    public var parentDirID: UInt32?
    /// Bit 2 (`0x0004`): Creation Date, if requested.
    public var creationDate: Int32?
    /// Bit 3 (`0x0008`): Modification Date, if requested.
    public var modificationDate: Int32?
    /// Bit 4 (`0x0010`): Backup Date, if requested.
    public var backupDate: Int32?
    /// Bit 5 (`0x0020`): 32-byte Finder Info, if requested.
    public var finderInfo: Data?
    /// Bit 6 (`0x0040`): MacRoman Long Name, if requested.
    public var longName: String?
    /// Bit 7 (`0x0080`): MacRoman Short Name, if requested.
    public var shortName: String?
    /// Bit 8 (`0x0100`): Node ID (File ID / Directory ID), if requested.
    public var nodeID: UInt32?
    /// Bit 9 (`0x0200`, dirs): Offspring Count, if requested.
    public var offspringCount: UInt16?
    /// Bit 9 (`0x0200`, files): 32-bit Data Fork Length, if requested.
    public var dataForkLen: UInt32?
    /// Bit 10 (`0x0400`, files): 32-bit Resource Fork Length, if requested.
    public var rsrcForkLen: UInt32?
    /// Bit 11 (`0x0800`, AFP 3.0+ files): 64-bit Extended Data Fork Length, if requested.
    public var extDataForkLen: UInt64?
    /// Bit 13 (`0x2000`, AFP 3.0+): UTF-8 Name, if requested.
    public var utf8Name: String?
    /// Bit 14 (`0x4000`, AFP 3.0+ files): 64-bit Extended Resource Fork Length, if requested.
    public var extRsrcForkLen: UInt64?

    public init(isDirectory: Bool) {
        self.isDirectory = isDirectory
    }
}

/// Decoded `FPCatSearch` (`0x2B`) or `FPCatSearchExt` (`0x43`) reply payload.
///
/// Reply wire format (*AFP Version 2.1* pp. 22, 26; *Apple Filing Protocol Reference*;
/// cross-verified against Netatalk `etc/afpd/catsearch.c:rslt_add` and Wireshark `packet-afp.c:loop_record`):
/// ```
/// Offset  Size  Field
/// 0       16    CatPosition (updated opaque 16-byte continuation cursor)
/// 16      2     FileRsltBitmap (echoed UInt16 BE)
/// 18      2     DirRsltBitmap (echoed UInt16 BE)
/// 20      4     ActualCount (UInt32 BE)
/// 24      var   ResultsRecord[ActualCount]
/// ```
///
/// Each `ResultsRecord`:
/// - **`FPCatSearch` (`isExtended == false`)**:
///   `StructLength (1B UInt8)` | `FileDirFlag (1B: 0x80 dir / 0x00 file)` | `Params (StructLength bytes, even-padded)`
///   where `StructLength` **excludes** the 2-byte header (`StructLength` + `FileDirFlag`).
/// - **`FPCatSearchExt` (`isExtended == true`)**:
///   `StructLength (2B UInt16 BE)` | `FileDirFlag (1B: 0x80 dir / 0x00 file)` | `Pad (1B 0x00)` | `Params (StructLength bytes, even-padded)`
///   where `StructLength` **excludes** the 4-byte header (`StructLength` + `FileDirFlag` + `Pad`).
public struct AFPCatSearchReply: Sendable, Equatable {
    public var catPosition: Data
    public var fileResultBitmap: UInt16
    public var dirResultBitmap: UInt16
    public var actualCount: UInt32
    public var matches: [AFPCatSearchMatchEntry]

    public init(
        catPosition: Data,
        fileResultBitmap: UInt16,
        dirResultBitmap: UInt16,
        actualCount: UInt32,
        matches: [AFPCatSearchMatchEntry]
    ) {
        self.catPosition = catPosition
        self.fileResultBitmap = fileResultBitmap
        self.dirResultBitmap = dirResultBitmap
        self.actualCount = actualCount
        self.matches = matches
    }

    /// Decodes an `FPCatSearch` or `FPCatSearchExt` reply payload.
    public static func decode(from payload: Data, isExtended: Bool) throws -> AFPCatSearchReply {
        let bytes = [UInt8](payload)
        guard bytes.count >= 24 else {
            throw AFPCatSearchCodecError.paramErr("CatSearch reply shorter than 24 bytes")
        }

        func u16(at i: Int) -> UInt16 {
            (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
        }
        func u32(at i: Int) -> UInt32 {
            (UInt32(bytes[i]) << 24)
                | (UInt32(bytes[i + 1]) << 16)
                | (UInt32(bytes[i + 2]) << 8)
                | UInt32(bytes[i + 3])
        }

        let catPosition = Data(bytes[0..<16])
        let fileBitmap = u16(at: 16)
        let dirBitmap = u16(at: 18)
        let actualCount = u32(at: 20)

        var offset = 24
        var matches: [AFPCatSearchMatchEntry] = []
        matches.reserveCapacity(Int(min(actualCount, 4096)))

        for _ in 0..<actualCount {
            let headerSize = isExtended ? 4 : 2
            guard offset + headerSize <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("truncated CatSearch reply record header")
            }

            let paramsLen: Int
            let fileDirFlag: UInt8
            if isExtended {
                paramsLen = Int(u16(at: offset))
                fileDirFlag = bytes[offset + 2]
            } else {
                paramsLen = Int(bytes[offset])
                fileDirFlag = bytes[offset + 1]
            }
            let paramsStart = offset + headerSize
            guard paramsStart + paramsLen <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("truncated CatSearch reply record params")
            }

            let isDirectory = (fileDirFlag & 0x80) != 0
            let bitmap = isDirectory ? dirBitmap : fileBitmap
            let paramSlice = Array(bytes[paramsStart..<(paramsStart + paramsLen)])
            let entry = try decodeParams(paramSlice, bitmap: bitmap, isDirectory: isDirectory, isExtended: isExtended)
            matches.append(entry)

            offset = paramsStart + paramsLen
        }

        return AFPCatSearchReply(
            catPosition: catPosition,
            fileResultBitmap: fileBitmap,
            dirResultBitmap: dirBitmap,
            actualCount: actualCount,
            matches: matches
        )
    }

    /// Decodes the packed parameter block of a single `ResultsRecord` in strict ascending bitmap order.
    private static func decodeParams(
        _ bytes: [UInt8],
        bitmap: UInt16,
        isDirectory: Bool,
        isExtended: Bool
    ) throws -> AFPCatSearchMatchEntry {
        var entry = AFPCatSearchMatchEntry(isDirectory: isDirectory)
        var cursor = 0

        func readU16() throws -> UInt16 {
            guard cursor + 2 <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("truncated reply UInt16")
            }
            let v = (UInt16(bytes[cursor]) << 8) | UInt16(bytes[cursor + 1])
            cursor += 2
            return v
        }
        func readU32() throws -> UInt32 {
            guard cursor + 4 <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("truncated reply UInt32")
            }
            let v = (UInt32(bytes[cursor]) << 24)
                | (UInt32(bytes[cursor + 1]) << 16)
                | (UInt32(bytes[cursor + 2]) << 8)
                | UInt32(bytes[cursor + 3])
            cursor += 4
            return v
        }
        func readU64() throws -> UInt64 {
            (UInt64(try readU32()) << 32) | UInt64(try readU32())
        }

        if bitmap & 0x0001 != 0 { entry.attributes = try readU16() }
        if bitmap & 0x0002 != 0 { entry.parentDirID = try readU32() }
        if bitmap & 0x0004 != 0 { entry.creationDate = Int32(bitPattern: try readU32()) }
        if bitmap & 0x0008 != 0 { entry.modificationDate = Int32(bitPattern: try readU32()) }
        if bitmap & 0x0010 != 0 { entry.backupDate = Int32(bitPattern: try readU32()) }
        if bitmap & 0x0020 != 0 {
            guard cursor + 32 <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("truncated reply FinderInfo")
            }
            entry.finderInfo = Data(bytes[cursor..<(cursor + 32)])
            cursor += 32
        }

        var longNameOffset: UInt16?
        var shortNameOffset: UInt16?
        var utf8NameOffset: UInt16?
        if bitmap & 0x0040 != 0 { longNameOffset = try readU16() }
        if bitmap & 0x0080 != 0 { shortNameOffset = try readU16() }
        if bitmap & 0x0100 != 0 { entry.nodeID = try readU32() }

        if isDirectory {
            if bitmap & 0x0200 != 0 { entry.offspringCount = try readU16() }
            if bitmap & 0x0400 != 0 { _ = try readU32() } // OwnerID
            if bitmap & 0x0800 != 0 { _ = try readU32() } // GroupID
            if bitmap & 0x1000 != 0 { _ = try readU32() } // AccessRights
        } else {
            if bitmap & 0x0200 != 0 { entry.dataForkLen = try readU32() }
            if bitmap & 0x0400 != 0 { entry.rsrcForkLen = try readU32() }
            if isExtended && (bitmap & 0x0800 != 0) { entry.extDataForkLen = try readU64() }
            if isExtended && (bitmap & 0x1000 != 0) { _ = try readU16() } // LaunchLimit
        }

        if bitmap & 0x2000 != 0 {
            if isExtended {
                utf8NameOffset = try readU16()
                guard cursor + 4 <= bytes.count else {
                    throw AFPCatSearchCodecError.paramErr("truncated reply UTF8Name pad")
                }
                cursor += 4
            } else {
                guard cursor + 6 <= bytes.count else {
                    throw AFPCatSearchCodecError.paramErr("truncated reply ProDOSInfo")
                }
                cursor += 6
            }
        }

        if isExtended && !isDirectory && (bitmap & 0x4000 != 0) {
            entry.extRsrcForkLen = try readU64()
        }
        if isExtended && (bitmap & 0x8000 != 0) {
            guard cursor + 16 <= bytes.count else {
                throw AFPCatSearchCodecError.paramErr("truncated reply UnixPrivs")
            }
            cursor += 16
        }

        if let off = longNameOffset {
            let idx = Int(off)
            guard idx < bytes.count else { throw AFPCatSearchCodecError.paramErr("reply LongName offset out of bounds") }
            let len = Int(bytes[idx])
            guard idx + 1 + len <= bytes.count else { throw AFPCatSearchCodecError.paramErr("reply LongName len out of bounds") }
            let raw = Array(bytes[(idx + 1)..<(idx + 1 + len)])
            entry.longName = MacRomanCodec.decode(raw) ?? String(decoding: raw, as: UTF8.self)
        }

        if let off = shortNameOffset {
            let idx = Int(off)
            guard idx < bytes.count else { throw AFPCatSearchCodecError.paramErr("reply ShortName offset out of bounds") }
            let len = Int(bytes[idx])
            guard idx + 1 + len <= bytes.count else { throw AFPCatSearchCodecError.paramErr("reply ShortName len out of bounds") }
            let raw = Array(bytes[(idx + 1)..<(idx + 1 + len)])
            entry.shortName = MacRomanCodec.decode(raw) ?? String(decoding: raw, as: UTF8.self)
        }

        if let off = utf8NameOffset {
            let idx = Int(off)
            guard idx + 6 <= bytes.count else { throw AFPCatSearchCodecError.paramErr("reply UTF8Name offset out of bounds") }
            let len = (Int(bytes[idx + 4]) << 8) | Int(bytes[idx + 5])
            guard idx + 6 + len <= bytes.count else { throw AFPCatSearchCodecError.paramErr("reply UTF8Name len out of bounds") }
            let raw = Array(bytes[(idx + 6)..<(idx + 6 + len)])
            entry.utf8Name = String(decoding: raw, as: UTF8.self)
        }

        return entry
    }
}
