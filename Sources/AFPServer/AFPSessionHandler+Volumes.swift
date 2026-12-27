// AFPSessionHandler+Volumes.swift
// AFPServer
//
// Volume access/permission helpers, volume open/close/params/flush commands,
// directory enumeration, and file/directory parameter commands.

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
    // MARK: - Volume Access Helpers

    /// Effective per-session access level for `entry` (honors live volume read-only status,
    /// P2P peer ACLs, local user ACLs, and guest rules).
    func effectiveAccess(for entry: AFPServerSharedState.LiveVolumeEntry) -> AFPShareAccessLevel {
        let origin = resolvedSessionOrigin
        if let dynamic = config.dynamicAccessResolver?(entry.volumeID, origin, username, isGuest) {
            return (dynamic == .readWrite && entry.isReadOnly) ? .readOnly : dynamic
        }
        return entry.access.effectiveAccess(
            origin: origin,
            username: username,
            isGuest: isGuest,
            volumeReadOnly: entry.isReadOnly
        )
    }

    /// Whether this session may change `entry`: not on a read-only volume,
    /// nor where per-peer/per-user/guest access marks the volume read-only.
    func isReadOnly(_ entry: AFPServerSharedState.LiveVolumeEntry) -> Bool {
        entry.isReadOnly || effectiveAccess(for: entry) != .readWrite
    }

    // MARK: - Volume Commands

    func handleOpenVol(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 5 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            var reader = AFPRequestReader(payload, at: 2)
            let bitmap = try reader.u16()
            let volumeName = try reader.string()
            reader.alignEven()
            // The volume password: 8 bytes, null-padded, when sent.
            let password = reader.remaining >= 8 ? try reader.take(8) : nil

            logger.debug("OpenVol: '\(volumeName)' bitmap=0x\(bitmap.hex(4))")

            // Find volume in the live shared registry using authentic ASIP 6.2.0 MacRoman
            // FastRelString (s1[0x2904c]). Preserves kFPObjectNotFound (-5018) for unknown or
            // live-removed volume names (matching AfterTalkEmbed / EmbedClientOpsTests expectations).
            guard let entry = shared.volume(named: volumeName) else {
                return .error(AFPServerResultCode.objectNotFound.rawValue)
            }
            let access = entry.access
            if effectiveAccess(for: entry) == .hidden {
                return .error(AFPServerResultCode.accessDenied.rawValue)
            }
            if isGuest && !access.guestAllowed {
                if case .localLAN = resolvedSessionOrigin {
                    return .error(AFPServerResultCode.accessDenied.rawValue)
                }
            }
            if let required = access.password {
                guard let password, Self.constantTimeEqual(Self.paddedPassword(required), password) else {
                    return .error(AFPServerResultCode.accessDenied.rawValue)
                }
            }

            // Build the reply first: a volume whose parameters cannot be
            // read is not opened.
            let response = await buildVolumeParamsResponse(
                entry: entry,
                bitmap: bitmap,
                allowed: [.accessDenied],
                isOpenVol: true
            )
            if response.errorCode == 0 { openVolumes.insert(entry.volumeID) }
            return response
        } catch {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }
    }

    func handleCloseVol(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        openVolumes.remove(volumeID)
        desktopRefs = desktopRefs.filter { $0.value != volumeID }

        logger.debug("CloseVol: \(volumeID)")
        return .success()
    }

    func handleGetVolParams(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 6 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])
        let bitmap = UInt16(payload[4]) << 8 | UInt16(payload[5])

        guard let entry = openVolumeEntry(volumeID) else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        return await buildVolumeParamsResponse(entry: entry, bitmap: bitmap, allowed: [], isOpenVol: false)
    }

    /// FPSetVolParms: only the backup date may be set. Volumes keep no
    /// backup date, so the call is accepted and kept nowhere.
    func handleSetVolParms(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let volumeID = try? reader.u16(), let bitmap = try? reader.u16(), (try? reader.u32()) != nil else {
            return r(.paramErr)
        }
        guard let entry = openVolumeEntry(volumeID) else { return r(.paramErr) }
        guard bitmap == 0x0010 else { return r(.bitmapErr) }
        return isReadOnly(entry) ? r(readOnlyVolumeError) : .success()
    }

    /// FPFlush (Inside AppleTalk 13-77): flush any buffered writes or metadata
    /// for an open volume.
    func handleFlush(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        let volumeID = UInt16(payload[2]) << 8 | UInt16(payload[3])

        logger.debug("Flush: volID=\(volumeID)")

        guard let entry = openVolumeEntry(volumeID) else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            try await entry.volume.flush()
            return .success()
        } catch {
            logger.error("Flush failed: \(error)")
            return failure(error)
        }
    }

    /// Encode the reply block for `FPOpenVol` (`0x18`) and `FPGetVolParms` (`0x11`).
    ///
    /// Wire layout and bitmap rules verified against:
    /// - *Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-102–13-103 (`FPGetVolParms`), pp. 13-121–13-122 (`FPOpenVol`)
    /// - *AFP Version 2.1* p. 8 (Volume Attributes bits 1..4)
    /// - `ASIP 6.2.0` (`AddVolParam__10AFPRequest @ 10078050`):
    ///   - Rejects `bitmap == 0` or reserved bits `0xF000` with `kFPBitmapErr (-5004)`.
    ///   - Rejects AFP 2.2-only bits (`0x0E00`: `ExtBytesFree`, `ExtBytesTotal`, `BlockSize`)
    ///     on sessions `< AFP2.2` with `kFPBitmapErr (-5004)`.
    ///   - Packs fixed fields in strict LSB-to-MSB bit order (`0x0001..0x0800`), reserving a
    ///     2-byte placeholder at bit 8 (`0x0100` `kFPVolNameBit`) and patching it AFTER bits
    ///     `0x0200`/`0x0400`/`0x0800` with the offset measured from byte 2 (start of parameters,
    ///     immediately after the echoed 2-byte bitmap).
    /// - `AppleShare Client 3.7.4` (`FSMT 1801 @ 0x0444..0x059c`, `EXFS -15072 @ 0x45f6..0x4758`)
    ///   and `3.8.8` (`FSMT 1801 @ 0x0526..0x06fa`):
    ///   - Opens with `FPOpenVol(bitmap = 0x01FF)` and immediately follows up on `AFP2.2` with
    ///     `FPGetVolParms(bitmap = 0x0600)` (64-bit `ExtBytesFree` + `ExtBytesTotal`) and, on
    ///     3.8.8+, `FPGetVolParms(bitmap = 0x0800)` (`BlockSize`).
    ///
    /// When the volume backend fails to report its parameters, the call fails (never fabricating
    /// zero sizes): with the backend's AFP result code when listed in `allowed` (`FPOpenVol`:
    /// `AccessDenied`, p. 13-121), otherwise `MiscErr` (p. 13-46).
    private func buildVolumeParamsResponse(
        entry: AFPServerSharedState.LiveVolumeEntry,
        bitmap: UInt16,
        allowed: Set<AFPServerResultCode>,
        isOpenVol: Bool
    ) async -> AFPServerResponse {
        // Bitmap validation per Inside AppleTalk pp. 13-102, 13-121 & ASIP 6.2.0 @ 10078050:
        // - Null bitmap or unsupported high bits (bits 12..15) -> kFPBitmapErr (-5004)
        // - FPOpenVol MUST request Volume ID (bit 5, 0x0020)
        // - Bits 9..11 (0x0E00: ExtBytesFree, ExtBytesTotal, BlockSize) require AFP 2.2+
        if bitmap == 0 || (bitmap & 0xF000) != 0 {
            return r(.bitmapErr)
        }
        if isOpenVol && (bitmap & 0x0020) == 0 {
            return r(.bitmapErr)
        }
        if !isAFP22 && (bitmap & 0x0E00) != 0 {
            return r(.bitmapErr)
        }

        var response = Data()

        // Echo input bitmap (bytes 0..1; all variable-length offsets are relative to byte 2)
        response.append(contentsOf: bitmap.bigEndianBytes)
        logger.debug("OpenVol/GetVolParms: bitmap=0x\(bitmap.hex(4))")

        // Get volume info
        let info: VolumeInfo
        do {
            info = try await entry.volume.getVolumeInfo()
        } catch {
            logger.error("OpenVol/GetVolParms: volume info failed: \(error)")
            if let code = (error as? AFPVolumeError).flatMap({ AFPServerResultCode(rawValue: $0.resultCode) }), allowed.contains(code) {
                return r(code)
            }
            return r(.miscErr)
        }

        // Pack parameters in strict bitmap order (bits 0..11; Inside AppleTalk p. 13-47, ASIP 6.2.0 @ 10078050)
        let access = entry.access
        if bitmap & 0x0001 != 0 {  // Bit 0: Attributes (2B)
            // Inside AppleTalk pp. 13-102–13-103 & AFP 2.1 p. 8:
            // - AFP 1.1 & 2.0 define ONLY bit 0 (ReadOnly, 0x0001); bits 1..15 must be 0.
            // - AFP 2.1+ adds bit 1 (HasVolumePassword, 0x0002), bit 2 (SupportsFileIDs),
            //   bit 3 (SupportsCatSearch), and bit 4 (SupportsBlankAccessPrivs).
            var attributes: UInt16
            if isAFP21 {
                attributes = info.attributes & ~0x0003
                if isReadOnly(entry) { attributes |= 0x0001 }
                if access.password != nil { attributes |= 0x0002 }
            } else {
                attributes = isReadOnly(entry) ? 0x0001 : 0x0000
            }
            response.append(contentsOf: attributes.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Bit 1: Signature (2B) — 0x0002 Fixed Directory ID (Macintosh HFS)
            response.append(contentsOf: UInt16(2).bigEndianBytes)
        }
        if bitmap & 0x0004 != 0 {  // Bit 2: Creation date (4B AFP timestamp)
            response.append(contentsOf: info.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Bit 3: Modification date (4B AFP timestamp)
            response.append(contentsOf: info.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Bit 4: Backup date (4B; 0x80000000 = never backed up)
            response.append(contentsOf: UInt32(0x80000000).bigEndianBytes)
        }
        if bitmap & 0x0020 != 0 {  // Bit 5: Volume ID (2B)
            response.append(contentsOf: entry.volumeID.bigEndianBytes)
        }
        let sizes = Self.volumeSizes(free: info.freeBytes, total: info.totalBytes)
        if bitmap & 0x0040 != 0 {  // Bit 6: Bytes free (4B, clamped to Int32.max for Classic Mac safety)
            response.append(contentsOf: sizes.free.bigEndianBytes)
        }
        if bitmap & 0x0080 != 0 {  // Bit 7: Bytes total (4B, clamped to Int32.max for Classic Mac safety)
            response.append(contentsOf: sizes.total.bigEndianBytes)
        }

        // Bit 8 (0x0100): Volume Name offset (2B placeholder patched after bits 9..11 so
        // combined bitmaps like 0x0920 or 0x0FFF point past ExtBytesFree/ExtBytesTotal/BlockSize).
        let nameOffsetPos: Int?
        if bitmap & 0x0100 != 0 {
            nameOffsetPos = response.count
            response.append(contentsOf: UInt16(0).bigEndianBytes)
        } else {
            nameOffsetPos = nil
        }

        let extFree = info.freeBytes
        let extTotal = max(info.totalBytes, info.freeBytes)
        if bitmap & 0x0200 != 0 {  // Bit 9: Extended Bytes Free (8B BE UInt64, AFP 2.2+)
            response.append(contentsOf: extFree.bigEndianBytes)
        }
        if bitmap & 0x0400 != 0 {  // Bit 10: Extended Bytes Total (8B BE UInt64, AFP 2.2+)
            response.append(contentsOf: extTotal.bigEndianBytes)
        }
        if bitmap & 0x0800 != 0 {  // Bit 11: Block size (4B BE UInt32, AFP 2.2+)
            response.append(contentsOf: info.blockSize.bigEndianBytes)
        }

        // Patch Volume Name offset (relative to byte 2, after the 2-byte bitmap) and append Pascal string.
        if let offsetPos = nameOffsetPos {
            let nameOffset = UInt16(response.count - 2)
            response[offsetPos] = UInt8((nameOffset >> 8) & 0xFF)
            response[offsetPos + 1] = UInt8(nameOffset & 0xFF)
            let nameBytes = MacRomanCodec.encode(entry.name) ?? Data()
            response.append(UInt8(min(nameBytes.count, 27)))
            response.append(nameBytes.prefix(27))
        }

        logger.trace("OpenVol/GetVolParms response: \(response.count) bytes = \(response.hex(separator: " "))")
        return .success(response)
    }

    /// FPGetVolParms bytes free/total: 4 bytes in AFP 2.x. The spec calls
    /// them unsigned, and System 7 is reported to read them as signed, so
    /// both clamp to 2^31 - 1. Free space is kept as far as it fits (a
    /// Finder checks it before copying); the space used (total - free) is
    /// kept as far as it then fits; total = free + used.
    public static func volumeSizes(free: UInt64, total: UInt64) -> (free: UInt32, total: UInt32) {
        let cap = UInt64(Int32.max)
        let total = max(total, free)
        let shownFree = min(free, cap)
        let shownUsed = min(total - free, cap - shownFree)
        return (UInt32(shownFree), UInt32(shownFree + shownUsed))
    }

    // MARK: - Directory & File/Dir Parameter Commands

    func handleEnumerate(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 19 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        var reader = AFPRequestReader(payload, at: 2)
        let volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16
        let reqCount: UInt16, startIndex: UInt16, maxReply: UInt16, pathname: AFPPathname
        do {
            volumeID = try reader.u16()
            directoryID = try reader.u32()
            fileBitmap = try reader.u16()
            dirBitmap = try reader.u16()
            reqCount = try reader.u16()
            startIndex = try reader.u16()
            maxReply = try reader.u16()
            pathname = try reader.pathname()
        } catch {
            return failure(error, default: .paramErr)
        }

        logger.debug("Enumerate: vol=\(volumeID) dir=\(directoryID) start=\(startIndex) count=\(reqCount) fileBitmap=0x\(fileBitmap.hex(4)) dirBitmap=0x\(dirBitmap.hex(4))")

        guard let entry = openVolumeEntry(volumeID) else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        // Inside AppleTalk Ch. 13 pp. 13-73, 13-83–13-84:
        // Both bitmaps cannot be 0, and unsupported bits (such as bit 13 ProDOSInfo on AFP 1.1)
        // must return kFPBitmapErr (-5004).
        guard !(fileBitmap == 0 && dirBitmap == 0),
              (fileBitmap & ~protocolVersion.validFileBitmapMask) == 0,
              (dirBitmap & ~protocolVersion.validDirectoryBitmapMask) == 0 else {
            return r(.bitmapErr)
        }

        do {
            let (directory, name) = try await resolve(entry, directoryID, pathname)
            let items = try await entry.volume.enumerate(directoryID: directory, path: name)

            // Apply startIndex and count
            let startIdx = max(1, Int(startIndex)) - 1  // AFP uses 1-based indexing
            let endIdx = min(startIdx + Int(reqCount), items.count)

            if startIdx >= items.count {
                return .error(AFPServerResultCode.objectNotFound.rawValue)
            }

            let returnItems = startIdx < endIdx ? Array(items[startIdx..<endIdx]) : []

            // The reply holds whole structures only, up to MaxReplySize
            // (header included) and the ASP quantum.
            let limit = min(Int(maxReply == 0 ? UInt16.max : maxReply), kATPMaxTransactionPayload)
            var entries = Data()
            var count: UInt16 = 0
            for item in returnItems {
                let entryData = buildFileDirEntry(item: item, fileBitmap: fileBitmap, dirBitmap: dirBitmap)

                // Calculate entry length including length byte itself and any padding
                let entryWithLengthByte = entryData.count + 1
                let needsPad = (entryWithLengthByte % 2 != 0)
                let entryLen = needsPad ? entryWithLengthByte + 1 : entryWithLengthByte
                guard entryLen <= 255, 6 + entries.count + entryLen <= limit else { break }

                entries.append(UInt8(entryLen))
                entries.append(entryData)
                if needsPad {
                    entries.append(0)
                }
                count += 1
            }
            if count == 0 && !returnItems.isEmpty {
                // MaxReplySize cannot hold a single structure.
                return .error(AFPServerResultCode.paramErr.rawValue)
            }

            // Build response
            var response = Data()
            response.append(contentsOf: fileBitmap.bigEndianBytes)
            response.append(contentsOf: dirBitmap.bigEndianBytes)
            response.append(contentsOf: count.bigEndianBytes)
            response.append(entries)

            logger.debug("Enumerate response: \(count) items, \(response.count) bytes")
            logger.trace("Enumerate hex: \(response.hex(separator: " "))")
            return .success(response)

        } catch {
            logger.error("Enumerate FAILED: \(error)")
            return failure(error)
        }
    }

    func handleGetFileDirParams(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPServerResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 13 else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        var reader = AFPRequestReader(payload, at: 2)
        let volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16, pathname: AFPPathname
        do {
            volumeID = try reader.u16()
            directoryID = try reader.u32()
            fileBitmap = try reader.u16()
            dirBitmap = try reader.u16()
            pathname = try reader.pathname()
        } catch {
            return failure(error, default: .paramErr)
        }

        logger.debug("GetFileDirParams: vol=\(volumeID) dir=\(directoryID) fileBitmap=0x\(fileBitmap.hex(4)) dirBitmap=0x\(dirBitmap.hex(4))")

        guard let entry = openVolumeEntry(volumeID) else {
            return .error(AFPServerResultCode.paramErr.rawValue)
        }

        do {
            let item = try await lookUp(entry, directoryID, pathname)

            // Inside AppleTalk Ch. 13 pp. 13-83–13-85: validate the applicable bitmap for the
            // resolved object type (null bitmap 0 is allowed on FPGetFileDirParms).
            if item.isDirectory {
                guard (dirBitmap & ~protocolVersion.validDirectoryBitmapMask) == 0 else {
                    return r(.bitmapErr)
                }
            } else {
                guard (fileBitmap & ~protocolVersion.validFileBitmapMask) == 0 else {
                    return r(.bitmapErr)
                }
            }

            var response = Data()
            let actualFileBitmap = item.isDirectory ? UInt16(0) : fileBitmap
            let actualDirBitmap = item.isDirectory ? dirBitmap : UInt16(0)

            response.append(contentsOf: actualFileBitmap.bigEndianBytes)
            response.append(contentsOf: actualDirBitmap.bigEndianBytes)

            let entryData = buildFileDirEntry(
                item: item,
                fileBitmap: actualFileBitmap,
                dirBitmap: actualDirBitmap,
                includePadByte: true  // FPGetFileDirParams includes pad byte
            )
            response.append(entryData)

            logger.trace("GetFileDirParams response: \(response.count) bytes, isDir=\(item.isDirectory), hex=\(response.hex(separator: " "))")
            return .success(response)

        } catch {
            logger.error("GetFileDirParams FAILED: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPServerResultCode.objectNotFound.rawValue)
        }
    }

    /// `FPSetFileDirParms` (`0x23`), `FPSetDirParms` (`0x1D`), and `FPSetFileParms` (`0x1E`)
    /// share a common wire layout (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-132–13-139):
    /// command, pad, volume ID, directory ID, bitmap, path type, pathname, even-alignment pad,
    /// and parameters in ascending bitmap order.
    ///
    /// Enforces version-specific bitmap validation (rejecting AFP 2.0+ bit 13 `ProDOSInfo` on
    /// AFP 1.1 with `kFPBitmapErr -5004`), read-only volume errors (`kFPAccessDenied` on AFP 1.1
    /// vs `kFPVolLocked` on AFP 2.0+), and the AFP 1.1 `ReadOnly` attribute expansion rule
    /// (bit 5 expands to `WriteInhibit | RenameInhibit | DeleteInhibit`, p. 13-21).
    func handleSetFileDirParms(_ payload: Data, commandCode: UInt8 = 0x23) async -> AFPServerResponse {
        do {
            var reader = AFPRequestReader(payload, at: 2)
            let volumeID = try reader.u16()
            let directoryID = try reader.u32()
            let bitmap = try reader.u16()
            let pathname = try reader.pathname()
            reader.alignEven()
            let parameters = Data(try reader.take(reader.remaining))
            guard let entry = openVolumeEntry(volumeID) else { return .error(AFPServerResultCode.paramErr.rawValue) }
            let validMask = (commandCode == 0x1D)
                ? protocolVersion.validSetDirBitmapMask
                : protocolVersion.validSetFileBitmapMask
            guard (bitmap & ~validMask) == 0 else {
                return r(.bitmapErr)
            }
            guard !isReadOnly(entry) else { return r(readOnlyVolumeError) }
            let (directory, name) = try await resolve(entry, directoryID, pathname)
            logger.debug("SetFileDirParms: cmd=0x\(commandCode.hex(2)) volID=\(volumeID) dirID=\(directory) bitmap=0x\(bitmap.hex(4))")
            var params = try SettableFileDirParams(bitmap: bitmap, parameters: parameters)
            if bitmap & SettableFileDirParams.attributesBit != 0 {
                let targetIsDirectory: Bool
                switch commandCode {
                case 0x1D: targetIsDirectory = true
                case 0x1E: targetIsDirectory = false
                default:
                    // FPSetFileDirParms (0x23) can target either a file or directory; inspect the
                    // target only when Attributes (bit 0) is actually being modified.
                    targetIsDirectory = (try? await entry.volume.getFileDirParams(directoryID: directory, path: name).isDirectory) ?? false
                }
                guard let normalized = protocolVersion.normalizedSetAttributes(
                    wireValue: params.attributes,
                    isDirectory: targetIsDirectory
                ) else {
                    return r(.bitmapErr)
                }
                params.attributes = normalized
            }
            try await entry.volume.setFileDirParams(directoryID: directory, path: name, params: params)
            return .success()
        } catch {
            logger.warning("SetFileDirParms failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    func buildFileDirEntry(item: ServerFileInfo, fileBitmap: UInt16, dirBitmap: UInt16, includePadByte: Bool = false) -> Data {
        var entry = Data()

        // First byte indicates if it's a directory (FileDirFlag)
        entry.append(item.isDirectory ? 0x80 : 0x00)
        // Pad byte only for FPGetFileDirParams, NOT for FPEnumerate
        if includePadByte {
            entry.append(0x00)
        }

        let bitmap = item.isDirectory ? dirBitmap : fileBitmap

        // Build parameters in bitmap order (Inside AppleTalk Ch. 13 pp. 13-83–13-88)
        if bitmap & 0x0001 != 0 {  // Attributes (masked for negotiated AFP version; p. 13-17, 13-20–13-21)
            let wireAttrs = protocolVersion.wireAttributes(raw: item.attributes, isDirectory: item.isDirectory)
            entry.append(contentsOf: wireAttrs.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Parent DirID
            entry.append(contentsOf: item.parentDirectoryID.bigEndianBytes)
        }
        if bitmap & 0x0004 != 0 {  // Creation date
            entry.append(contentsOf: item.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Modification date
            entry.append(contentsOf: item.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Backup date
            entry.append(contentsOf: UInt32(0x80000000).bigEndianBytes)  // Never
        }
        if bitmap & 0x0020 != 0 {  // FinderInfo (32 bytes)
            entry.append(item.finderInfo)
        }

        // Store position for name offsets
        var longNameOffset: Int? = nil
        var shortNameOffset: Int? = nil

        if bitmap & 0x0040 != 0 {  // Long name offset
            longNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
        }
        if bitmap & 0x0080 != 0 {  // Short name offset
            shortNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)  // Placeholder
        }

        if bitmap & 0x0100 != 0 {  // NodeID
            entry.append(contentsOf: item.nodeID.bigEndianBytes)
        }

        if item.isDirectory {
            // Directory-specific parameters
            if bitmap & 0x0200 != 0 {  // Offspring count
                entry.append(contentsOf: item.offspringCount.bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {  // Owner ID (4 bytes)
                entry.append(contentsOf: UInt32(0).bigEndianBytes)
            }
            if bitmap & 0x0800 != 0 {  // Group ID (4 bytes)
                entry.append(contentsOf: UInt32(0).bigEndianBytes)
            }
            if bitmap & 0x1000 != 0 {  // Access Rights (4 bytes)
                let accessRights: UInt32 = 0x87_07_07_07
                entry.append(contentsOf: accessRights.bigEndianBytes)
            }
        } else {
            // File-specific parameters
            if bitmap & 0x0200 != 0 {  // Data fork length
                let dataLen = UInt32(clamping: item.dataForkLength)
                logger.trace("buildFileDirEntry: dataForkLength=\(item.dataForkLength) encoded as \(dataLen)")
                entry.append(contentsOf: dataLen.bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {  // Resource fork length
                entry.append(contentsOf: UInt32(clamping: item.resourceForkLength).bigEndianBytes)
            }
        }

        // Bit 13 (0x2000): 6-byte ProDOS Info (AFP 2.0+ only, Apple IIgs GS/OS;
        // Inside AppleTalk Ch. 13 p. 13-18 Figure 13-4). Placed after all lower-bit
        // fixed parameters and before variable-length LongName/ShortName strings.
        if bitmap & 0x2000 != 0 {
            entry.append(Self.proDOSInfo6(for: item))
        }

        // Append names at end and update offsets
        let baseOffset = includePadByte ? 2 : 1
        let nameBytes = MacRomanCodec.encode(item.name) ?? item.name.data(using: .utf8) ?? Data()

        if let offsetPos = longNameOffset {
            let namePosition = entry.count  // Absolute position in entry
            let relativeOffset = UInt16(namePosition - baseOffset)
            logger.trace("buildFileDirEntry: longNameOffset pos=\(offsetPos), namePos=\(namePosition), relativeOffset=\(relativeOffset)")
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            // Long name (Pascal string, up to 31 chars)
            entry.append(UInt8(min(nameBytes.count, 31)))
            entry.append(nameBytes.prefix(31))
        }

        if let offsetPos = shortNameOffset {
            let namePosition = entry.count  // Absolute position in entry
            let relativeOffset = UInt16(namePosition - baseOffset)
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            // Short name (Pascal string, up to 12 chars - 8.3 format)
            entry.append(UInt8(min(nameBytes.count, 12)))
            entry.append(nameBytes.prefix(12))
        }

        logger.trace("buildFileDirEntry: name='\(item.name)' isDir=\(item.isDirectory) bitmap=0x\(bitmap.hex(4)) entry.count=\(entry.count) fullHex=\(entry.hex(separator: " "))")
        return entry
    }
}
