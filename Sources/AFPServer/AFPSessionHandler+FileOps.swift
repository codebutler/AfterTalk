// AFPSessionHandler+FileOps.swift
// AFPServer
//
// Fork I/O, byte-range locking, file/directory creation, deletion,
// rename, move, and copy commands (Inside AppleTalk ch. 13 & AFP 2.1).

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
    // MARK: - Fork Commands

    func handleOpenFork(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 13 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let flags = payload.byte(at: 1) ?? 0
        var reader = AFPRequestReader(payload, at: 2)
        let volumeID: UInt16, requestDirectoryID: UInt32, bitmap: UInt16, accessMode: UInt16, pathname: AFPPathname
        do {
            volumeID = try reader.u16()
            requestDirectoryID = try reader.u32()
            bitmap = try reader.u16()
            accessMode = try reader.u16()
            pathname = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
        } catch {
            return failure(error, default: .paramErr)
        }

        let isResourceFork = (flags & 0x80) != 0

        logger.debug("OpenFork: vol=\(volumeID) dir=\(requestDirectoryID) rsrc=\(isResourceFork) mode=0x\(accessMode.hex(4)) bitmap=0x\(bitmap.hex(4))")

        guard let entry = openVolumeEntry(volumeID) else {
            return .error(AFPResultCode.paramErr.rawValue)
        }
        // Inside AppleTalk Ch. 13 pp. 13-83, 13-117: validate File Bitmap (0 is allowed;
        // bit 13 ProDOSInfo requires AFP 2.0+).
        guard (bitmap & ~protocolVersion.validFileBitmapMask) == 0 else {
            return r(.bitmapErr)
        }
        let wantsRead = (accessMode & Self.readAccess) != 0
        let wantsWrite = (accessMode & Self.writeAccess) != 0
        if wantsWrite && isReadOnly(entry) {
            return r(readOnlyVolumeError)
        }

        var openedRef: UInt16?
        do {
            let (directoryID, path) = try await resolve(entry, requestDirectoryID, pathname)
            guard !path.isEmpty else { return .error(AFPResultCode.objectTypeErr.rawValue) }
            var fileInfo = try await entry.volume.getFileDirParams(directoryID: directoryID, path: path)
            // Inside AppleTalk p. 13-118: ObjectTypeErr, "Input parameters point to a directory."
            guard !fileInfo.isDirectory else { return r(.objectTypeErr) }

            guard let forkRef = allocateForkRef() else { return r(.tooManyFilesOpen) }
            let syncKey = AFPByteRangeLockTable.ForkKey(
                volumeID: entry.volumeID, item: fileInfo, isResourceFork: isResourceFork, encoding: config.macEncoding
            )
            guard shared.byteRangeLocks.open(forkKey: syncKey, sessionID: id, forkRef: forkRef, accessMode: accessMode) else {
                // Inside AppleTalk p. 13-118: with DenyConflict "the server returns 0 for the
                // OForkRefNum and also returns the requested parameters so that the user can
                // determine whether he or she is the one who has the fork open."
                var reply = Data()
                reply.append(contentsOf: bitmap.bigEndianBytes)
                reply.append(contentsOf: UInt16(0).bigEndianBytes)
                reply.append(fileParameters(item: fileInfo, bitmap: bitmap, isReadOnlyVolume: isReadOnly(entry)))
                return AFPServerResponse(errorCode: AFPResultCode.denyConflict.rawValue, payload: reply)
            }
            openedRef = forkRef
            let handle = try await entry.volume.openFork(
                directoryID: directoryID,
                path: path,
                resourceFork: isResourceFork,
                accessMode: accessMode
            )

            // Re-verify the volume is still open and mounted after suspension so a concurrent
            // `invalidateVolume` / live share removal never leaves an orphaned fork handle.
            guard openVolumes.contains(entry.volumeID), shared.volume(id: entry.volumeID) != nil else {
                shared.byteRangeLocks.release(sessionID: id, forkRef: forkRef)
                try? await handle.close()
                return r(.paramErr)
            }

            openForks[forkRef] = OpenFork(
                volumeID: entry.volumeID, volume: entry.volume, handle: handle, isResourceFork: isResourceFork,
                canRead: wantsRead, canWrite: wantsWrite, nodeID: fileInfo.nodeID, directoryID: directoryID, path: path,
                syncKey: syncKey
            )

            // Build response with file parameters in bitmap order via shared fileParameters encoder
            // (handles AFP 1.1/2.x ProDOSInfo and AFP 3.x UTF8Name, ExtDataForkLen, ExtRsrcForkLen, UnixPrivs).
            let liveForkLength = try await handle.getLength()
            if isResourceFork {
                fileInfo.resourceForkLength = liveForkLength
            } else {
                fileInfo.dataForkLength = liveForkLength
            }

            var response = Data()
            response.append(contentsOf: bitmap.bigEndianBytes)
            response.append(contentsOf: forkRef.bigEndianBytes)
            response.append(fileParameters(item: fileInfo, bitmap: bitmap, isReadOnlyVolume: isReadOnly(entry)))

            let responseHex = response.hex(separator: " ")
            logger.trace("OpenFork: assigned ref=\(forkRef) response=\(responseHex)")
            return .success(response)

        } catch {
            logger.error("OpenFork failed: \(error)")
            // A fork opened before the failure is closed again: the client
            // never learnt its reference.
            if let ref = openedRef {
                shared.byteRangeLocks.release(sessionID: id, forkRef: ref)
                if let fork = openForks.removeValue(forKey: ref) {
                    try? await fork.handle.close(reason: .cleanup)
                }
            }
            return failure(error, default: .objectNotFound)
        }
    }

    func handleCloseFork(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let forkRef = payload.readUInt16(at: 2)

        logger.debug("CloseFork: ref=\(forkRef)")

        guard let fork = openForks.removeValue(forKey: forkRef) else {
            return .error(AFPResultCode.paramErr.rawValue)
        }
        // The reference is gone either way; a close the volume refused is
        // the client's error to see (data may not have reached storage).
        // Some volumes store what was written only now.
        defer { if fork.canWrite { shared.noteContentChange(volumeID: fork.volumeID) } }
        do {
            try await close(fork, forkRef, reason: .client)
            return .success()
        } catch {
            logger.error("CloseFork failed: \(error)")
            return failure(error)
        }
    }

    /// The parameters of the file that `fork` belongs to. The name it was opened by may have changed, or
    /// may mean another file by now; its ID stays the same. (A volume that knows files only by name
    /// refuses the ID.)
    private func parameters(of fork: OpenFork) async throws -> ServerFileInfo {
        let byName: Result<ServerFileInfo, any Error>
        do {
            byName = .success(try await fork.volume.getFileDirParams(directoryID: fork.directoryID, path: fork.path))
        } catch {
            byName = .failure(error)
        }
        if case .success(let info) = byName, info.nodeID == fork.nodeID { return info }
        if let info = try? await fork.volume.getFileDirParams(directoryID: fork.nodeID, path: ""),
           !info.isDirectory, info.nodeID == fork.nodeID {
            return info
        }
        return try byName.get()
    }

    func handleGetForkParms(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 6 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let forkRef = payload.readUInt16(at: 2)
        let bitmap = payload.readUInt16(at: 4)

        logger.debug("GetForkParms: ref=\(forkRef) bitmap=0x\(bitmap.hex(4))")

        guard let (fork, entry) = await openForkEntry(forkRef) else {
            logger.error("GetForkParms: unknown or invalidated fork ref \(forkRef)")
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Inside AppleTalk Ch. 13 p. 13-89:
        // - In AFP 1.1, the fork MUST be open for read, else return kFPAccessDenied (-5000).
        // - In AFP 2.0+, read access is NOT required.
        if isAFP11 && !fork.canRead {
            return r(.accessDenied)
        }

        // Null bitmap or requesting the other fork's length (32-bit or 64-bit) or unsupported bits -> kFPBitmapErr (-5004).
        let otherForkBits: UInt16 = fork.isResourceFork ? (0x0200 | 0x0800) : (0x0400 | 0x4000)
        if bitmap == 0 || (bitmap & otherForkBits) != 0 {
            return .error(AFPResultCode.bitmapErr.rawValue)
        }
        guard bitmap & ~protocolVersion.validFileBitmapMask == 0 else {
            return .error(AFPResultCode.bitmapErr.rawValue)
        }
        let item0: ServerFileInfo, forkLength: Int64
        do {
            item0 = try await parameters(of: fork)
            forkLength = try await fork.handle.getLength()
        } catch {
            return failure(error)
        }
        var item = item0
        if fork.isResourceFork { item.resourceForkLength = forkLength } else { item.dataForkLength = forkLength }
        var response = Data(bitmap.bigEndianBytes)
        response.append(fileParameters(item: item, bitmap: bitmap, isReadOnlyVolume: isReadOnly(entry)))

        let responseHex = response.hex(separator: " ")
        logger.trace("GetForkParms response: \(responseHex)")
        return .success(response)
    }

    func handleSetForkParms(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 10 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let forkRef = payload.readUInt16(at: 2)
        let bitmap = payload.readUInt16(at: 4)

        guard let (fork, entry) = await openForkEntry(forkRef) else {
            logger.error("SetForkParms: unknown or invalidated fork ref \(forkRef)")
            return .error(AFPResultCode.paramErr.rawValue)
        }
        // Live read-only enforcement (*Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-141:
        // FPSetForkParms returns kFPAccessDenied -5000 on AFP 1.1, kFPVolLocked -5031 on AFP 2.0+).
        if isReadOnly(entry) {
            return r(readOnlyVolumeError)
        }
        guard fork.canWrite else {
            return .error(AFPResultCode.accessDenied.rawValue)
        }

        // Validate bitmap and parse 32-bit or 64-bit fork length (*Inside AppleTalk* p. 13-141;
        // *Apple Filing Protocol Reference* `FPSetForkParms`):
        // - Classic (32-bit): ONLY 0x0200 (DataForkLen) on data fork, ONLY 0x0400 (RsrcForkLen) on resource fork.
        //   32-bit ForkLen is a signed Int32 (>= 0); values >= 2^31 return kFPParamErr (-5019).
        // - AFP 3.0+ (64-bit): ONLY 0x0800 (ExtDataForkLen) on data fork, ONLY 0x4000 (ExtRsrcForkLen) on resource fork.
        let forkLength: Int64
        if bitmap == 0x0800 || bitmap == 0x4000 {
            guard isAFP3 else {
                return .error(AFPResultCode.bitmapErr.rawValue)
            }
            let expectedExtBit: UInt16 = fork.isResourceFork ? 0x4000 : 0x0800
            guard bitmap == expectedExtBit else {
                return .error(AFPResultCode.bitmapErr.rawValue)
            }
            var reader = AFPRequestReader(payload, at: 6)
            guard let extLength = try? reader.i64(), extLength >= 0 else {
                return .error(AFPResultCode.paramErr.rawValue)
            }
            forkLength = extLength
        } else {
            let expectedBit: UInt16 = fork.isResourceFork ? 0x0400 : 0x0200
            guard bitmap == expectedBit else {
                logger.error("SetForkParms: invalid bitmap 0x\(bitmap.hex(4)) for \(fork.isResourceFork ? "resource" : "data") fork")
                return .error(AFPResultCode.bitmapErr.rawValue)
            }
            let signedLen = payload.readInt32(at: 6)
            guard signedLen >= 0 else {
                return .error(AFPResultCode.paramErr.rawValue)
            }
            forkLength = Int64(signedLen)
        }

        logger.debug("SetForkParms: ref=\(forkRef) bitmap=0x\(bitmap.hex(4)) length=\(forkLength)")

        do {
            // Inside AppleTalk p. 13-141: if another open fork holds a byte-range lock overlapping
            // the truncated/affected range (or any range past the new EOF), return kFPLockErr (-5013).
            let currentLength = try await fork.handle.getLength()
            if forkLength < currentLength {
                let forkKey = fork.syncKey
                if shared.byteRangeLocks.hasConflictingLock(
                    forkKey: forkKey,
                    sessionID: id,
                    forkRef: forkRef,
                    start: forkLength,
                    length: currentLength - forkLength
                ) {
                    return r(.lockErr)
                }
            }
            try await fork.handle.setLength(forkLength)
            shared.noteContentChange(volumeID: fork.volumeID)
            logger.debug("SetForkParms: successfully set fork length to \(forkLength)")
            return .success()
        } catch {
            logger.error("SetForkParms failed: \(error)")
            return failure(error)
        }
    }

    func handleRead(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 12 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // FPRead wire layout (Inside AppleTalk, 2nd Ed., Ch. 13, pp. 13-123–13-124):
        //   offset 0: command (27), offset 1: pad (0),
        //   offset 2..3: OForkRefNum (UInt16 BE),
        //   offset 4..7: Offset (Int32 BE), offset 8..11: ReqCount (Int32 BE),
        //   offset 12: NewlineMask (UInt8, optional in legacy 12B test packets),
        //   offset 13: NewlineChar (UInt8).
        // Decode directly via slice-safe, alignment-independent big-endian reads
        // (avoids `UnsafeRawPointer.load(as:)` misalignment traps on 4-byte inline Data).
        let forkRef = payload.readUInt16(at: 2)
        let offset = Int64(payload.readInt32(at: 4))
        let reqCount = payload.readInt32(at: 8)
        let newlineMask = payload.count >= 14 ? (payload.byte(at: 12) ?? 0) : 0
        let newlineChar = payload.count >= 14 ? (payload.byte(at: 13) ?? 0) : 0

        // Inside AppleTalk, 2nd Ed., Ch. 13 p. 13-124 (`FPRead`): negative `Offset` or
        // negative `ReqCount` are illegal and MUST return `kFPParamErr (-5019)` (passing a
        // negative `offset` to `UInt64(offset)` traps; negative `reqCount` bypasses `min`).
        guard offset >= 0, reqCount >= 0 else {
            return r(.paramErr)
        }

        // Inside AppleTalk Ch. 13 p. 13-124: in AFP 1.1, the only legal values of NewlineMask
        // are $00 and $FF; any other value must return kFPParamErr (-5019).
        if isAFP11 && newlineMask != 0x00 && newlineMask != 0xFF {
            return r(.paramErr)
        }

        // A reply over ASP is one ATP transaction of 4,624 bytes; over DSI it can be as large as
        // the 128 KiB quantum the server offers in DSIOpenSession. The limit has to be the
        // transport's own: AppleShare 3.7.4 on Mac OS 8.1 asks for 128 KiB at a time over TCP
        // and does not notice a shorter answer without kFPEOFErr, so the rest of each block
        // on the Mac's disk was left as it was.
        let maxReadSize = Int32(session.maxReplyQuantum)
        let actualCount = min(reqCount, maxReadSize)

        logger.debug("Read: ref=\(forkRef) offset=\(offset) count=\(reqCount) (limited to \(actualCount)) nlMask=0x\(newlineMask.hex(2))")

        guard let (fork, _) = await openForkEntry(forkRef) else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Inside AppleTalk p. 13-123: "Fork was not opened for read access." Without this, an
        // open asking for no access would read past another user's deny-read.
        guard fork.canRead else { return r(.accessDenied) }

        do {
            // Inside AppleTalk p. 13-124: a read ends at the first byte locked by another open
            // fork, returning what precedes it with kFPLockErr (-5013).
            let lockedAt = shared.byteRangeLocks.firstConflict(
                forkKey: fork.syncKey, sessionID: id, forkRef: forkRef, start: offset, length: Int64(actualCount)
            )
            if lockedAt == offset { return r(.lockErr) }
            let readCount = lockedAt.map { Int32($0 - offset) } ?? actualCount
            var data = try await fork.handle.read(offset: offset, length: readCount)

            if data.isEmpty && reqCount > 0 {
                // Read at/past EOF with nothing to return
                return .error(AFPResultCode.eofErr.rawValue)
            }

            // Inside AppleTalk Ch. 13 p. 13-123: when NewlineMask != 0, stop reading
            // immediately after the first byte matching `(byte & NewlineMask) == NewlineChar`
            // and return kFPNoErr (0) even if fewer than ReqCount bytes were read.
            if newlineMask != 0 {
                let target = newlineChar & newlineMask
                if let matchIdx = data.firstIndex(where: { ($0 & newlineMask) == target }) {
                    let endIdx = data.index(after: matchIdx)
                    data = Data(data[data.startIndex..<endIdx])
                    return .success(data)
                }
            }

            // Check if we hit EOF during this read (read less than requested)
            let forkLength = try await fork.handle.getLength()
            let newOffset = offset + Int64(data.count)
            if data.count < Int(readCount) && newOffset >= forkLength {
                logger.debug("Read hit EOF: returned \(data.count) bytes, fork length=\(forkLength)")
                return AFPServerResponse(errorCode: AFPResultCode.eofErr.rawValue, payload: data)
            }
            if lockedAt != nil {
                return AFPServerResponse(errorCode: AFPResultCode.lockErr.rawValue, payload: data)
            }

            return .success(data)

        } catch {
            logger.error("Read failed: \(error)")
            return failure(error)
        }
    }

    func handleWrite(_ payload: Data, writeData: Data?) async -> AFPServerResponse {
        guard isLoggedIn else {
            return .error(AFPResultCode.userNotAuth.rawValue)
        }

        guard payload.count >= 12 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // FPWrite wire layout (Inside AppleTalk, 2nd Ed., Ch. 13, pp. 13-147–13-148):
        //   offset 0: command (33), offset 1: StartEndFlag (bit 7 = end-relative),
        //   offset 2..3: OForkRefNum (UInt16 BE), offset 4..7: Offset (Int32 BE),
        //   offset 8..11: ReqCount (Int32 BE).
        let flag = payload.byte(at: 1) ?? 0
        let forkRef = payload.readUInt16(at: 2)
        let offset = Int64(payload.readInt32(at: 4))
        let reqCount = payload.readInt32(at: 8)
        guard reqCount >= 0 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        logger.debug("Write: ref=\(forkRef) offset=\(offset) reqCount=\(reqCount) dataLen=\(writeData?.count ?? 0)")

        guard let (fork, entry) = await openForkEntry(forkRef) else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Live read-only enforcement: if the volume was toggled to read-only while this fork
        // was already open for writing, reject writes (kFPAccessDenied on AFP 1.1, kFPVolLocked on AFP 2.0+).
        if isReadOnly(entry) {
            return r(readOnlyVolumeError)
        }

        // A fork opened without write access (or on a read-only volume)
        // never reaches its volume's write path.
        guard fork.canWrite else {
            return .error(AFPResultCode.accessDenied.rawValue)
        }

        do {
            let actualOffset: Int64
            if (flag & 0x80) != 0 {
                let eof = try await fork.handle.getLength()
                let (sum, overflow) = eof.addingReportingOverflow(offset)
                guard !overflow, sum >= 0 else {
                    return .error(AFPResultCode.paramErr.rawValue)
                }
                actualOffset = sum
            } else {
                guard offset >= 0 else {
                    return .error(AFPResultCode.paramErr.rawValue)
                }
                actualOffset = offset
            }

            // Inside AppleTalk p. 13-148: a 0-byte write (ReqCount == 0) is legal and returns
            // LastWritten == actualOffset without altering EOF (verified by Netatalk FPGetForkParms:test305).
            if reqCount == 0 {
                return .success(Data(Int32(clamping: actualOffset).bigEndianBytes))
            }

            guard let data = writeData, !data.isEmpty else {
                return .error(AFPResultCode.paramErr.rawValue)
            }
            let writeSlice = data.count > Int(reqCount) ? Data(data.prefix(Int(reqCount))) : data
            // Inside AppleTalk p. 13-145: if part of the range is locked by another open fork,
            // kFPLockErr (-5013) and nothing is written.
            guard !shared.byteRangeLocks.hasConflictingLock(
                forkKey: fork.syncKey, sessionID: id, forkRef: forkRef,
                start: actualOffset, length: Int64(writeSlice.count)
            ) else { return r(.lockErr) }
            let written = try await fork.handle.write(offset: actualOffset, data: writeSlice)
            shared.noteContentChange(volumeID: fork.volumeID)

            // Response: last written offset (4 bytes)
            var response = Data()
            response.append(contentsOf: Int32(clamping: written).bigEndianBytes)

            return .success(response)

        } catch {
            logger.error("Write failed: \(error)")
            return failure(error)
        }
    }

    /// FPFlushFork (Inside AppleTalk 13-78): flush data buffered by FPWrite.
    func handleFlushFork(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 4 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }
        let forkRef = payload.readUInt16(at: 2)
        logger.debug("FlushFork: ref=\(forkRef)")
        guard let (fork, _) = await openForkEntry(forkRef) else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        do {
            try await fork.handle.flush()
            return .success()
        } catch {
            logger.error("FlushFork failed: \(error)")
            return failure(error)
        }
    }

    /// Handles `FPByteRangeLock` (`0x01`; *Inside AppleTalk, 2nd Ed.*, Ch. 13, pp. 13-55 to 13-57).
    ///
    /// Wire request (12 bytes, big-endian):
    /// - Byte 0: `0x01` (`FPByteRangeLock`)
    /// - Byte 1: `Flags` — bit 7 (`0x80`) `Start/EndFlag` (`0` = from start, `1` = relative to EOF;
    ///   must be `0` when unlocking); bit 0 (`0x01`) `UnlockFlag` (`0` = lock, `1` = unlock).
    /// - Bytes 2..3: `OForkRefNum` (`UInt16`)
    /// - Bytes 4..7: `Offset` (`Int32`, may be negative when `Start/EndFlag == 1`)
    /// - Bytes 8..11: `Length` (`UInt32`; `0xFFFFFFFF` locks from resolved `Offset` through `0x7FFFFFFF`)
    ///
    /// Wire reply:
    /// - Lock success (`UnlockFlag == 0`): 4-byte big-endian `RangeStart` (`Int32`).
    /// - Unlock success (`UnlockFlag == 1`): 0-byte payload (`FPError == 0`).
    func handleByteRangeLock(_ payload: Data) async -> AFPServerResponse {
        guard payload.count >= 12 else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let flags = payload.byte(at: 1) ?? 0
        let startEndFromEOF = (flags & 0x80) != 0
        let isUnlock = (flags & 0x01) != 0
        let forkRef = payload.readUInt16(at: 2)
        let offset = payload.readInt32(at: 4)
        let rawLength = payload.readUInt32(at: 8)

        guard let (fork, _) = await openForkEntry(forkRef) else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Inside AppleTalk 2nd Ed., p. 13-56: Start/EndFlag must be 0 when unlocking.
        if isUnlock && startEndFromEOF {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        let baseOffset: Int64
        if startEndFromEOF {
            guard let eof = try? await fork.handle.getLength() else {
                return .error(AFPResultCode.miscErr.rawValue)
            }
            baseOffset = eof
        } else {
            baseOffset = 0
        }

        let resolvedStart = baseOffset + Int64(offset)
        let maxAFPOffset: Int64 = 0x7FFF_FFFF
        guard resolvedStart >= 0, resolvedStart <= maxAFPOffset else {
            return .error(AFPResultCode.paramErr.rawValue)
        }

        // Length 0xFFFFFFFF (-1) locks from resolvedStart through 0x7FFFFFFF (p. 13-55).
        // Other negative signed 32-bit lengths or 0-byte locks are invalid parameters.
        let resolvedLength: Int64
        if rawLength == 0xFFFF_FFFF {
            resolvedLength = (maxAFPOffset - resolvedStart) + 1
        } else {
            let signedLen = Int32(bitPattern: rawLength)
            guard signedLen > 0 else {
                return .error(AFPResultCode.paramErr.rawValue)
            }
            resolvedLength = Int64(signedLen)
        }

        let forkKey = fork.syncKey

        if isUnlock {
            // Whoever locks the range next must read what was written under this lock.
            do { try await fork.handle.writePending() } catch { return failure(error) }
            let rc = shared.byteRangeLocks.unlock(
                forkKey: forkKey,
                sessionID: id,
                forkRef: forkRef,
                start: resolvedStart,
                length: resolvedLength
            )
            return rc == .noError ? .success() : .error(rc.rawValue)
        } else {
            let rc = shared.byteRangeLocks.acquire(
                forkKey: forkKey,
                sessionID: id,
                forkRef: forkRef,
                start: resolvedStart,
                length: resolvedLength
            )
            guard rc == .noError else {
                return .error(rc.rawValue)
            }
            // Reply payload: 4-byte big-endian signed RangeStart (p. 13-57).
            let rangeStart = UInt32(bitPattern: Int32(resolvedStart))
            return .success(Data(rangeStart.bigEndianBytes))
        }
    }

    /// Handle `FPReadExt` (`0x3C` / `60`; *Apple Filing Protocol Reference*, AFP 3.0+).
    ///
    /// Wire request (20 bytes, big-endian):
    /// - Byte 0: `0x3C`, Byte 1: `0x00` (Pad)
    /// - Bytes 2..3: `OForkRefNum` (`UInt16`)
    /// - Bytes 4..11: `Offset` (`Int64`, >= 0)
    /// - Bytes 12..19: `ReqCount` (`Int64`, >= 0)
    ///
    /// Wire reply: raw data bytes (up to DSI quantum); returns `kFPEOFErr (-5009)` with any partial
    /// bytes when the read reaches or starts past EOF.
    func handleReadExt(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else { return r(.userNotAuth) }
        guard isAFP3 else { return r(.callNotSupported) }
        guard payload.count >= 20 else { return r(.paramErr) }

        var reader = AFPRequestReader(payload, at: 2)
        let forkRef: UInt16, offset: Int64, reqCount: Int64
        do {
            forkRef = try reader.u16()
            offset = try reader.i64()
            reqCount = try reader.i64()
        } catch {
            return r(.paramErr)
        }
        guard offset >= 0, reqCount >= 0 else { return r(.paramErr) }

        guard let (fork, _) = await openForkEntry(forkRef) else {
            return r(.paramErr)
        }
        guard fork.canRead else { return r(.accessDenied) }
        if reqCount == 0 {
            return .success(Data())
        }

        // No fork goes past the largest signed 64-bit offset.
        let maxRead = min(Int64(max(session.maxReplyQuantum, 131_072)), Int64.max - offset)
        guard maxRead > 0 else { return r(.eofErr) }
        let actualCount = Int32(min(reqCount, maxRead))

        do {
            // Inside AppleTalk p. 13-124: a read ends at the first byte locked by another open
            // fork, returning what precedes it with kFPLockErr (-5013).
            let lockedAt = shared.byteRangeLocks.firstConflict(
                forkKey: fork.syncKey, sessionID: id, forkRef: forkRef, start: offset, length: Int64(actualCount)
            )
            if lockedAt == offset { return r(.lockErr) }
            let readCount = lockedAt.map { Int32($0 - offset) } ?? actualCount
            let data = try await fork.handle.read(offset: offset, length: readCount)
            if data.isEmpty {
                return r(.eofErr)
            }
            let forkLength = try await fork.handle.getLength()
            let newOffset = offset + Int64(data.count)
            if data.count < Int(readCount) && newOffset >= forkLength {
                return AFPServerResponse(errorCode: AFPResultCode.eofErr.rawValue, payload: data)
            }
            if lockedAt != nil {
                return AFPServerResponse(errorCode: AFPResultCode.lockErr.rawValue, payload: data)
            }
            return .success(data)
        } catch {
            logger.error("ReadExt failed: \(error)")
            return failure(error)
        }
    }

    /// Handle `FPWriteExt` (`0x3D` / `61`; *Apple Filing Protocol Reference*, AFP 3.0+).
    ///
    /// Wire request (20-byte AFP header + DSI inline write body):
    /// - Byte 0: `0x3D`, Byte 1: `Flags` (bit 7 `0x80` = `StartEndFlag`, offset relative to EOF)
    /// - Bytes 2..3: `OForkRefNum` (`UInt16`)
    /// - Bytes 4..11: `Offset` (`Int64`)
    /// - Bytes 12..19: `ReqCount` (`Int64`, >= 0)
    ///
    /// Wire reply (`kFPNoErr`): 8-byte big-endian `LastWritten` (`Int64`).
    func handleWriteExt(_ payload: Data, writeData: Data?) async -> AFPServerResponse {
        guard isLoggedIn else { return r(.userNotAuth) }
        guard isAFP3 else { return r(.callNotSupported) }
        guard payload.count >= 20 else { return r(.paramErr) }

        let flag = payload.byte(at: 1) ?? 0
        var reader = AFPRequestReader(payload, at: 2)
        let forkRef: UInt16, offset: Int64, reqCount: Int64
        do {
            forkRef = try reader.u16()
            offset = try reader.i64()
            reqCount = try reader.i64()
        } catch {
            return r(.paramErr)
        }
        guard reqCount >= 0 else { return r(.paramErr) }

        guard let (fork, entry) = await openForkEntry(forkRef) else {
            return r(.paramErr)
        }
        if isReadOnly(entry) { return r(readOnlyVolumeError) }
        guard fork.canWrite else { return r(.accessDenied) }

        do {
            let actualOffset: Int64
            if (flag & 0x80) != 0 {
                let eof = try await fork.handle.getLength()
                let (sum, overflow) = eof.addingReportingOverflow(offset)
                guard !overflow, sum >= 0 else { return r(.paramErr) }
                actualOffset = sum
            } else {
                guard offset >= 0 else { return r(.paramErr) }
                actualOffset = offset
            }

            if reqCount == 0 {
                return .success(Data(actualOffset.bigEndianBytes))
            }

            guard let rawData = writeData, !rawData.isEmpty else {
                return r(.paramErr)
            }
            let writeSlice = Int64(rawData.count) > reqCount
                ? Data(rawData.prefix(Int(reqCount)))
                : rawData
            guard !actualOffset.addingReportingOverflow(Int64(writeSlice.count)).overflow else {
                return r(.paramErr)
            }
            // Inside AppleTalk p. 13-145: if part of the range is locked by another open fork,
            // kFPLockErr (-5013) and nothing is written.
            guard !shared.byteRangeLocks.hasConflictingLock(
                forkKey: fork.syncKey, sessionID: id, forkRef: forkRef,
                start: actualOffset, length: Int64(writeSlice.count)
            ) else { return r(.lockErr) }
            let written = try await fork.handle.write(offset: actualOffset, data: writeSlice)
            shared.noteContentChange(volumeID: fork.volumeID)
            return .success(Data(written.bigEndianBytes))
        } catch {
            logger.error("WriteExt failed: \(error)")
            return failure(error)
        }
    }

    /// `FPSyncFork` (`0x4F` / `79`; *Apple Filing Protocol Reference*, AFP 3.2+):
    /// durably commit buffered writes and metadata for an open fork to stable storage
    /// (`cmd(1) | pad(1) | forkRef(2)`).
    ///
    /// Required by Mac OS X 10.5–10.7 Time Machine (`fcntl(F_FULLFSYNC)` on macOS,
    /// `fsync()` on Linux) to guarantee sparsebundle band durability.
    func handleSyncFork(_ payload: Data) async -> AFPServerResponse {
        guard isAFP3 else { return r(.callNotSupported) }
        guard payload.count >= 4 else { return r(.paramErr) }
        let forkRef = payload.readUInt16(at: 2)
        logger.debug("SyncFork: ref=\(forkRef)")
        guard let (fork, _) = await openForkEntry(forkRef) else {
            return r(.paramErr)
        }
        do {
            try await fork.handle.sync()
            return .success()
        } catch {
            logger.error("SyncFork failed: \(error)")
            return failure(error)
        }
    }

    /// Handle `FPByteRangeLockExt` (`0x3B` / `59`; *Apple Filing Protocol Reference*, AFP 3.0+).
    ///
    /// Wire request (20 bytes, big-endian):
    /// - Byte 0: `0x3B`, Byte 1: `Flags` (bit 7 `0x80` = `StartEndFlag`, bit 0 `0x01` = `UnlockFlag`)
    /// - Bytes 2..3: `OForkRefNum` (`UInt16`)
    /// - Bytes 4..11: `Offset` (`Int64`, may be negative when `StartEndFlag == 1`)
    /// - Bytes 12..19: `Length` (`Int64`; `-1` / `0xFFFFFFFFFFFFFFFF` locks from `RangeStart` through `Int64.max`)
    ///
    /// Wire reply:
    /// - Lock (`UnlockFlag == 0`): 8-byte big-endian `RangeStart` (`Int64`).
    /// - Unlock (`UnlockFlag == 1`): 0-byte payload (`FPError == 0`).
    func handleByteRangeLockExt(_ payload: Data) async -> AFPServerResponse {
        guard isLoggedIn else { return r(.userNotAuth) }
        guard isAFP3 else { return r(.callNotSupported) }
        guard payload.count >= 20 else { return r(.paramErr) }

        let flags = payload.byte(at: 1) ?? 0
        let startEndFromEOF = (flags & 0x80) != 0
        let isUnlock = (flags & 0x01) != 0

        var reader = AFPRequestReader(payload, at: 2)
        let forkRef: UInt16, offset: Int64, rawLength: UInt64
        do {
            forkRef = try reader.u16()
            offset = try reader.i64()
            rawLength = try reader.u64()
        } catch {
            return r(.paramErr)
        }

        guard let (fork, _) = await openForkEntry(forkRef) else {
            return r(.paramErr)
        }
        if isUnlock && startEndFromEOF {
            return r(.paramErr)
        }

        let baseOffset: Int64
        if startEndFromEOF {
            guard let eof = try? await fork.handle.getLength() else {
                return r(.miscErr)
            }
            baseOffset = eof
        } else {
            baseOffset = 0
        }

        let (resolvedStart, startOverflow) = baseOffset.addingReportingOverflow(offset)
        guard !startOverflow, resolvedStart >= 0 else {
            return r(.paramErr)
        }

        let resolvedLength: Int64
        if rawLength == UInt64.max {
            // Length == -1 locks from resolvedStart through Int64.max without Int64 overflow.
            resolvedLength = resolvedStart == 0 ? Int64.max : (Int64.max - resolvedStart) + 1
        } else {
            let signedLen = Int64(bitPattern: rawLength)
            guard signedLen > 0 else { return r(.paramErr) }
            resolvedLength = signedLen
        }

        let forkKey = fork.syncKey

        if isUnlock {
            // Whoever locks the range next must read what was written under this lock.
            do { try await fork.handle.writePending() } catch { return failure(error) }
            let rc = shared.byteRangeLocks.unlock(
                forkKey: forkKey,
                sessionID: id,
                forkRef: forkRef,
                start: resolvedStart,
                length: resolvedLength
            )
            return rc == .noError ? .success() : r(rc)
        } else {
            let rc = shared.byteRangeLocks.acquire(
                forkKey: forkKey,
                sessionID: id,
                forkRef: forkRef,
                start: resolvedStart,
                length: resolvedLength
            )
            guard rc == .noError else { return r(rc) }
            return .success(Data(resolvedStart.bigEndianBytes))
        }
    }

    // MARK: - File Management Commands

    /// Handles `FPCreateFile` (`0x07`; *Inside AppleTalk, 2nd Ed.*, Ch. 13, pp. 13-69–13-70).
    ///
    /// Wire request:
    /// - Byte 0: `0x07` (`FPCreateFile`)
    /// - Byte 1: `CreateFlag` — bit 7 (`0x80`): `0` = soft create (`kFPObjectExists -5017` if file
    ///   exists), `1` = hard create (if file exists and is not open, delete and recreate with
    ///   reinitialized zero-length forks, zeroed FinderInfo/attributes, and `$80000000` backup date;
    ///   returns `kFPFileBusy -5010` if open, or `kFPObjectTypeErr -5025` if a directory exists).
    /// - Bytes 2..3: `VolumeID`, Bytes 4..7: `DirectoryID`, followed by `PathType` + `Pathname`.
    func handleCreateFile(_ payload: Data) async -> AFPServerResponse {
        do {
            let isHardCreate = ((payload.byte(at: 1) ?? 0) & 0x80) != 0
            let (entry, directory, name, _) = try await target(payload)
            guard !name.isEmpty else { return .error(AFPResultCode.objectExists.rawValue) }
            guard !isReadOnly(entry) else { return r(readOnlyVolumeError) }
            logger.debug("CreateFile: vol=\(entry.volumeID) dir=\(directory) hard=\(isHardCreate)")

            // Inside AppleTalk, 2nd Ed., Ch. 13, FPCreateFile, pp. 13-69–13-70:
            // - Hard create (CreateFlag bit 7 = 0x80): if a directory exists -> kFPObjectTypeErr (-5025);
            //   if an open file exists -> kFPFileBusy (-5010); if a closed file exists -> delete & recreate.
            // - Soft create (CreateFlag bit 7 = 0x00): call volume.createFile directly (avoiding extra
            //   stat round-trips on host/embedder volumes), remapping ObjectExists to ObjectTypeErr
            //   only when a directory already exists by that name.
            if isHardCreate {
                if let existing = try? await entry.volume.getFileDirParams(directoryID: directory, path: name) {
                    if existing.isDirectory {
                        return r(.objectTypeErr)
                    }
                    // Reject hard create with kFPFileBusy (-5010) if any session has the target
                    // file open (Inside AppleTalk p. 13-69).
                    if shared.byteRangeLocks.isOpen(volumeID: entry.volumeID, item: existing, encoding: config.macEncoding) {
                        return r(.fileBusy)
                    }
                    // Delete existing file (clearing both forks, FinderInfo, attributes, and
                    // enforcing DeleteInhibit) before recreating a fresh empty file.
                    try await entry.volume.delete(directoryID: directory, path: name)
                }
                try await entry.volume.createFile(directoryID: directory, name: name)
            } else {
                do {
                    try await entry.volume.createFile(directoryID: directory, name: name)
                } catch let err as AFPVolumeError where err.resultCode == AFPResultCode.objectExists.rawValue {
                    if (try? await entry.volume.getFileDirParams(directoryID: directory, path: name))?.isDirectory == true {
                        return r(.objectTypeErr)
                    }
                    return r(.objectExists)
                }
            }

            shared.noteCatalogMutation(volumeID: entry.volumeID)
            return .success()
        } catch {
            logger.error("CreateFile failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    func handleCreateDir(_ payload: Data) async -> AFPServerResponse {
        do {
            let (entry, directory, name, _) = try await target(payload)
            guard !name.isEmpty else { return .error(AFPResultCode.objectExists.rawValue) }
            guard !isReadOnly(entry) else { return r(readOnlyVolumeError) }
            logger.debug("CreateDir: vol=\(entry.volumeID) dir=\(directory)")
            let newDirID = try await entry.volume.createDirectory(directoryID: directory, name: name)
            shared.noteCatalogMutation(volumeID: entry.volumeID)
            return .success(Data(newDirID.bigEndianBytes))
        } catch {
            logger.error("CreateDir failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    func handleDelete(_ payload: Data) async -> AFPServerResponse {
        do {
            let (entry, directory, name, _) = try await target(payload)
            // The volume root cannot be deleted.
            guard !(name.isEmpty && directory == 2) else { return .error(AFPResultCode.accessDenied.rawValue) }
            guard !isReadOnly(entry) else { return r(readOnlyVolumeError) }
            logger.debug("Delete: vol=\(entry.volumeID) dir=\(directory)")
            // Inside AppleTalk p. 13-71: a file to be deleted "must not be currently open by any
            // user or a FileBusy result code is returned."
            let item = try await entry.volume.getFileDirParams(directoryID: directory, path: name)
            guard item.isDirectory
                || !shared.byteRangeLocks.isOpen(volumeID: entry.volumeID, item: item, encoding: config.macEncoding)
            else { return r(.fileBusy) }
            try await entry.volume.delete(directoryID: directory, path: name)
            shared.noteCatalogMutation(volumeID: entry.volumeID)
            return .success()
        } catch {
            logger.error("Delete failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    func handleRename(_ payload: Data) async -> AFPServerResponse {
        do {
            var (entry, directory, name, reader) = try await target(payload)
            guard let newName = try reader.newName(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            ) else { return .error(AFPResultCode.paramErr.rawValue) }
            if name.isEmpty {
                // Renaming a directory named by its ID: its parent holds it.
                guard directory != 2 else { return .error(AFPResultCode.cantRename.rawValue) }
                let info = try await entry.volume.getFileDirParams(directoryID: directory, path: "")
                directory = info.parentDirectoryID
                name = info.name
            }
            guard !isReadOnly(entry) else { return r(readOnlyVolumeError) }
            logger.debug("Rename: vol=\(entry.volumeID) dir=\(directory)")
            try await entry.volume.rename(directoryID: directory, oldPath: name, newName: newName)
            shared.noteCatalogMutation(volumeID: entry.volumeID)
            return .success()
        } catch {
            logger.error("Rename failed: \(error)")
            return failure(error, default: .miscErr)
        }
    }

    /// FPMoveAndRename: volume, source directory, destination directory,
    /// source path, destination path (the new parent), new name (empty:
    /// keep the name).
    func handleMoveAndRename(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let volumeID = try reader.u16()
            let sourceDir = try reader.u32()
            let destinationDir = try reader.u32()
            let sourcePath = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            let destinationPath = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            let newName = try reader.newName(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            if sourcePath.ascendsPastRoot(from: sourceDir) || destinationPath.ascendsPastRoot(from: destinationDir) { return r(.paramErr) }
            guard let entry = openVolumeEntry(volumeID) else { return r(.paramErr) }
            if isReadOnly(entry) { return r(readOnlyVolumeError) }
            let (sourceParent, sourceName) = try await resolve(entry, sourceDir, sourcePath)
            guard !sourceName.isEmpty || sourceParent != 2 else { return r(.cantMove) }  // the root
            let destination = try await lookUp(entry, destinationDir, destinationPath)
            guard destination.isDirectory else { return r(.objectTypeErr) }
            try await entry.volume.move(directoryID: sourceParent, path: sourceName, to: destination.nodeID, newName: newName)
            shared.noteCatalogMutation(volumeID: entry.volumeID)
            return .success()
        } catch {
            return failure(error)
        }
    }

    /// FPCopyFile: copies a file's data and resource forks, Finder info and
    /// dates, within one volume or between two this session has open (the
    /// destination writable by this session), through the volumes'
    /// ordinary calls, if the destination reports room for it.
    func handleCopyFile(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let sourceVolumeID = try reader.u16()
            let sourceDir = try reader.u32()
            let destinationVolumeID = try reader.u16()
            let destinationDir = try reader.u32()
            let sourcePath = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            let destinationPath = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            let newName = try reader.newName(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            if sourcePath.ascendsPastRoot(from: sourceDir) || destinationPath.ascendsPastRoot(from: destinationDir) { return r(.paramErr) }
            guard let source = openVolumeEntry(sourceVolumeID), let destination = openVolumeEntry(destinationVolumeID) else {
                return r(.paramErr)
            }
            if isReadOnly(destination) { return r(readOnlyVolumeError) }
            let file = try await lookUp(source, sourceDir, sourcePath)
            guard !file.isDirectory else { return r(.objectTypeErr) }
            // CopyProtect (bit 10) files may not be copied.
            if file.attributes & 0x0400 != 0 { return r(.accessDenied) }
            let parent = try await lookUp(destination, destinationDir, destinationPath)
            guard parent.isDirectory else { return r(.objectTypeErr) }
            let needed = UInt64(max(0, file.dataForkLength)) + UInt64(max(0, file.resourceForkLength))
            guard try await destination.volume.getVolumeInfo().freeBytes >= needed else { return r(.diskFull) }
            let name = newName ?? file.name
            // Inside AppleTalk p. 13-64: "The server tries to open the source file for Read,
            // DenyWrite access. If this fails, the server returns a DenyConflict result code."
            // Both forks are held that way until the copy is done.
            var held: [UInt16] = []
            defer { for ref in held { shared.byteRangeLocks.release(sessionID: id, forkRef: ref) } }
            guard let ref = allocateForkRef() else { return r(.tooManyFilesOpen) }
            for resource in [false, true] {
                let key = AFPByteRangeLockTable.ForkKey(
                    volumeID: source.volumeID, item: file, isResourceFork: resource, encoding: config.macEncoding
                )
                guard shared.byteRangeLocks.open(
                    forkKey: key, sessionID: id, forkRef: ref, accessMode: Self.readAccess | Self.denyWrite
                ) else { return r(.denyConflict) }
                held = [ref]
            }
            try await destination.volume.createFile(directoryID: parent.nodeID, name: name)
            do {
                try await copyContents(of: file, from: source.volume, to: destination.volume, parent: parent.nodeID, name: name)
            } catch {
                // Not half a copy under the full copy's name.
                try? await destination.volume.delete(directoryID: parent.nodeID, path: name)
                throw error
            }
            shared.noteCatalogMutation(volumeID: destination.volumeID)
            return .success()
        } catch {
            return failure(error)
        }
    }

    /// Both forks, then the Finder info, attributes and dates (dates last: writing changes them).
    private func copyContents(
        of file: ServerFileInfo, from source: any AFPServerVolume, to destination: any AFPServerVolume,
        parent: UInt32, name: String
    ) async throws {
        for resource in [false, true] {
            try await copyFork(from: source, file: file, resource: resource, to: destination, parent: parent, name: name)
        }
        var params = SettableFileDirParams()
        params.bitmap = SettableFileDirParams.creationDateBit | SettableFileDirParams.modificationDateBit
            | SettableFileDirParams.finderInfoBit
        params.creationDate = file.creationDate
        params.modificationDate = file.modificationDate
        params.finderInfo = file.finderInfo
        // The attributes a client may set (*Inside AppleTalk* p. 13-20), not the server's own
        // DAlreadyOpen and RAlreadyOpen (bits 3 and 4); bit 15 means set rather than clear.
        let attributes = file.attributes & 0x7FE7
        if attributes != 0 {
            params.bitmap |= SettableFileDirParams.attributesBit
            params.attributes = attributes | 0x8000
        }
        try await destination.setFileDirParams(directoryID: parent, path: name, params: params)
    }

    private func copyFork(
        from source: any AFPServerVolume, file: ServerFileInfo, resource: Bool, to destination: any AFPServerVolume,
        parent: UInt32, name: String
    ) async throws {
        let length = resource ? file.resourceForkLength : file.dataForkLength
        guard length > 0 else { return }
        let input = try await source.openFork(directoryID: file.parentDirectoryID, path: file.name, resourceFork: resource, accessMode: 0x0001)
        let output: any ForkHandle
        do {
            output = try await destination.openFork(directoryID: parent, path: name, resourceFork: resource, accessMode: 0x0003)
        } catch {
            try? await input.close(reason: .cleanup)
            throw error
        }
        // Both forks are closed (awaited, in order) before the reply, so no
        // host call of this command lands after it.
        var failure: (any Error)?
        do {
            var offset: Int64 = 0
            let chunk: Int32 = 64 * 1024
            while offset < length {
                let data = try await input.read(offset: offset, length: chunk)
                // The source ended before the length it reported: not a complete copy.
                if data.isEmpty { throw AFPVolumeError(.miscErr, "source shrank during the copy") }
                _ = try await output.write(offset: offset, data: data)
                offset += Int64(data.count)
            }
        } catch {
            failure = error
        }
        // A close the volume refused fails the copy (the data may not have
        // reached storage), after both closes were tried.
        do { try await input.close(reason: .client) } catch { failure = failure ?? error }
        do { try await output.close(reason: failure == nil ? .client : .cleanup) } catch { failure = failure ?? error }
        if let failure { throw failure }
    }
}
