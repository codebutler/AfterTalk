// AFPSessionHandler+CatSearch.swift
// AFPServer
//
// Server-side `FPCatSearch` (opcode 43 / 0x2B, AFP 2.1+) and `FPCatSearchExt`
// (opcode 67 / 0x43, AFP 3.0+) implementation.
//
// Authoritative Specifications:
// - *AppleTalk Filing Protocol Version 2.1* (1992):
//   - `SupportsCatSearch` volume attribute bit 3 (`0x0008`): p. 8 (PDF p. 12)
//   - `afpCatSearch` request/reply wire layout, result/request bitmaps, `CatPosition`
//     pagination, `Spec1`/`Spec2` matching rules, `kFPEOFError` (-5009), and
//     `kFPCatalogChanged` (-5037): pp. 22–28
// - *Inside AppleTalk, Second Edition* (1990), Chapter 13:
//   - File/Directory parameter packing & signed AFP timestamps: pp. 13-17, 13-20–13-22, 13-83–13-88
// - *Apple Filing Protocol Reference* (AFP 3.0+):
//   - `FPCatSearchExt` (opcode 67): 2-byte `StructLength` (exclusive of 4B header),
//     `kFPUTF8NameBit` (bit 13, `0x2000`), `kFPExtDataForkLenBit` (bit 11, `0x0800`),
//     `kFPExtRsrcForkLenBit` (bit 14, `0x4000`), and full AFP 3.x result bitmaps.
// - Authentic ASIP 6.2.0 `FastRelString` MacRoman case folding (`docs/reverse-engineering/06-afp-appleshare.md` §5.4).
// - Wire framing cross-verified against Netatalk `etc/afpd/catsearch.c` (`rslt_add`, `catsearch_afp`)
//   and Wireshark `epan/dissectors/packet-afp.c` (`query_catsearch`, `reply_catsearch`, `loop_record`).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
import AppleTalkCore
import Logging
import Utilities

extension AFPSessionHandler {
    // MARK: - CatPosition Cursor Framing

    /// Magic prefix stored in bytes `0..1` of the opaque 16-byte server `CatPosition` cursor.
    ///
    /// *AFP Version 2.1* p. 23 defines bytes `0..1` as `initialize` (`0x0000` = start from
    /// beginning of volume; non-zero = resume at server-opaque position).
    private static let catPositionMagic: UInt16 = 0x0001

    /// Encodes a deterministic 16-byte `CatPosition` cursor (big-endian):
    /// - `[0..1]`: `0x0001` (`initialize != 0` continuation marker)
    /// - `[2..3]`: `volumeID` (`UInt16` BE)
    /// - `[4..7]`: `nextIndex` (`UInt32` BE — 0-based index of next catalog item to examine)
    /// - `[8..15]`: `catalogStamp` (`UInt64` BE — catalog generation + content digest)
    private static func encodeCatPosition(
        volumeID: UInt16,
        nextIndex: UInt32,
        catalogStamp: UInt64
    ) -> Data {
        var out = Data(capacity: 16)
        out.append(contentsOf: catPositionMagic.bigEndianBytes)
        out.append(contentsOf: volumeID.bigEndianBytes)
        out.append(contentsOf: nextIndex.bigEndianBytes)
        out.append(contentsOf: catalogStamp.bigEndianBytes)
        return out
    }

    /// Decodes a non-initial 16-byte `CatPosition` cursor. Returns `nil` if the magic prefix
    /// or length is invalid.
    private static func decodeCatPosition(
        _ data: Data
    ) -> (volumeID: UInt16, nextIndex: UInt32, catalogStamp: UInt64)? {
        guard data.count == 16 else { return nil }
        let bytes = [UInt8](data)
        let magic = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        guard magic == catPositionMagic else { return nil }
        let volumeID = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        let nextIndex = (UInt32(bytes[4]) << 24)
            | (UInt32(bytes[5]) << 16)
            | (UInt32(bytes[6]) << 8)
            | UInt32(bytes[7])
        let hi = (UInt64(bytes[8]) << 24)
            | (UInt64(bytes[9]) << 16)
            | (UInt64(bytes[10]) << 8)
            | UInt64(bytes[11])
        let lo = (UInt64(bytes[12]) << 24)
            | (UInt64(bytes[13]) << 16)
            | (UInt64(bytes[14]) << 8)
            | UInt64(bytes[15])
        return (volumeID, nextIndex, (hi << 32) | lo)
    }

    // MARK: - Command Handler (`FPCatSearch` 0x2B / `FPCatSearchExt` 0x43)

    /// Handles `FPCatSearch` (`0x2B` / `43`, AFP 2.1+) and `FPCatSearchExt` (`0x43` / `67`, AFP 3.0+).
    ///
    /// Traverses the target open volume's catalog deterministically, filters entries against
    /// `RequestBitmap` + `Spec1`/`Spec2`, and packs even-aligned `ResultsRecord` entries into
    /// the reply up to `ReqMatches` or the transport's reply quantum.
    ///
    /// Result codes (*AFP Version 2.1* pp. 23–24, 28):
    /// - `kFPNoErr` (`0`): paused after returning `ReqMatches` or filling the reply quantum.
    /// - `kFPEOFError` (`-5009`): reached the end of the volume tree (reply still carries any
    ///   matches found on this final pass).
    /// - `kFPCatalogChanged` (`-5037`): catalog mutated since `CatPosition` was issued (empty reply).
    /// - `kFPCallNotSupported` (`-5024`): negotiated AFP version is below 2.1 (`FPCatSearch`) or 3.0 (`FPCatSearchExt`).
    /// - `kFPBitmapErr` (`-5004`): invalid bits in result or request bitmaps.
    /// - `kFPParamErr` (`-5019`): unknown volume, `Reserved != 0`, `ReqMatches == 0`, or malformed `Spec1`/`Spec2`.
    func handleCatSearch(_ payload: Data, isExtended: Bool) async -> AFPServerResponse {
        guard isLoggedIn else {
            return r(.userNotAuth)
        }
        // Version gating: FPCatSearch requires AFP 2.1+ (*AFP 2.1* p. 23);
        // FPCatSearchExt requires AFP 3.0+ (*Apple Filing Protocol Reference*).
        if isExtended {
            guard isAFP3 else { return r(.callNotSupported) }
        } else {
            guard isAFP21 else { return r(.callNotSupported) }
        }

        let validFileResultMask = isExtended ? protocolVersion.validFileBitmapMask : AFPCatSearchBitmap.classicResultMask
        let validDirResultMask = isExtended ? protocolVersion.validDirectoryBitmapMask : AFPCatSearchBitmap.classicResultMask

        let request: AFPCatSearchRequest
        do {
            request = try AFPCatSearchRequest.decode(
                from: payload,
                validFileResultMask: validFileResultMask,
                validDirResultMask: validDirResultMask
            )
        } catch let error as AFPCatSearchCodecError {
            switch error {
            case .paramErr(let reason):
                logger.debug("CatSearch(\(isExtended ? "Ext" : "2.1")) paramErr: \(reason)")
                return r(.paramErr)
            case .bitmapErr(let reason):
                logger.debug("CatSearch(\(isExtended ? "Ext" : "2.1")) bitmapErr: \(reason)")
                return r(.bitmapErr)
            }
        } catch {
            return r(.paramErr)
        }

        // AFP 2.1 p. 23: volume must already be open by this session.
        guard let entry = openVolumeEntry(request.volumeID) else {
            return r(.paramErr)
        }

        logger.debug("CatSearch(\(isExtended ? "Ext" : "2.1")): vol=\(request.volumeID) reqMatches=\(request.requestedMatches) fresh=\(request.isFreshSearch) fBmp=0x\(request.fileResultBitmap.hex(4)) dBmp=0x\(request.dirResultBitmap.hex(4)) reqBmp=0x\(request.requestBitmap.hex(8))")

        // Build deterministic breadth-first catalog snapshot and compute the 64-bit catalog stamp
        // combining server-level AFP mutations, volume-level mutation count, and tree contents.
        let catalog: [ServerFileInfo]
        do {
            catalog = try await collectDeterministicCatalog(for: entry.volume)
        } catch {
            logger.error("CatSearch: catalog traversal failed: \(error)")
            return failure(error, default: .miscErr)
        }

        let sharedGen = shared.catalogGeneration(for: entry.volumeID)
        let volumeStamp = await entry.volume.catalogModificationStamp()
        let catalogStamp = Self.computeCatalogStamp(
            sharedGeneration: sharedGen,
            volumeStamp: volumeStamp,
            catalog: catalog
        )

        // Resolve start index from CatPosition (0 for fresh search; validate cursor for continuation).
        let startIndex: Int
        if request.isFreshSearch {
            startIndex = 0
        } else {
            guard let cursor = Self.decodeCatPosition(request.catPosition),
                  cursor.volumeID == entry.volumeID,
                  cursor.catalogStamp == catalogStamp,
                  let nextIdx = Int(exactly: cursor.nextIndex),
                  nextIdx <= catalog.count else {
                // AFP 2.1 pp. 23, 28: on kFPCatalogChanged (-5037), NO matches and NO CatPosition are returned.
                logger.debug("CatSearch: catalog changed or invalid CatPosition; returning kFPCatalogChanged (-5037)")
                return r(.catalogChanged)
            }
            startIndex = nextIdx
        }

        // Reply payload size budget:
        // - Classic FPCatSearch over ASP/ATP is capped at kATPMaxTransactionPayload (4,624B);
        //   over DSI/TCP capped at min(maxReplyQuantum, 65_536).
        // - FPCatSearchExt (AFP 3.0+ TCP/DSI) uses the DSI reply quantum (at least 131_072B).
        let maxReplyBytes: Int
        if isExtended {
            maxReplyBytes = max(session.maxReplyQuantum, 131_072)
        } else if session.supportsAFP3 {
            maxReplyBytes = min(session.maxReplyQuantum, 65_536)
        } else {
            maxReplyBytes = min(session.maxReplyQuantum, kATPMaxTransactionPayload)
        }

        let readOnly = isReadOnly(entry)
        let headerBytes = 24 // CatPosition (16) + FileRsltBitmap (2) + DirRsltBitmap (2) + ActualCount (4)
        var recordsData = Data()
        var actualCount: UInt32 = 0
        var idx = startIndex
        var paused = false

        while idx < catalog.count {
            let item = catalog[idx]
            if matchesCatSearchCriteria(item: item, request: request) {
                guard let record = buildCatSearchResultRecord(
                    item: item,
                    fileBitmap: request.fileResultBitmap,
                    dirBitmap: request.dirResultBitmap,
                    isExtended: isExtended,
                    isReadOnlyVolume: readOnly
                ) else {
                    idx += 1
                    continue
                }

                // Stop BEFORE consuming this entry if adding it would overflow the reply quantum.
                if headerBytes + recordsData.count + record.count > maxReplyBytes {
                    if actualCount > 0 {
                        paused = true
                        break
                    }
                    // Single record exceeds transport quantum (unlikely); return MiscErr.
                    return r(.miscErr)
                }

                recordsData.append(record)
                actualCount += 1
                idx += 1

                if actualCount >= request.requestedMatches {
                    paused = true
                    break
                }
            } else {
                idx += 1
            }
        }

        let updatedCatPosition = Self.encodeCatPosition(
            volumeID: entry.volumeID,
            nextIndex: UInt32(idx),
            catalogStamp: catalogStamp
        )

        var reply = Data(capacity: headerBytes + recordsData.count)
        reply.append(updatedCatPosition)
        reply.append(contentsOf: request.fileResultBitmap.bigEndianBytes)
        reply.append(contentsOf: request.dirResultBitmap.bigEndianBytes)
        reply.append(contentsOf: actualCount.bigEndianBytes)
        reply.append(recordsData)

        // AFP 2.1 p. 24 & Netatalk catsearch.c:
        // - Return kFPNoErr (0) when pausing before the end of the tree (ReqMatches or quantum reached).
        // - Return kFPEOFError (-5009) when reaching the end of the volume tree (carrying any final matches).
        if paused {
            return .success(reply)
        }
        return AFPServerResponse(errorCode: AFPServerResultCode.eofErr.rawValue, payload: reply)
    }

    // MARK: - Deterministic Catalog Traversal & Digest

    /// Traverses the volume catalog breadth-first from root (`dirID = 2`) in a deterministic order
    /// (children sorted by folded MacRoman name, exact name, then `nodeID`).
    ///
    /// Per *AFP Version 2.1* p. 23, unreadable subdirectories (`kFPAccessDenied`) are skipped
    /// rather than aborting the search.
    private func collectDeterministicCatalog(for volume: any AFPServerVolume) async throws -> [ServerFileInfo] {
        var result: [ServerFileInfo] = []
        var queue: [UInt32] = [2]
        var visitedDirs: Set<UInt32> = [2]
        var head = 0

        while head < queue.count {
            let dirID = queue[head]
            head += 1

            let children: [ServerFileInfo]
            do {
                children = try await volume.enumerate(directoryID: dirID, path: "")
            } catch let error as AFPVolumeError
                where error.resultCode == AFPServerResultCode.accessDenied.rawValue
                || error.resultCode == AFPServerResultCode.dirNotFound.rawValue
                || error.resultCode == AFPServerResultCode.objectNotFound.rawValue {
                // Skip inaccessible or concurrently vanished subdirectories (AFP 2.1 p. 23).
                continue
            }

            let sorted = children.sorted { lhs, rhs in
                let lhsFold = config.macEncoding.foldKey(lhs.name)
                let rhsFold = config.macEncoding.foldKey(rhs.name)
                if lhsFold != rhsFold {
                    return lhsFold.lexicographicallyPrecedes(rhsFold)
                }
                if lhs.name != rhs.name {
                    return lhs.name < rhs.name
                }
                return lhs.nodeID < rhs.nodeID
            }

            for item in sorted {
                result.append(item)
                // A linked folder is in the share under its own path too, so searching it there
                // is enough. Following links could go around a loop of them without end.
                if item.isDirectory && !item.isLink && visitedDirs.insert(item.nodeID).inserted {
                    queue.append(item.nodeID)
                }
            }
        }

        return result
    }

    /// Computes a 64-bit FNV-1a catalog stamp combining server/volume mutation counters with a
    /// structural + metadata digest of `catalog`, detecting both AFP-originated mutations and
    /// external host-filesystem mutations between paginated `FPCatSearch` calls.
    private static func computeCatalogStamp(
        sharedGeneration: UInt64,
        volumeStamp: UInt64,
        catalog: [ServerFileInfo]
    ) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01B3

        @inline(__always)
        func mixByte(_ b: UInt8) {
            hash ^= UInt64(b)
            hash &*= prime
        }
        @inline(__always)
        func mixUInt64(_ v: UInt64) {
            for shift in stride(from: 56, through: 0, by: -8) {
                mixByte(UInt8(truncatingIfNeeded: v >> shift))
            }
        }
        @inline(__always)
        func mixUInt32(_ v: UInt32) {
            for shift in stride(from: 24, through: 0, by: -8) {
                mixByte(UInt8(truncatingIfNeeded: v >> shift))
            }
        }
        @inline(__always)
        func mixUInt16(_ v: UInt16) {
            mixByte(UInt8(truncatingIfNeeded: v >> 8))
            mixByte(UInt8(truncatingIfNeeded: v))
        }

        mixUInt64(sharedGeneration)
        mixUInt64(volumeStamp)
        mixUInt64(UInt64(catalog.count))

        for item in catalog {
            mixUInt32(item.parentDirectoryID)
            mixUInt32(item.nodeID)
            mixByte(item.isDirectory ? 1 : 0)
            mixUInt16(item.attributes)
            mixUInt32(item.creationDate)
            mixUInt32(item.modificationDate)
            mixUInt32(item.backupDate)
            mixUInt64(UInt64(bitPattern: item.dataForkLength))
            mixUInt64(UInt64(bitPattern: item.resourceForkLength))
            mixUInt16(item.offspringCount)
            for b in item.name.utf8 { mixByte(b) }
            mixByte(0xFF)
            for b in item.finderInfo.prefix(32) { mixByte(b) }
        }

        return hash
    }

    // MARK: - Search Criteria Evaluation

    /// Evaluates whether `item` satisfies all criteria specified in `request`
    /// (*AFP Version 2.1* pp. 23–26; *Apple Filing Protocol Reference* `FPCatSearchExt`).
    private func matchesCatSearchCriteria(
        item: ServerFileInfo,
        request: AFPCatSearchRequest
    ) -> Bool {
        // AFP 2.1 p. 24: FileRsltBitmap == 0 skips files; DirRsltBitmap == 0 skips directories.
        if item.isDirectory {
            guard request.searchesDirectories else { return false }
        } else {
            guard request.searchesFiles else { return false }
        }

        let low = UInt16(request.requestBitmap & 0xFFFF)
        let spec1 = request.spec1
        let spec2 = request.spec2

        // Bit 0 (0x0001): Attributes — bitwise masked match (AFP 2.1 p. 23, 26).
        if low & AFPCatSearchBitmap.attributes != 0 {
            let wireAttrs = protocolVersion.wireAttributes(raw: item.attributes, isDirectory: item.isDirectory)
            let mask = spec2.attributes
            if (wireAttrs & mask) != (spec1.attributes & mask) {
                return false
            }
        }

        // Bit 1 (0x0002): Parent Directory ID — exact match (when Spec2 == 0 or Spec2 == Spec1)
        // or closed range [Spec1, Spec2].
        if low & AFPCatSearchBitmap.parentDirID != 0 {
            if spec2.parentDirID == 0 || spec2.parentDirID == spec1.parentDirID {
                if item.parentDirectoryID != spec1.parentDirID { return false }
            } else {
                if item.parentDirectoryID < spec1.parentDirID || item.parentDirectoryID > spec2.parentDirID {
                    return false
                }
            }
        }

        // Bit 2 (0x0004): Creation Date — closed signed 32-bit range (Inside AppleTalk p. 13-22).
        if low & AFPCatSearchBitmap.creationDate != 0 {
            let value = Int32(bitPattern: item.creationDate)
            if value < spec1.creationDate || value > spec2.creationDate { return false }
        }

        // Bit 3 (0x0008): Modification Date — closed signed 32-bit range.
        if low & AFPCatSearchBitmap.modificationDate != 0 {
            let value = Int32(bitPattern: item.modificationDate)
            if value < spec1.modificationDate || value > spec2.modificationDate { return false }
        }

        // Bit 4 (0x0010): Backup Date — closed signed 32-bit range (0x80000000 = never backed up).
        if low & AFPCatSearchBitmap.backupDate != 0 {
            let value = Int32(bitPattern: item.backupDate)
            if value < spec1.backupDate || value > spec2.backupDate { return false }
        }

        // Bit 5 (0x0020): Finder Info — 32-byte per-bit masked match (Type [0..3], Creator [4..7],
        // Finder flags/label [8..9], extended FXInfo/DXInfo [16..31]; AFP 2.1 p. 23).
        if low & AFPCatSearchBitmap.finderInfo != 0 {
            let itemFI = [UInt8](Self.finderInfo32(item.finderInfo))
            let targetFI = [UInt8](spec1.finderInfo)
            let maskFI = [UInt8](spec2.finderInfo)
            for i in 0..<32 {
                if (itemFI[i] & maskFI[i]) != (targetFI[i] & maskFI[i]) {
                    return false
                }
            }
        }

        // Bit 6 (0x0040): Classic Mac Long Name — script-aware case-insensitive full equality
        // (bit 31 == 0) or folded substring match (bit 31 == 1) (*AFP 2.1* pp. 23–24).
        if low & AFPCatSearchBitmap.longName != 0 {
            let wireItemBytes = AFPLongNameMangler.mangledWireBytes(
                for: item.name,
                nodeID: item.nodeID,
                encoding: config.macEncoding
            )
            let foldedItem = config.macEncoding.foldBytes(Array(wireItemBytes))
            let foldedTarget = config.macEncoding.foldBytes(spec1.longNameBytes)
            if request.isPartialNameMatch {
                if !Self.containsSubsequence(foldedItem, foldedTarget) { return false }
            } else {
                if foldedItem != foldedTarget { return false }
            }
        }

        // Bit 9 (0x0200): Offspring Count (dirs only) or 32-bit Data Fork Length (files only).
        if low & AFPCatSearchBitmap.dataForkLenOrOffspringCount != 0 {
            if item.isDirectory {
                if item.offspringCount < spec1.offspringCount || item.offspringCount > spec2.offspringCount {
                    return false
                }
            } else {
                let len = UInt64(max(0, item.dataForkLength))
                if len < UInt64(spec1.dataForkLen) || len > UInt64(spec2.dataForkLen) {
                    return false
                }
            }
        }

        // Bit 10 (0x0400): 32-bit Resource Fork Length (files only).
        if !item.isDirectory && (low & AFPCatSearchBitmap.rsrcForkLen != 0) {
            let len = UInt64(max(0, item.resourceForkLength))
            if len < UInt64(spec1.rsrcForkLen) || len > UInt64(spec2.rsrcForkLen) {
                return false
            }
        }

        // Bit 11 (0x0800): AFP 3.0+ 64-bit Extended Data Fork Length (files only).
        if request.isExtended && !item.isDirectory && (low & AFPCatSearchBitmap.extDataForkLen != 0) {
            let len = UInt64(max(0, item.dataForkLength))
            if len < spec1.extDataForkLen || len > spec2.extDataForkLen {
                return false
            }
        }

        // Bit 13 (0x2000): AFP 3.0+ UTF-8 Name — canonical NFC case-insensitive full or partial match.
        if request.isExtended && (low & AFPCatSearchBitmap.utf8Name != 0) {
            let normalizedItem = Self.normalizeUTF8ForSearch(item.name)
            let normalizedTarget = Self.normalizeUTF8ForSearch(spec1.utf8Name)
            if request.isPartialNameMatch {
                if !normalizedTarget.isEmpty && !normalizedItem.contains(normalizedTarget) {
                    return false
                }
            } else {
                if normalizedItem != normalizedTarget {
                    return false
                }
            }
        }

        // Bit 14 (0x4000): AFP 3.0+ 64-bit Extended Resource Fork Length (files only).
        if request.isExtended && !item.isDirectory && (low & AFPCatSearchBitmap.extRsrcForkLen != 0) {
            let len = UInt64(max(0, item.resourceForkLength))
            if len < spec1.extRsrcForkLen || len > spec2.extRsrcForkLen {
                return false
            }
        }

        return true
    }

    /// Returns `true` if `needle` appears as a contiguous subsequence of `haystack`.
    private static func containsSubsequence(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        if needle.isEmpty { return true }
        guard needle.count <= haystack.count else { return false }
        let limit = haystack.count - needle.count
        for start in 0...limit {
            var matched = true
            for i in 0..<needle.count {
                if haystack[start + i] != needle[i] {
                    matched = false
                    break
                }
            }
            if matched { return true }
        }
        return false
    }

    /// Normalizes a UTF-8 string for case-insensitive canonical-equivalent matching across
    /// macOS (HFS+/APFS NFD), Linux (NFC), and WASI (`FoundationEssentials`).
    private static func normalizeUTF8ForSearch(_ value: String) -> String {
        #if os(WASI)
        return value.lowercased()
        #else
        return value.precomposedStringWithCanonicalMapping.lowercased()
        #endif
    }

    // MARK: - Result Record Framing

    /// Encodes one `FPCatSearch` or `FPCatSearchExt` `ResultsRecord`.
    ///
    /// Wire framing (*Apple Filing Protocol Reference*, Netatalk `etc/afpd/catsearch.c:rslt_add`,
    /// and Wireshark `epan/dissectors/packet-afp.c:loop_record` with `add = 2`):
    /// - **`FPCatSearch` (`isExtended == false`)**:
    ///   `StructLength (1B UInt8)` | `FileDirFlag (1B)` | `Params (even-padded)`
    ///   where `StructLength` is the even-aligned byte count of `Params` ONLY (**excluding**
    ///   the 2-byte `StructLength + FileDirFlag` header).
    /// - **`FPCatSearchExt` (`isExtended == true`)**:
    ///   `StructLength (2B UInt16 BE)` | `FileDirFlag (1B)` | `Pad (1B 0x00)` | `Params (even-padded)`
    ///   where `StructLength` is the even-aligned byte count of `Params` ONLY (**excluding**
    ///   the 4-byte `StructLength + FileDirFlag + Pad` header).
    private func buildCatSearchResultRecord(
        item: ServerFileInfo,
        fileBitmap: UInt16,
        dirBitmap: UInt16,
        isExtended: Bool,
        isReadOnlyVolume: Bool
    ) -> Data? {
        // `buildFileDirEntry` outputs `[FileDirFlag] + Params` (includePadByte: false)
        // or `[FileDirFlag, 0x00] + Params` (includePadByte: true) with all variable-length
        // name offsets measured from the start of `Params`.
        var body = buildFileDirEntry(
            item: item,
            fileBitmap: fileBitmap,
            dirBitmap: dirBitmap,
            includePadByte: isExtended,
            isReadOnlyVolume: isReadOnlyVolume
        )

        let flagPrefixLen = isExtended ? 2 : 1
        var paramsLen = body.count - flagPrefixLen

        // AFP 2.1 p. 26: pad each structure with a trailing 0x00 byte if necessary to stay even.
        if paramsLen % 2 != 0 {
            body.append(0x00)
            paramsLen += 1
        }

        if isExtended {
            guard paramsLen <= Int(UInt16.max) else { return nil }
            var record = Data(capacity: 2 + body.count)
            record.append(contentsOf: UInt16(paramsLen).bigEndianBytes)
            record.append(body)
            return record
        } else {
            guard paramsLen <= Int(UInt8.max) else { return nil }
            var record = Data(capacity: 1 + body.count)
            record.append(UInt8(paramsLen))
            record.append(body)
            return record
        }
    }
}
