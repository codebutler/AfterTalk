// AFPSessionHandler+DesktopAndMisc.swift
// AFPServer
//
// Desktop database commands (icons, APPL mappings, comments), ID/name mapping,
// and shared file parameter encoding helpers (Inside AppleTalk ch. 13 & AFP 2.1).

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
    // MARK: - Desktop Database

    func desktopVolume(_ ref: UInt16) -> AFPServerSharedState.LiveVolumeEntry? {
        guard let volumeID = desktopRefs[ref] else { return nil }
        return openVolumeEntry(volumeID)
    }

    /// Runs `body` on the volume's own Desktop database storage; if that
    /// declines (callNotSupported) or there is none, on the server's
    /// in-memory one.
    func withDesktop<T>(_ volume: any AFPServerVolume, _ body: (any AFPDesktopDatabase) async throws -> T) async throws -> T {
        if let own = volume.desktopDatabase {
            do {
                return try await body(own)
            } catch let error as AFPVolumeError where error.resultCode == AFPResultCode.callNotSupported.rawValue {
                logger.debug("Desktop database storage declined; using the in-memory one")
            }
        }
        return try await body(shared.fallbackDesktop(for: volume.volumeID))
    }

    /// FPOpenDT always succeeds on an open volume: a Finder that cannot open
    /// it falls back to an invisible Desktop file in the volume root.
    func handleOpenDT(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let volumeID = try? reader.u16(), openVolumeEntry(volumeID) != nil else { return r(.paramErr) }
        // AFP 2.1: the DTRefNum is the volume ID.
        desktopRefs[volumeID] = volumeID
        return .success(Data(volumeID.bigEndianBytes))
    }

    func handleCloseDT(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), desktopRefs.removeValue(forKey: ref) != nil else { return r(.paramErr) }
        return .success()
    }

    func handleGetIcon(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), let creator = try? reader.u32(), let type = try? reader.u32(),
              let iconType = try? reader.u8(), (try? reader.u8()) != nil, let length = try? reader.u16() else {
            return r(.paramErr)
        }
        // ASIP 6.2.0 GetIcon @ 1007e958: rejects signed negative (short)length < 0 (length > 32767) with kFPParamErr
        guard Int16(bitPattern: length) >= 0 else { return r(.paramErr) }
        guard let entry = desktopVolume(ref) else { return r(.paramErr) }
        do {
            guard let icon = try await withDesktop(entry.volume, { try await $0.icon(creator: creator, fileType: type, iconType: iconType) }) else {
                return r(.itemNotFound)
            }
            return .success(icon.bitmap.prefix(Int(length)))
        } catch {
            return failure(error)
        }
    }

    func handleGetIconInfo(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), let creator = try? reader.u32(), let index = try? reader.u16() else {
            return r(.paramErr)
        }
        guard let entry = desktopVolume(ref) else { return r(.paramErr) }
        // ASIP 6.2.0 GetIconInfo @ 1007eb14: rejects (short)index < 1 with kFPItemNotFound (-5012)
        guard Int16(bitPattern: index) >= 1 else { return r(.itemNotFound) }
        do {
            guard let info = try await withDesktop(entry.volume, { try await $0.iconInfo(creator: creator, index: index) }) else {
                return r(.itemNotFound)
            }
            var response = Data(info.tag.bigEndianBytes)
            response.append(contentsOf: info.fileType.bigEndianBytes)
            response.append(info.iconType)
            response.append(0)
            response.append(contentsOf: info.size.bigEndianBytes)
            return .success(response)
        } catch {
            return failure(error)
        }
    }

    /// FPAddIcon: the 20-byte command block; the bitmap arrives as the ASP/DSI Write data.
    ///
    /// Verified against `ASIP 6.2.0 AddIcon @ 10079a28`:
    /// - Enforces `size <= 1024` (`0x400`) → else `kFPParamErr (-5019)`
    /// - Enforces `size >= 1` → else `kFPIconTypeErr (-5030)`
    /// - Enforces `size == dataSize` → else `kFPParamErr (-5019)`
    func handleAddIcon(_ payload: Data, writeData: Data?) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), let creator = try? reader.u32(), let type = try? reader.u32(),
              let iconType = try? reader.u8(), (try? reader.u8()) != nil, let tag = try? reader.u32(),
              let size = try? reader.u16() else {
            return r(.paramErr)
        }
        guard let entry = desktopVolume(ref) else { return r(.paramErr) }
        guard size >= 1 else { return r(.iconTypeErr) }
        guard Int(size) <= AFPDesktopLimits.maxIconBytes, let bitmap = writeData, bitmap.count == Int(size) else {
            return r(.paramErr)
        }
        if isReadOnly(entry) { return r(.accessDenied) }
        do {
            try await withDesktop(entry.volume) {
                try await $0.addIcon(creator: creator, fileType: type, iconType: iconType, icon: AFPDesktopIcon(tag: tag, bitmap: bitmap))
            }
            return .success()
        } catch {
            return failure(error)
        }
    }

    /// The volume and directory a Desktop call names (DTRefNum, Directory ID).
    func desktopTarget(_ reader: inout AFPRequestReader) throws -> (AFPServerSharedState.LiveVolumeEntry, UInt32, String) {
        let ref = try reader.u16()
        let directoryID = try reader.u32()
        guard let entry = desktopVolume(ref) else { throw AFPVolumeError(.paramErr) }
        return (entry, directoryID, "")
    }

    func handleAddAPPL(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (entry, directoryID, _) = try desktopTarget(&reader)
            let creator = try reader.u32()
            let tag = try reader.u32()
            let path = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            if isReadOnly(entry) { return r(.accessDenied) }
            let file = try await lookUp(entry, directoryID, path)
            guard !file.isDirectory else { return r(.objectTypeErr) }
            try await withDesktop(entry.volume) {
                try await $0.addAPPL(creator: creator, mapping: AFPApplMapping(directoryID: file.parentDirectoryID, name: file.name, tag: tag))
            }
            return .success()
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    func handleRemoveAPPL(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (entry, directoryID, _) = try desktopTarget(&reader)
            let creator = try reader.u32()
            let path = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            if isReadOnly(entry) { return r(.accessDenied) }
            let file = try await lookUp(entry, directoryID, path)
            let removed = try await withDesktop(entry.volume) {
                try await $0.removeAPPL(creator: creator, directoryID: file.parentDirectoryID, name: file.name)
            }
            return removed ? .success() : r(.itemNotFound)
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    /// The `index`th application of `creator` that is still on the volume.
    ///
    /// The ones that are gone don't count: a deleted copy would hide the others from a client that asks only for
    /// the first.
    private func application(
        of creator: UInt32, index: UInt16, on volume: any AFPServerVolume
    ) async throws -> (mapping: AFPApplMapping, file: ServerFileInfo)? {
        var remaining = index
        for stored in 1...UInt16(InMemoryDesktopDatabase.Limits().maxAppls) {
            guard let mapping = try await withDesktop(volume, { try await $0.appl(creator: creator, index: stored) }) else { return nil }
            guard let file = try? await volume.getFileDirParams(directoryID: mapping.directoryID, path: mapping.name),
                  !file.isDirectory else { continue }
            remaining -= 1
            if remaining == 0 { return (mapping, file) }
        }
        return nil
    }

    /// FPGetAPPL: index 0 returns the first/most-recent mapping; index >= 1 enumerates;
    /// signed negative `(short)index < 0` (i.e. `index > 32767`) returns `kFPItemNotFound (-5012)`
    /// (`ASIP 6.2.0 GetAPPL @ 1007d6fc`).
    func handleGetAPPL(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        guard let ref = try? reader.u16(), let creator = try? reader.u32(), let index = try? reader.u16(),
              let bitmap = try? reader.u16() else {
            return r(.paramErr)
        }
        guard let entry = desktopVolume(ref) else { return r(.paramErr) }
        guard bitmap & ~protocolVersion.validFileBitmapMask == 0 else { return r(.bitmapErr) }
        // ASIP 6.2.0 GetAPPL @ 1007d6fc: rejects signed negative (short)index < 0 with kFPItemNotFound
        guard Int16(bitPattern: index) >= 0 else { return r(.itemNotFound) }
        do {
            guard let (mapping, file) = try await application(of: creator, index: max(1, index), on: entry.volume) else {
                return r(.itemNotFound)
            }
            var response = Data(bitmap.bigEndianBytes)
            response.append(contentsOf: mapping.tag.bigEndianBytes)
            response.append(fileParameters(item: file, bitmap: bitmap, isReadOnlyVolume: isReadOnly(entry)))
            return .success(response)
        } catch {
            return failure(error)
        }
    }

    func handleAddComment(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (entry, directoryID, _) = try desktopTarget(&reader)
            let path = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            reader.alignEven()
            let comment = try reader.pascal()
            if isReadOnly(entry) { return r(.accessDenied) }
            let node = try await lookUp(entry, directoryID, path)
            _ = try await withDesktop(entry.volume) {
                try await $0.setComment(nodeID: node.nodeID, comment: Data(comment.prefix(AFPDesktopLimits.maxCommentLength)))
            }
            return .success()
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    func handleRemoveComment(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (entry, directoryID, _) = try desktopTarget(&reader)
            let path = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            if isReadOnly(entry) { return r(.accessDenied) }
            let node = try await lookUp(entry, directoryID, path)
            let existed = try await withDesktop(entry.volume) { try await $0.setComment(nodeID: node.nodeID, comment: nil) }
            return existed ? .success() : r(.itemNotFound)
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    func handleGetComment(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 2)
        do {
            let (entry, directoryID, _) = try desktopTarget(&reader)
            let path = try reader.pathname(
                allowUTF8: isAFP3,
                encoding: config.macEncoding,
                normalization: config.unicodeNormalization
            )
            let node = try await lookUp(entry, directoryID, path)
            guard let comment = try await withDesktop(entry.volume, { try await $0.comment(nodeID: node.nodeID) }) else {
                return r(.itemNotFound)
            }
            let bytes = comment.prefix(AFPDesktopLimits.maxCommentLength)
            return .success(Data([UInt8(bytes.count)]) + bytes)
        } catch {
            return failure(error, default: .objectNotFound)
        }
    }

    // MARK: - ID & Name Mapping

    /// `FPMapID` (`0x15` / `21`):
    /// - Subfunctions `1` (UID → MacRoman pstr), `2` (GID → MacRoman pstr)
    /// - AFP 3.0+ subfunctions `3` (UID → `UInt16 BE len + UTF-8`), `4` (GID → `UInt16 BE len + UTF-8`)
    ///   (*Apple Filing Protocol Reference*, `FPMapID`).
    func handleMapID(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 1)
        guard let function = try? reader.u8(), let mapID = try? reader.u32() else { return r(.paramErr) }
        switch function {
        case 1:
            if mapID == 0 { return .success(Data([0])) }
            guard let username = await mappableUsername(forUserID: mapID) else { return r(.itemNotFound) }
            let name = MacRomanCodec.encodeWithReplacement(username).prefix(31)
            return .success(Data([UInt8(name.count)]) + name)
        case 2:
            return mapID == 0 ? .success(Data([0])) : r(.itemNotFound)
        case 3 where isAFP3:
            if mapID == 0 { return .success(Data(UInt16(0).bigEndianBytes)) }
            guard let username = await mappableUsername(forUserID: mapID) else { return r(.itemNotFound) }
            let utf8 = Array(username.utf8.prefix(Int(UInt16.max)))
            var out = Data(UInt16(utf8.count).bigEndianBytes)
            out.append(contentsOf: utf8)
            return .success(out)
        case 4 where isAFP3:
            return mapID == 0 ? .success(Data(UInt16(0).bigEndianBytes)) : r(.itemNotFound)
        default:
            return r(.paramErr)
        }
    }

    /// `FPMapName` (`0x16` / `22`):
    /// - Subfunctions `3` (MacRoman user → UID), `4` (MacRoman group → GID)
    /// - AFP 3.0+ subfunctions `1` (`UInt16 BE len + UTF-8` user → UID), `2` (`UInt16 BE len + UTF-8` group → GID)
    ///   (*Apple Filing Protocol Reference*, `FPMapName`).
    func handleMapName(_ payload: Data) async -> AFPServerResponse {
        var reader = AFPRequestReader(payload, at: 1)
        guard let function = try? reader.u8() else { return r(.paramErr) }
        switch function {
        case 1 where isAFP3:
            guard let len = try? reader.u16(), let name = try? reader.take(Int(len)) else { return r(.paramErr) }
            if name.isEmpty { return .success(Data(UInt32(0).bigEndianBytes)) }
            guard let uid = await mappableUserID(forName: name, isUTF8: true) else { return r(.itemNotFound) }
            return .success(Data(uid.bigEndianBytes))
        case 2 where isAFP3:
            guard let len = try? reader.u16(), let name = try? reader.take(Int(len)) else { return r(.paramErr) }
            return name.isEmpty ? .success(Data(UInt32(0).bigEndianBytes)) : r(.itemNotFound)
        case 3:
            guard let name = try? reader.pascal() else { return r(.paramErr) }
            if name.isEmpty { return .success(Data(UInt32(0).bigEndianBytes)) }
            guard let uid = await mappableUserID(forName: name) else { return r(.itemNotFound) }
            return .success(Data(uid.bigEndianBytes))
        case 4:
            guard let name = try? reader.pascal() else { return r(.paramErr) }
            return name.isEmpty ? .success(Data(UInt32(0).bigEndianBytes)) : r(.itemNotFound)
        default:
            return r(.paramErr)
        }
    }

    /// Whether this session may map any registered user's ID or name (`FPMapID` / `FPMapName`).
    ///
    /// Only a registered user logged in from the local LAN gets the classic AppleShare
    /// behavior of resolving every account. Guests (including every verified P2P peer,
    /// which is always offered `"No User Authent"`) and non-LAN sessions would otherwise
    /// enumerate all account names by walking UIDs `2, 3, …`, undoing the login path's
    /// refusal to tell known and unknown usernames apart (``loginFailed()``).
    var mayMapAllUsers: Bool {
        guard !isGuest, case .localLAN = resolvedSessionOrigin else { return false }
        return true
    }

    /// Username for a non-zero AFP user ID (`0` is the guest, `1` the administrator, registered
    /// users start at `2`), or `nil` when it is unknown or this session may not see it.
    /// Restricted sessions (see ``mayMapAllUsers``) only resolve their own user ID.
    func mappableUsername(forUserID mapID: UInt32) async -> String? {
        guard mayMapAllUsers else {
            guard !isGuest, mapID == userID, let username else { return nil }
            return username
        }
        let users = await allUsers()
        // Guard against 32-bit WASI `Int(UInt32)` overflow (e.g., macOS querying UID 0xFFFFFFFE / -2).
        guard mapID >= 2, let index = Int(exactly: mapID - 2), index < users.count else { return nil }
        return users[index].username
    }

    /// AFP user ID for a non-empty MacRoman (or UTF-8) username, or `nil` when it is unknown or
    /// this session may not see it. Restricted sessions (see ``mayMapAllUsers``) only resolve
    /// their own username, so `FPMapName` cannot confirm whether a guessed account exists.
    func mappableUserID(forName name: [UInt8], isUTF8: Bool = false) async -> UInt32? {
        guard mayMapAllUsers else {
            guard !isGuest, let username else { return nil }
            let wanted = isUTF8
                ? String(decoding: name, as: UTF8.self)
                : MacRomanCodec.decode(name) ?? String(decoding: name, as: UTF8.self)
            return MacRomanFastRelString.equal(wanted, username) ? userID : nil
        }
        let users = await allUsers()
        guard let user = await findUser(name, isUTF8: isUTF8),
              let index = users.firstIndex(where: { MacRomanFastRelString.equal($0.username, user.username) }) else {
            return nil
        }
        return UInt32(index) + 2
    }

    // MARK: - Shared File Parameter Encoding

    /// Standard AFP 3.0+ UTF-8 TextEncodingHint (`kTextEncodingUnicodeDefault` / `kUnicodeUTF8Format`).
    static let utf8TextEncodingHint: UInt32 = 0x0800_0103

    /// Encode the 16-byte AFP 3.0+ `FPUnixPrivs` block (`UID`, `GID`, `Permissions`, `UA_Permissions`).
    ///
    /// `permissions` are those on the server's disk, or nil if the volume keeps none. On a read-only volume nobody can write.
    static func unixPrivs16(isDirectory: Bool, permissions: UInt16?, uid: UInt32, isReadOnlyVolume: Bool) -> Data {
        let bits = UInt32(permissions ?? (isDirectory ? 0o755 : 0o644)) & (isReadOnlyVolume ? 0o555 : 0o777)
        let mode = (isDirectory ? 0o040000 : 0o100000) | bits
        let uaRights: UInt32 = isReadOnlyVolume ? 0x83_03_03_03 : 0x87_07_07_07
        var out = Data(capacity: 16)
        out.append(contentsOf: uid.bigEndianBytes)
        out.append(contentsOf: UInt32(0).bigEndianBytes) // GID
        out.append(contentsOf: mode.bigEndianBytes)
        out.append(contentsOf: uaRights.bigEndianBytes)
        return out
    }

    /// File parameters in ascending bitmap order, without the File/Dir flag; variable-length name
    /// offsets (`LongName`, `ShortName`, `UTF8Name`) are measured from the start of these parameters.
    func fileParameters(item: ServerFileInfo, bitmap: UInt16, isReadOnlyVolume: Bool = false) -> Data {
        var params = Data()
        if bitmap & 0x0001 != 0 {
            let wireAttrs = protocolVersion.wireAttributes(raw: item.attributes, isDirectory: false)
            params.append(contentsOf: wireAttrs.bigEndianBytes)
        }
        if bitmap & 0x0002 != 0 { params.append(contentsOf: item.parentDirectoryID.bigEndianBytes) }
        if bitmap & 0x0004 != 0 { params.append(contentsOf: item.creationDate.bigEndianBytes) }
        if bitmap & 0x0008 != 0 { params.append(contentsOf: item.modificationDate.bigEndianBytes) }
        if bitmap & 0x0010 != 0 { params.append(contentsOf: item.backupDate.bigEndianBytes) }
        if bitmap & 0x0020 != 0 { params.append(Self.finderInfo32(item.finderInfo)) }
        var longNameAt: Int?
        var shortNameAt: Int?
        var utf8NameAt: Int?
        if bitmap & 0x0040 != 0 { longNameAt = params.count; params.append(contentsOf: [0, 0]) }
        if bitmap & 0x0080 != 0 { shortNameAt = params.count; params.append(contentsOf: [0, 0]) }
        if bitmap & 0x0100 != 0 { params.append(contentsOf: item.nodeID.bigEndianBytes) }
        if bitmap & 0x0200 != 0 {
            let len = isAFP3 ? UInt32(clamping: max(0, item.dataForkLength)) : Self.forkLength(item.dataForkLength)
            params.append(contentsOf: len.bigEndianBytes)
        }
        if bitmap & 0x0400 != 0 {
            let len = isAFP3 ? UInt32(clamping: max(0, item.resourceForkLength)) : Self.forkLength(item.resourceForkLength)
            params.append(contentsOf: len.bigEndianBytes)
        }
        if isAFP3 && bitmap & 0x0800 != 0 {
            params.append(contentsOf: UInt64(max(0, item.dataForkLength)).bigEndianBytes)
        }
        if isAFP3 && bitmap & 0x1000 != 0 {
            params.append(contentsOf: UInt16(0).bigEndianBytes) // LaunchLimit
        }
        // Bit 13 (0x2000):
        // - AFP 3.0+: 6-byte UTF8Name slot — 2-byte big-endian offset + 4 bytes of zero padding
        //   (Apple Filing Protocol Reference, kFPUTF8NameBit / UTF8NameOffset, matching the 6-byte
        //   width of legacy AFP 2.x ProDOSInfo; cross-verified against live Mac OS X 10.4.6 Tiger
        //   AppleFileServer on FPOpenFork and FPGetForkParms).
        // - AFP 2.0–2.3: 6-byte ProDOS Info (Inside AppleTalk, 2nd Ed., Ch. 13, Figure 13-4).
        if bitmap & 0x2000 != 0 {
            if isAFP3 {
                utf8NameAt = params.count
                params.append(contentsOf: [0, 0, 0, 0, 0, 0])
            } else {
                params.append(Self.proDOSInfo6(for: item))
            }
        }
        if isAFP3 && bitmap & 0x4000 != 0 {
            params.append(contentsOf: UInt64(max(0, item.resourceForkLength)).bigEndianBytes)
        }
        if isAFP3 && bitmap & 0x8000 != 0 {
            params.append(contentsOf: Self.unixPrivs16(
                isDirectory: false,
                permissions: item.unixMode,
                uid: isGuest ? 0 : userID,
                isReadOnlyVolume: isReadOnlyVolume
            ))
        }
        if let at = longNameAt {
            let offset = UInt16(params.count)
            params[params.startIndex + at] = UInt8(offset >> 8)
            params[params.startIndex + at + 1] = UInt8(offset & 0xFF)
            let bytes = AFPLongNameMangler.mangledWireBytes(
                for: item.name,
                nodeID: item.nodeID,
                encoding: config.macEncoding
            )
            params.append(UInt8(bytes.count))
            params.append(bytes)
        }
        if let at = shortNameAt {
            let offset = UInt16(params.count)
            params[params.startIndex + at] = UInt8(offset >> 8)
            params[params.startIndex + at + 1] = UInt8(offset & 0xFF)
            let bytes = config.macEncoding.encodeTruncated(item.name, maxBytes: 12)
            params.append(UInt8(bytes.count))
            params.append(bytes)
        }
        if let at = utf8NameAt {
            let offset = UInt16(params.count)
            params[params.startIndex + at] = UInt8(offset >> 8)
            params[params.startIndex + at + 1] = UInt8(offset & 0xFF)
            let utf8Bytes = Array(
                AFPPathname.wireUTF8Bytes(
                    for: item.name,
                    normalization: config.unicodeNormalization
                ).prefix(Int(UInt16.max))
            )
            params.append(contentsOf: Self.utf8TextEncodingHint.bigEndianBytes)
            params.append(contentsOf: UInt16(utf8Bytes.count).bigEndianBytes)
            params.append(contentsOf: utf8Bytes)
        }
        return params
    }

    /// Resolve a 6-byte wire `ProDOS Info` block for `item` (*Inside AppleTalk, 2nd Ed.* Ch. 13
    /// pp. 13-18–13-20, Figure 13-4): uses `item.proDOSInfo` when supplied (6 bytes), otherwise
    /// defaults to `$0F / $0200` for directories or derives from `item.finderInfo` for files.
    static func proDOSInfo6(for item: ServerFileInfo) -> Data {
        if let raw = item.proDOSInfo, raw.count == AFPProDOSInfo.wireLength {
            return raw
        }
        if item.isDirectory {
            return AFPProDOSInfo.defaultDirectory.wireData
        }
        return AFPProDOSInfo.derivedFromFinderInfo(item.finderInfo).wireData
    }

    static func finderInfo32(_ info: Data) -> Data {
        var bytes = Data(info.prefix(32))
        if bytes.count < 32 { bytes.append(Data(count: 32 - bytes.count)) }
        return bytes
    }

    /// AFP 2.x fork lengths are 4 bytes; offsets are signed, so lengths
    /// clamp to 2^31 - 1.
    static func forkLength(_ length: Int64) -> UInt32 {
        UInt32(clamping: min(max(0, length), Int64(Int32.max)))
    }
}
