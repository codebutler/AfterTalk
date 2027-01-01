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
        let level = access(to: entry, from: origin)
        // A computer that uses a peer's address may do what it could do with its own, and nothing that the peer may not.
        return session.isOriginVerified ? level : level.lesser(access(to: entry, from: .localLAN))
    }

    private func access(
        to entry: AFPServerSharedState.LiveVolumeEntry, from origin: AFPSessionOrigin
    ) -> AFPShareAccessLevel {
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

    /// The folder's offspring. The first request of an `FPEnumerate` sequence (Start Index 1)
    /// reads the folder; the ones that continue it use the same listing for a few seconds unless
    /// the volume was changed through AFP meanwhile. Reading it again for every page costs the
    /// square of the folder's size, and a host change between pages would shift the index and
    /// make a client miss or repeat entries (*Inside AppleTalk* p. 13-75).
    func listing(
        _ entry: AFPServerSharedState.LiveVolumeEntry, directoryID: UInt32, path: String, continuing: Bool
    ) async throws -> [ServerFileInfo] {
        let generation = shared.catalogGeneration(for: entry.volumeID)
        if continuing, let kept = enumeration,
           kept.volumeID == entry.volumeID, kept.directoryID == directoryID, kept.path == path,
           kept.generation == generation, ContinuousClock.now - kept.taken < .seconds(10) {
            return kept.items
        }
        let items = try await entry.volume.enumerate(directoryID: directoryID, path: path)
        enumeration = (entry.volumeID, directoryID, path, generation, .now, items)
        return items
    }

    // MARK: - Volume Commands

    func handleOpenVol(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 5 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            var reader = AFPRequestReader(payload, at: 2)
            let bitmap = try reader.u16()
            let volumeName = try reader.string(utf8: isAFP3, encoding: config.macEncoding)
            reader.alignEven()
            // The volume password: 8 bytes, null-padded, when sent.
            let password = reader.remaining >= 8 ? try reader.take(8) : nil

            logger.debug("OpenVol: '\(volumeName)' bitmap=0x\(bitmap.hex(4))")

            // Find volume in the live shared registry using authentic ASIP 6.2.0 MacRoman
            // FastRelString (s1[0x2904c]). Preserves kFPObjectNotFound (-5018) for unknown or
            // live-removed volume names (matching AfterTalkEmbed / EmbedClientOpsTests expectations).
            guard let entry = shared.volume(named: volumeName, classicEncoding: isAFP3 ? nil : config.macEncoding) else {
                return .error(AFPResultCode.objectNotFound.rawValue)
            }
            let access = entry.access
            if effectiveAccess(for: entry) == .hidden {
                return .error(AFPResultCode.accessDenied.rawValue)
            }
            if isGuest && !access.guestAllowed {
                if case .localLAN = loginOrigin {
                    return .error(AFPResultCode.accessDenied.rawValue)
                }
            }
            if let required = access.password {
                // Guessed passwords are counted per client, like logins, but apart from them.
                let throttleKey = "vol\(entry.volumeID):\(session.clientThrottleKey)"
                guard !loginThrottle.isLockedOut(throttleKey) else { return r(.accessDenied) }
                guard let password, constantTimeEqual(Self.paddedPassword(required), password) else {
                    if password != nil { loginThrottle.failed(throttleKey) }
                    return .error(AFPResultCode.accessDenied.rawValue)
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
            if response.errorCode == 0 {
                guard shared.volume(id: entry.volumeID) != nil else {
                    return .error(AFPResultCode.objectNotFound.rawValue)
                }
                openVolumes.insert(entry.volumeID)
            }
            return response
        } catch {
            return .error(AFPResultCode.paramErr.rawValue)
        }
    }

    func handleCloseVol(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let volumeID = payload.readUInt16(at: 2)
        // Inside AppleTalk Ch. 13 p. 13-62: closing a volume not currently open in this session
        // returns kFPParamErr (-5019).
        guard openVolumes.contains(volumeID) else {
            return .error(AFPResultCode.paramErr.rawValue)
        }
        // p. 13-62: "the user can make no further calls to this volume", so its forks are closed;
        // left open, their deny modes and locks would keep other users out.
        await invalidateVolume(volumeID)

        logger.debug("CloseVol: \(volumeID)")
        return .success()
    }

    func handleGetVolParams(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 6 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let volumeID = payload.readUInt16(at: 2)
        let bitmap = payload.readUInt16(at: 4)

        guard let entry = openVolumeEntry(volumeID) else {
            return .error(AFPResultCode.paramErr.rawValue)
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
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let volumeID = payload.readUInt16(at: 2)

        logger.debug("Flush: volID=\(volumeID)")

        guard let entry = openVolumeEntry(volumeID) else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            try await entry.volume.flush()
            return .success()
        } catch {
            logger.error("Flush failed: \(error)")
            return failure(error)
        }
    }

    /// `FPSyncDir` (`0x4E` / `78`; *Apple Filing Protocol Reference*, AFP 3.2+):
    /// durably flush directory metadata on an open volume (`cmd(1) | pad(1) | volID(2) | dirID(4)`).
    ///
    /// Required by Mac OS X 10.5–10.7 Time Machine to commit `.sparsebundle` directory mutations
    /// to stable storage (`fcntl(F_FULLFSYNC)` on macOS, `fsync()` on Linux).
    func handleSyncDir(_ payload: Data) async -> AFPServerResponse {
        guard isAFP3 else { return r(.callNotSupported) }
        guard payload.count >= 8 else { return r(.paramErr) }
        let volumeID = payload.readUInt16(at: 2)
        let directoryID = payload.readUInt32(at: 4)
        guard directoryID >= 2 else { return r(.paramErr) }
        guard let entry = openVolumeEntry(volumeID) else { return r(.paramErr) }
        do {
            try await entry.volume.syncDirectory(directoryID: directoryID)
            return .success()
        } catch {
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
        allowed: Set<AFPResultCode>,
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
            if let code = (error as? AFPVolumeError).flatMap({ AFPResultCode(rawValue: $0.resultCode) }), allowed.contains(code) {
                return r(code)
            }
            return r(.miscErr)
        }

        // Pack parameters in strict bitmap order (bits 0..11; Inside AppleTalk p. 13-47, ASIP 6.2.0 @ 10078050)
        let access = entry.access
        if bitmap & 0x0001 != 0 {  // Bit 0: Attributes (2B)
            // Inside AppleTalk pp. 13-102–13-103, AFP 2.1 p. 8, & Apple Filing Protocol Reference (AFP 3.0+):
            // - AFP 1.1 & 2.0 define ONLY bit 0 (ReadOnly, 0x0001); bits 1..15 must be 0.
            // - AFP 2.1–2.3 adds bit 1 (HasVolumePassword, 0x0002), bit 2 (SupportsFileIDs),
            //   bit 3 (SupportsCatSearch), and bit 4 (SupportsBlankAccessPrivs).
            // - AFP 3.0+ adds bit 5 (kSupportsUnixPrivs 0x0020), bit 6 (kSupportsUTF8Names 0x0040),
            //   and bit 9 (kNoExchangeFiles 0x0200, since FPExchangeFiles is not implemented).
            var attributes: UInt16
            if isAFP21 {
                // Only what this server does itself. A bridged volume also reports what its own server can do, such as
                // file IDs, extended attributes and ACLs, and there are no commands for these here.
                attributes = 0
                // Advertise kSupportsCatSearch (bit 3 = 0x0008; AFP Version 2.1 p. 8) on all AFP 2.1+
                // and AFP 3.x volumes so Classic Mac Find File/Sherlock and macOS Finder use server-side
                // FPCatSearch / FPCatSearchExt automatically.
                attributes |= AFPVolumeAttributes.supportsCatSearch
                if isReadOnly(entry) { attributes |= AFPVolumeAttributes.readOnly }
                if access.password != nil { attributes |= AFPVolumeAttributes.hasVolumePassword }
                if isAFP3 {
                    // Advertise only the AFP 3.0–3.2 volume capabilities AfterTalk genuinely implements:
                    // UNIX privileges (0x0020), UTF-8 names (0x0040), and NoExchangeFiles (0x0200).
                    // AFP ACLs/UUIDs (0x0800) are not implemented, matching `_adisk._tcp` `adVF=0x81`.
                    attributes |= AFPVolumeAttributes.supportsUnixPrivs
                        | AFPVolumeAttributes.supportsUTF8Names
                        | AFPVolumeAttributes.noExchangeFiles
                }
            } else {
                attributes = isReadOnly(entry) ? AFPVolumeAttributes.readOnly : 0x0000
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
            response.append(contentsOf: info.backupDate.bigEndianBytes)
        }
        if bitmap & 0x0020 != 0 {  // Bit 5: Volume ID (2B)
            response.append(contentsOf: entry.volumeID.bigEndianBytes)
        }
        // Apply per-volume legacy 2 GB / 4 GB free-space capping (Netatalk #3038) so System 7
        // and Mac OS 8–9 / AppleShare 3.7.4 receive consistent, non-overflowing 32-bit & 64-bit sizes.
        var sizes = entry.legacyVolumeSizeCap.apply(free: info.freeBytes, total: info.totalBytes)
        if !isAFP3, info.isWholeHostDisk {
            // Before it copies a volume by its icon, the Finder checks that the used space, total
            // minus free, fits on the destination. With the figures of the whole host disk, Mac OS
            // 8.1 (AFP 2.2) refused with "the disk is too small". The 32-bit fields would also show
            // the host's used space once it has less than 2 GB free. The size of the shared files
            // is not known, so show no used space, but never a volume without any size.
            sizes.extFree = steadyFreeSpace(
                of: entry.volumeID, free: sizes.extFree, sendsTotal: bitmap & 0x0400 != 0
            )
            sizes.total32 = max(sizes.free32, info.blockSize)
            sizes.extTotal = max(sizes.extFree, UInt64(info.blockSize))
        }
        if bitmap & 0x0040 != 0 {  // Bit 6: Bytes free (4B)
            response.append(contentsOf: sizes.free32.bigEndianBytes)
        }
        if bitmap & 0x0080 != 0 {  // Bit 7: Bytes total (4B)
            response.append(contentsOf: sizes.total32.bigEndianBytes)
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

        if bitmap & 0x0200 != 0 {  // Bit 9: Extended Bytes Free (8B BE UInt64, AFP 2.2+)
            response.append(contentsOf: sizes.extFree.bigEndianBytes)
        }
        if bitmap & 0x0400 != 0 {  // Bit 10: Extended Bytes Total (8B BE UInt64, AFP 2.2+)
            response.append(contentsOf: sizes.extTotal.bigEndianBytes)
        }
        if bitmap & 0x0800 != 0 {  // Bit 11: Block size (4B BE UInt32, AFP 2.2+)
            response.append(contentsOf: info.blockSize.bigEndianBytes)
        }

        // Patch Volume Name offset (relative to byte 2, after the 2-byte bitmap) and append Pascal string.
        // On AFP 3.0+, volume name is UTF-8 (up to 255 bytes); on AFP 1.1–2.2, configured Mac script (max 27 bytes).
        if let offsetPos = nameOffsetPos {
            let nameOffset = UInt16(response.count - 2)
            response[offsetPos] = UInt8((nameOffset >> 8) & 0xFF)
            response[offsetPos + 1] = UInt8(nameOffset & 0xFF)
            if isAFP3 {
                let utf8Bytes = Array(entry.name.utf8.prefix(255))
                response.append(UInt8(utf8Bytes.count))
                response.append(contentsOf: utf8Bytes)
            } else {
                let nameBytes = shared.classicName(of: entry, encoding: config.macEncoding)
                response.append(UInt8(nameBytes.count))
                response.append(nameBytes)
            }
        }

        logger.trace("OpenVol/GetVolParms response: \(response.count) bytes = \(response.hex(separator: " "))")
        return .success(response)
    }

    /// The free space to show an AFP 2.x client for a folder on a disk that other programs use too.
    ///
    /// The Finder of Mac OS 8.1 reads `ExtBytesTotal` when it mounts a volume and afterwards polls only
    /// the free space (`FPGetVolParms` bitmap `0x0248`), so everything written to the host disk since
    /// then would count as shared files, and copying the volume by its icon would fail with "the disk is
    /// too small". The figure sent with the total therefore stays while at least 2 GB are free, the
    /// largest file such a client can write. Below that, the real figure matters more.
    private func steadyFreeSpace(of volumeID: UInt16, free: UInt64, sendsTotal: Bool) -> UInt64 {
        if sendsTotal { shownFreeSpace[volumeID] = free }
        guard free >= AFPLegacyVolumeSizeCap.limit2GB, let shown = shownFreeSpace[volumeID] else { return free }
        return shown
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
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 19 else {
            return .error(AFPResultCode.paramErr.rawValue)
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
            pathname = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
        } catch {
            return failure(error, default: .paramErr)
        }

        logger.debug("Enumerate: vol=\(volumeID) dir=\(directoryID) start=\(startIndex) count=\(reqCount) fileBitmap=0x\(fileBitmap.hex(4)) dirBitmap=0x\(dirBitmap.hex(4))")

        guard let entry = openVolumeEntry(volumeID) else {
            return .error(AFPResultCode.paramErr.rawValue)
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
            let rawItems = try await listing(entry, directoryID: directory, path: name, continuing: startIndex > 1)

            // Inside AppleTalk, 2nd Ed., Ch. 13, FPEnumerate, p. 13-74:
            // If File Bitmap is 0, enumerate only directory offspring (StartIndex indexes directories);
            // if Directory Bitmap is 0, enumerate only file offspring (StartIndex indexes files).
            let items: [ServerFileInfo]
            if fileBitmap == 0 {
                items = rawItems.filter(\.isDirectory)
            } else if dirBitmap == 0 {
                items = rawItems.filter { !$0.isDirectory }
            } else {
                items = rawItems
            }

            // Apply startIndex and count
            let startIdx = max(1, Int(startIndex)) - 1  // AFP uses 1-based indexing
            let endIdx = min(startIdx + Int(reqCount), items.count)

            if startIdx >= items.count {
                return .error(AFPResultCode.objectNotFound.rawValue)
            }

            let returnItems = startIdx < endIdx ? Array(items[startIdx..<endIdx]) : []

            // The reply holds whole structures only, up to MaxReplySize
            // (header included) and the ASP quantum.
            let limit = min(Int(maxReply == 0 ? UInt16.max : maxReply), session.maxReplyQuantum)
            let roVol = isReadOnly(entry)
            var entries = Data()
            var count: UInt16 = 0
            for item in returnItems {
                let entryData = buildFileDirEntry(
                    item: item,
                    fileBitmap: fileBitmap,
                    dirBitmap: dirBitmap,
                    includePadByte: false,
                    isReadOnlyVolume: roVol
                )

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
                return .error(AFPResultCode.paramErr.rawValue)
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

    /// Handle `FPEnumerateExt` (`0x42` / `66`, AFP 3.0+) and `FPEnumerateExt2` (`0x44` / `68`, AFP 3.1+).
    ///
    /// Wire request (*Apple Filing Protocol Reference*, `FPEnumerateExt` & `FPEnumerateExt2`):
    /// - `cmd(1) | pad(1) | volID(2) | dirID(4) | fileBitmap(2) | dirBitmap(2) | reqCount(2)`
    /// - `FPEnumerateExt`: `startIndex(2, Int16) | maxReplySize(2, Int16) | pathname`
    /// - `FPEnumerateExt2`: `startIndex(4, Int32) | maxReplySize(4, Int32) | pathname`
    ///
    /// Wire reply (identical for both `Ext` and `Ext2`):
    /// - `fileBitmap(2) | dirBitmap(2) | actCount(2) | entries...`
    /// - Each entry: `structSize(2, UInt16 BE, total entry bytes including structSize & pad) |
    ///   fileDirFlag(1) | pad(1) | parameters... | [evenPad]`
    /// - All variable name offsets (`LongName`, `ShortName`, `UTF8Name`) are measured relative to the
    ///   start of `parameters` (immediately after `fileDirFlag + pad`, i.e., byte 4 of the entry).
    func handleEnumerateExt(_ payload: Data, isExt2: Bool) async -> AFPServerResponse {
        guard isLoggedIn else { return r(.userNotAuth) }
        guard isExt2 ? isAFP31 : isAFP3 else { return r(.callNotSupported) }

        var reader = AFPRequestReader(payload, at: 2)
        let volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16
        let reqCount: Int, startIndex: Int, maxReply: Int, pathname: AFPPathname
        do {
            volumeID = try reader.u16()
            directoryID = try reader.u32()
            fileBitmap = try reader.u16()
            dirBitmap = try reader.u16()
            reqCount = Int(Int16(bitPattern: try reader.u16()))
            if isExt2 {
                startIndex = Int(Int32(bitPattern: try reader.u32()))
                maxReply = Int(Int32(bitPattern: try reader.u32()))
            } else {
                startIndex = Int(Int16(bitPattern: try reader.u16()))
                maxReply = Int(Int16(bitPattern: try reader.u16()))
            }
            pathname = try reader.pathname(
                allowUTF8: true,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
        } catch {
            return failure(error, default: .paramErr)
        }

        guard reqCount > 0, startIndex >= 1, maxReply >= 0 else {
            return r(.paramErr)
        }
        guard let entry = openVolumeEntry(volumeID) else {
            return r(.paramErr)
        }
        guard !(fileBitmap == 0 && dirBitmap == 0),
              (fileBitmap & ~protocolVersion.validFileBitmapMask) == 0,
              (dirBitmap & ~protocolVersion.validDirectoryBitmapMask) == 0 else {
            return r(.bitmapErr)
        }

        do {
            let (directory, name) = try await resolve(entry, directoryID, pathname)
            let rawItems = try await listing(entry, directoryID: directory, path: name, continuing: startIndex > 1)

            // Inside AppleTalk, 2nd Ed., Ch. 13, FPEnumerate, p. 13-74 & Apple Filing Protocol Reference:
            // If File Bitmap is 0, enumerate only directories; if Directory Bitmap is 0, only files.
            let items: [ServerFileInfo]
            if fileBitmap == 0 {
                items = rawItems.filter(\.isDirectory)
            } else if dirBitmap == 0 {
                items = rawItems.filter { !$0.isDirectory }
            } else {
                items = rawItems
            }

            let startIdx = startIndex - 1
            if startIdx >= items.count {
                return r(.objectNotFound)
            }
            let endIdx = min(startIdx + reqCount, items.count)
            let returnItems = Array(items[startIdx..<endIdx])

            let quantum = max(session.maxReplyQuantum, 131_072)
            let limit = maxReply == 0 ? quantum : min(maxReply, quantum)
            let roVol = isReadOnly(entry)

            var entries = Data()
            var count: UInt16 = 0
            for item in returnItems {
                let entryData = buildFileDirEntry(
                    item: item,
                    fileBitmap: fileBitmap,
                    dirBitmap: dirBitmap,
                    includePadByte: true,
                    isReadOnlyVolume: roVol
                )
                // Entry = 2-byte StructSize + (FileDirFlag + Pad + Params) + optional even-alignment pad.
                let rawLen = 2 + entryData.count
                let needsPad = (rawLen % 2 != 0)
                let structSize = needsPad ? rawLen + 1 : rawLen
                guard structSize <= Int(UInt16.max), 6 + entries.count + structSize <= limit else {
                    break
                }
                entries.append(contentsOf: UInt16(structSize).bigEndianBytes)
                entries.append(entryData)
                if needsPad {
                    entries.append(0)
                }
                count += 1
            }
            if count == 0 && !returnItems.isEmpty {
                return r(.paramErr)
            }

            var response = Data(capacity: 6 + entries.count)
            response.append(contentsOf: fileBitmap.bigEndianBytes)
            response.append(contentsOf: dirBitmap.bigEndianBytes)
            response.append(contentsOf: count.bigEndianBytes)
            response.append(entries)
            return .success(response)
        } catch {
            logger.error("EnumerateExt\(isExt2 ? "2" : "") FAILED: \(error)")
            return failure(error)
        }
    }

    func handleGetFileDirParams(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 13 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        var reader = AFPRequestReader(payload, at: 2)
        let volumeID: UInt16, directoryID: UInt32, fileBitmap: UInt16, dirBitmap: UInt16, pathname: AFPPathname
        do {
            volumeID = try reader.u16()
            directoryID = try reader.u32()
            fileBitmap = try reader.u16()
            dirBitmap = try reader.u16()
            pathname = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
        } catch {
            return failure(error, default: .paramErr)
        }

        logger.debug("GetFileDirParams: vol=\(volumeID) dir=\(directoryID) fileBitmap=0x\(fileBitmap.hex(4)) dirBitmap=0x\(dirBitmap.hex(4))")

        guard let entry = openVolumeEntry(volumeID) else {
            return .error(AFPResultCode.paramErr.rawValue)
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
                includePadByte: true,  // FPGetFileDirParams includes pad byte
                isReadOnlyVolume: isReadOnly(entry)
            )
            response.append(entryData)

            logger.trace("GetFileDirParams response: \(response.count) bytes, isDir=\(item.isDirectory), hex=\(response.hex(separator: " "))")
            return .success(response)

        } catch {
            logger.error("GetFileDirParams FAILED: \(error)")
            if let afpError = error as? AFPVolumeError {
                return .error(afpError.resultCode)
            }
            return .error(AFPResultCode.objectNotFound.rawValue)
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
            let pathname = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            reader.alignEven()
            let parameters = Data(try reader.take(reader.remaining))
            guard let entry = openVolumeEntry(volumeID) else { return .error(AFPResultCode.paramErr.rawValue) }
            let validMask = (commandCode == 0x1D)
                ? protocolVersion.validSetDirBitmapMask
                : protocolVersion.validSetFileBitmapMask
            guard (bitmap & ~validMask) == 0 else {
                return r(.bitmapErr)
            }
            guard !isReadOnly(entry) else { return r(readOnlyVolumeError) }
            let (directory, name) = try await resolve(entry, directoryID, pathname)
            logger.debug("SetFileDirParms: cmd=0x\(commandCode.hex(2)) volID=\(volumeID) dirID=\(directory) bitmap=0x\(bitmap.hex(4))")
            var params = try SettableFileDirParams(bitmap: bitmap, parameters: parameters, isAFP3: isAFP3)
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
            shared.noteCatalogMutation(volumeID: entry.volumeID)
            return .success()
        } catch {
            logger.warning("SetFileDirParms failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    func buildFileDirEntry(
        item: ServerFileInfo,
        fileBitmap: UInt16,
        dirBitmap: UInt16,
        includePadByte: Bool = false,
        isReadOnlyVolume: Bool = false
    ) -> Data {
        var entry = Data()

        // First byte indicates if it's a directory (FileDirFlag)
        entry.append(item.isDirectory ? 0x80 : 0x00)
        // Pad byte for FPGetFileDirParms / FPEnumerateExt / FPEnumerateExt2 (NOT for classic FPEnumerate)
        if includePadByte {
            entry.append(0x00)
        }

        let bitmap = item.isDirectory ? dirBitmap : fileBitmap

        // Build parameters in strict ascending bitmap order (bits 0..15):
        // - Inside AppleTalk Ch. 13 pp. 13-83–13-88 (AFP 1.1–2.x)
        // - Apple Filing Protocol Reference (AFP 3.0+: ExtDataForkLen 0x0800, LaunchLimit 0x1000,
        //   UTF8Name 0x2000 replacing ProDOSInfo, ExtRsrcForkLen 0x4000, UnixPrivs 0x8000)
        if bitmap & 0x0001 != 0 {  // Bit 0: Attributes (masked for negotiated AFP version; p. 13-17, 13-20–13-21)
            let wireAttrs = protocolVersion.wireAttributes(raw: item.attributes, isDirectory: item.isDirectory)
            entry.append(contentsOf: wireAttrs.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 {  // Bit 1: Parent DirID (4B)
            entry.append(contentsOf: item.parentDirectoryID.bigEndianBytes)
        }
        if bitmap & 0x0004 != 0 {  // Bit 2: Creation date (4B)
            entry.append(contentsOf: item.creationDate.bigEndianBytes)
        }
        if bitmap & 0x0008 != 0 {  // Bit 3: Modification date (4B)
            entry.append(contentsOf: item.modificationDate.bigEndianBytes)
        }
        if bitmap & 0x0010 != 0 {  // Bit 4: Backup date (4B; 0x80000000 = never backed up)
            entry.append(contentsOf: item.backupDate.bigEndianBytes)
        }
        if bitmap & 0x0020 != 0 {  // Bit 5: FinderInfo (32B)
            entry.append(Self.finderInfo32(item.finderInfo))
        }

        // Store placeholder offsets for variable-length names
        var longNameOffset: Int? = nil
        var shortNameOffset: Int? = nil
        var utf8NameOffset: Int? = nil

        if bitmap & 0x0040 != 0 {  // Bit 6: Long name offset (2B)
            longNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)
        }
        if bitmap & 0x0080 != 0 {  // Bit 7: Short name offset (2B)
            shortNameOffset = entry.count
            entry.append(contentsOf: UInt16(0).bigEndianBytes)
        }

        if bitmap & 0x0100 != 0 {  // Bit 8: NodeID (4B)
            entry.append(contentsOf: item.nodeID.bigEndianBytes)
        }

        let accessRights: UInt32 = isReadOnlyVolume ? 0x83_03_03_03 : 0x87_07_07_07

        if item.isDirectory {
            // Directory-specific parameters (bits 9..12)
            if bitmap & 0x0200 != 0 {  // Bit 9: Offspring count (2B)
                entry.append(contentsOf: item.offspringCount.bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {  // Bit 10: Owner ID (4B)
                entry.append(contentsOf: UInt32(isGuest ? 0 : userID).bigEndianBytes)
            }
            if bitmap & 0x0800 != 0 {  // Bit 11: Group ID (4B)
                entry.append(contentsOf: UInt32(0).bigEndianBytes)
            }
            if bitmap & 0x1000 != 0 {  // Bit 12: Access Rights (4B)
                entry.append(contentsOf: accessRights.bigEndianBytes)
            }
        } else {
            // File-specific parameters (bits 9..12)
            if bitmap & 0x0200 != 0 {  // Bit 9: Data fork length (4B; clamped for 32-bit field)
                let dataLen = isAFP3
                    ? UInt32(clamping: max(0, item.dataForkLength))
                    : Self.forkLength(item.dataForkLength)
                logger.trace("buildFileDirEntry: dataForkLength=\(item.dataForkLength) encoded as \(dataLen)")
                entry.append(contentsOf: dataLen.bigEndianBytes)
            }
            if bitmap & 0x0400 != 0 {  // Bit 10: Resource fork length (4B)
                let rsrcLen = isAFP3
                    ? UInt32(clamping: max(0, item.resourceForkLength))
                    : Self.forkLength(item.resourceForkLength)
                entry.append(contentsOf: rsrcLen.bigEndianBytes)
            }
            if isAFP3 && bitmap & 0x0800 != 0 {  // Bit 11 (AFP 3.0+): ExtDataForkLen (8B UInt64 BE)
                entry.append(contentsOf: UInt64(max(0, item.dataForkLength)).bigEndianBytes)
            }
            if isAFP3 && bitmap & 0x1000 != 0 {  // Bit 12 (AFP 3.0+): LaunchLimit (2B UInt16 BE)
                entry.append(contentsOf: UInt16(0).bigEndianBytes)
            }
        }

        // Bit 13 (0x2000):
        // - AFP 3.0+: 6-byte UTF8Name slot — 2-byte big-endian offset to the variable-length
        //   UTF8Name payload (4B TextEncodingHint + 2B length + NFD UTF-8 bytes) followed by
        //   4 bytes of zero padding (preserving the 6-byte width of the legacy AFP 2.x ProDOSInfo
        //   field it superseded; Apple Filing Protocol Reference, "File Parameters" / "Directory
        //   Parameters" — kFPUTF8NameBit / UTF8NameOffset; cross-verified against live Mac OS X
        //   10.4.6 Tiger AppleFileServer on FPGetFileDirParms and FPEnumerateExt2).
        // - AFP 2.0–2.3: 6-byte ProDOS Info (Apple IIgs GS/OS, Inside AppleTalk Figure 13-4).
        if bitmap & 0x2000 != 0 {
            if isAFP3 {
                utf8NameOffset = entry.count
                entry.append(contentsOf: UInt16(0).bigEndianBytes)
                entry.append(contentsOf: [0, 0, 0, 0])
            } else {
                entry.append(Self.proDOSInfo6(for: item))
            }
        }

        // Bit 14 (0x4000, AFP 3.0+ files only): ExtRsrcForkLen (8B UInt64 BE)
        if isAFP3 && !item.isDirectory && bitmap & 0x4000 != 0 {
            entry.append(contentsOf: UInt64(max(0, item.resourceForkLength)).bigEndianBytes)
        }

        // Bit 15 (0x8000, AFP 3.0+ files & directories): UnixPrivs (16B: UID, GID, Permissions, UA_Permissions)
        if isAFP3 && bitmap & 0x8000 != 0 {
            entry.append(contentsOf: Self.unixPrivs16(
                isDirectory: item.isDirectory,
                permissions: item.unixMode,
                uid: isGuest ? 0 : userID,
                isReadOnlyVolume: isReadOnlyVolume
            ))
        }

        // Append variable-length names at end and patch offsets relative to start of parameters
        let baseOffset = includePadByte ? 2 : 1

        if let offsetPos = longNameOffset {
            let relativeOffset = UInt16(entry.count - baseOffset)
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            // Long name (Pascal string, up to 31 bytes in configured Mac script encoding;
            // >31-byte host names are CNID-mangled `#<HEX>[.<ext>]` per Netatalk #3574).
            let longNameBytes = AFPLongNameMangler.mangledWireBytes(
                for: item.name,
                nodeID: item.nodeID,
                encoding: config.macEncoding
            )
            entry.append(UInt8(longNameBytes.count))
            entry.append(longNameBytes)
        }

        if let offsetPos = shortNameOffset {
            let relativeOffset = UInt16(entry.count - baseOffset)
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            // Short name (Pascal string, up to 12 bytes - 8.3 format, multi-byte safe)
            let shortNameBytes = config.macEncoding.encodeTruncated(item.name, maxBytes: 12)
            entry.append(UInt8(shortNameBytes.count))
            entry.append(shortNameBytes)
        }

        if let offsetPos = utf8NameOffset {
            let relativeOffset = UInt16(entry.count - baseOffset)
            entry[offsetPos] = UInt8((relativeOffset >> 8) & 0xFF)
            entry[offsetPos + 1] = UInt8(relativeOffset & 0xFF)

            // AFP 3.0+ UTF8Name: TextEncodingHint (4B = 0x08000103) + Length (2B BE) + UTF-8 bytes
            let utf8Bytes = Array(
                AFPPathname.wireUTF8Bytes(
                    for: item.name,
                    normalization: config.unicodeNormalization
                ).prefix(Int(UInt16.max))
            )
            entry.append(contentsOf: Self.utf8TextEncodingHint.bigEndianBytes)
            entry.append(contentsOf: UInt16(utf8Bytes.count).bigEndianBytes)
            entry.append(contentsOf: utf8Bytes)
        }

        logger.trace("buildFileDirEntry: name='\(item.name)' isDir=\(item.isDirectory) bitmap=0x\(bitmap.hex(4)) entry.count=\(entry.count) fullHex=\(entry.hex(separator: " "))")
        return entry
    }
}
