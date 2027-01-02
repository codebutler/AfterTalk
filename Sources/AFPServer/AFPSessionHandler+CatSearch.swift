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

        // The volume's tree in a fixed order, and the 64-bit stamp that ties a CatPosition to it.
        let snapshot: AFPCatalogSnapshot
        do {
            snapshot = try await shared.catalogs.snapshot(of: entry.volume, encoding: config.macEncoding) { [shared] in
                shared.searchGeneration(for: entry.volumeID)
            }
        } catch {
            logger.error("CatSearch: catalog traversal failed: \(error)")
            return failure(error, default: .miscErr)
        }

        guard let startIndex = Self.startIndex(of: request, in: snapshot, volumeID: entry.volumeID) else {
            // AFP 2.1 pp. 23, 28: on kFPCatalogChanged (-5037), NO matches and NO CatPosition are returned.
            logger.debug("CatSearch: catalog changed or invalid CatPosition; returning kFPCatalogChanged (-5037)")
            return r(.catalogChanged)
        }
        let headerBytes = 24 // CatPosition (16) + FileRsltBitmap (2) + DirRsltBitmap (2) + ActualCount (4)
        guard let found = await collectMatches(
            request, in: snapshot.items, from: startIndex,
            limit: maxCatSearchReplyBytes(isExtended: isExtended) - headerBytes,
            isReadOnlyVolume: isReadOnly(entry)
        ) else {
            // Single record exceeds transport quantum (unlikely); return MiscErr.
            return r(.miscErr)
        }

        var reply = Data(capacity: headerBytes + found.records.count)
        reply.append(Self.encodeCatPosition(
            volumeID: entry.volumeID,
            nextIndex: UInt32(found.nextIndex),
            catalogStamp: snapshot.stamp
        ))
        reply.append(contentsOf: request.fileResultBitmap.bigEndianBytes)
        reply.append(contentsOf: request.dirResultBitmap.bigEndianBytes)
        reply.append(contentsOf: found.count.bigEndianBytes)
        reply.append(found.records)

        // AFP 2.1 p. 24 & Netatalk catsearch.c:
        // - Return kFPNoErr (0) when pausing before the end of the tree (ReqMatches or quantum reached).
        // - Return kFPEOFError (-5009) when reaching the end of the volume tree (carrying any final matches).
        if found.isPaused {
            return .success(reply)
        }
        return AFPServerResponse(errorCode: AFPResultCode.eofErr.rawValue, payload: reply)
    }

    /// Where a search goes on: 0 for a new one, or what its CatPosition says.
    /// - Returns: Nil if the CatPosition is not one of this volume in its present state.
    private static func startIndex(
        of request: AFPCatSearchRequest, in snapshot: AFPCatalogSnapshot, volumeID: UInt16
    ) -> Int? {
        if request.isFreshSearch { return 0 }
        guard let cursor = decodeCatPosition(request.catPosition),
              cursor.volumeID == volumeID,
              cursor.catalogStamp == snapshot.stamp,
              let nextIndex = Int(exactly: cursor.nextIndex),
              nextIndex <= snapshot.items.count else { return nil }
        return nextIndex
    }

    /// The largest reply to a search:
    /// - Classic FPCatSearch over ASP/ATP is capped at kATPMaxTransactionPayload (4,624B);
    ///   over DSI/TCP capped at min(maxReplyQuantum, 65_536).
    /// - FPCatSearchExt (AFP 3.0+ TCP/DSI) uses the DSI reply quantum (at least 131_072B).
    private func maxCatSearchReplyBytes(isExtended: Bool) -> Int {
        if isExtended { return max(session.maxReplyQuantum, 131_072) }
        return min(session.maxReplyQuantum, session.supportsAFP3 ? 65_536 : kATPMaxTransactionPayload)
    }

    /// The matches that one reply holds.
    private struct CatSearchMatches {
        var records = Data()
        var count: UInt32 = 0
        /// The first item that the next call has to look at.
        var nextIndex: Int
        /// Whether the search stopped before the end of the catalog.
        var isPaused = false
    }

    /// Looks for matches from `start` on, until there are as many as the client wants or the reply is full.
    /// - Returns: Nil if not even one record fits in `limit` bytes.
    private func collectMatches(
        _ request: AFPCatSearchRequest,
        in catalog: [ServerFileInfo],
        from start: Int,
        limit: Int,
        isReadOnlyVolume: Bool
    ) async -> CatSearchMatches? {
        var found = CatSearchMatches(nextIndex: start)
        while found.nextIndex < catalog.count {
            // A search without matches looks at everything; other sessions need this thread too.
            if found.nextIndex % 1_000 == 999 { await Task.yield() }
            let item = catalog[found.nextIndex]
            guard matchesCatSearchCriteria(item: item, request: request),
                  let record = buildCatSearchResultRecord(
                      item: item,
                      fileBitmap: request.fileResultBitmap,
                      dirBitmap: request.dirResultBitmap,
                      isExtended: request.isExtended,
                      isReadOnlyVolume: isReadOnlyVolume
                  ) else {
                found.nextIndex += 1
                continue
            }

            // Stop BEFORE consuming this entry if adding it would overflow the reply quantum.
            guard found.records.count + record.count <= limit else {
                guard found.count > 0 else { return nil }
                found.isPaused = true
                break
            }
            found.records.append(record)
            found.count += 1
            found.nextIndex += 1
            if found.count >= request.requestedMatches {
                found.isPaused = true
                break
            }
        }
        return found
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

        return matchesDetails(item, request) && matchesNames(item, request) && matchesLengths(item, request)
    }

    /// The attributes, parent folder, dates and Finder information (bits 0 to 5).
    private func matchesDetails(_ item: ServerFileInfo, _ request: AFPCatSearchRequest) -> Bool {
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

        return true
    }

    /// The name in the Mac's script, and the UTF-8 name of AFP 3.0 (bits 6 and 13).
    private func matchesNames(_ item: ServerFileInfo, _ request: AFPCatSearchRequest) -> Bool {
        let low = UInt16(request.requestBitmap & 0xFFFF)
        let spec1 = request.spec1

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

        return true
    }

    /// The number of items in a folder, or the lengths of a file's forks (bits 9 to 11 and 14).
    private func matchesLengths(_ item: ServerFileInfo, _ request: AFPCatSearchRequest) -> Bool {
        let low = UInt16(request.requestBitmap & 0xFFFF)
        let spec1 = request.spec1
        let spec2 = request.spec2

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
