// HostVolume.swift
// AfterTalkEmbedKit
//
// An AFP server volume whose storage is the embedder's: every operation is
// a volume call record answered later by the host. The server above it is
// already async, so a call simply suspends until its reply arrives.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import AFPProtocol
public import AFPServer

/// Sends a volume call and suspends until the host answers it.
public protocol VolumeCalling: Sendable {
    /// The reply's payload, or `AFPVolumeError` carrying the reply's status.
    func callVolume(_ op: EmbedOp, _ payload: [UInt8]) async throws -> RecordReader
}

/// A volume call the host declined: status -2 (unknown op) or -5024.
func declined(_ error: any Error) -> Bool {
    guard let error = error as? AFPVolumeError else { return false }
    return error.resultCode == EmbedStatus.unknownOp.rawValue || error.resultCode == AFPResultCode.callNotSupported.rawValue
}

/// Sends one volume call and turns every way it can fail into an AFP
/// result the client may be given: the host's status when it is an AFP
/// result code; -2 (unknown op: the host does not implement the call) as
/// CallNotSupported; any other status (an embed status such as -4, or a
/// number that is no AFP result code) as MiscErr, which every AFP call may
/// return for an error with no AFP equivalent (Inside AppleTalk 13-46).
/// A failure that is not the host's (the station closed) is MiscErr too.
func hostCall(_ host: any VolumeCalling, _ op: EmbedOp, _ payload: [UInt8]) async throws -> RecordReader {
    do {
        return try await host.callVolume(op, payload)
    } catch let error as AFPVolumeError {
        throw hostError(error)
    } catch {
        throw AFPVolumeError(.miscErr, "\(op): \(error)")
    }
}

func hostError(_ error: AFPVolumeError) -> AFPVolumeError {
    if error.resultCode == EmbedStatus.unknownOp.rawValue { return AFPVolumeError(.callNotSupported, error.message) }
    if AFPResultCode(serverError: error.resultCode) != nil { return error }
    return AFPVolumeError(.miscErr, "host status \(error.resultCode): \(error.message)")
}

/// Reads a successful reply's payload: a reply too short for its fields is
/// the host's error, MiscErr, never a default.
func parseReply<T>(_ op: EmbedOp, _ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as AFPVolumeError {
        throw error
    } catch {
        throw AFPVolumeError(.miscErr, "malformed \(op) reply")
    }
}

/// A shared volume whose files the host program keeps. Each operation asks the host and waits for its answer.
public struct HostVolume: AFPServerVolume {
    public let name: String
    public let volumeID: UInt16
    public let isReadOnly: Bool
    /// The host answers the dt calls (serverStart volume flag bit 1).
    public let hostsDesktop: Bool
    /// The host answers volumeMove (serverStart volume flag bit 2).
    public let canMove: Bool
    private let host: any VolumeCalling

    public init(name: String, volumeID: UInt16, isReadOnly: Bool, hostsDesktop: Bool = false, canMove: Bool = false, host: any VolumeCalling) {
        self.name = name
        self.volumeID = volumeID
        self.isReadOnly = isReadOnly
        self.hostsDesktop = hostsDesktop
        self.canMove = canMove
        self.host = host
    }

    public var desktopDatabase: (any AFPDesktopDatabase)? {
        hostsDesktop ? HostDesktopDatabase(volumeID: volumeID, host: host) : nil
    }

    /// Names handed to a host are always one validated element (never a
    /// composed path): the server resolves pathnames by directory ID.
    public func move(directoryID: UInt32, path: String, to destinationID: UInt32, newName: String?) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }
        guard canMove else { throw AFPVolumeError(.callNotSupported, "the host cannot move") }
        do {
            _ = try await call(.volumeMove) {
                $0.u32(directoryID)
                $0.string(path)
                $0.u32(destinationID)
                $0.string(newName ?? "")
            }
        } catch where declined(error) {
            throw AFPVolumeError(.callNotSupported, "the host cannot move")
        }
    }

    public func flush() async throws {
        do {
            _ = try await call(.volumeFlush)
        } catch where declined(error) {
            // Hosts that do not implement volumeFlush write through.
            return
        }
    }

    private func call(_ op: EmbedOp, _ fill: (inout RecordWriter) -> Void = { _ in }) async throws -> RecordReader {
        var writer = RecordWriter()
        writer.u16(volumeID)
        fill(&writer)
        return try await hostCall(host, op, writer.buffer)
    }

    /// The host's volume info. A refused call or a short reply fails (the
    /// client gets an AFP error), never sizes of zero. The block size may be
    /// left off (4096).
    public func getVolumeInfo() async throws -> VolumeInfo {
        var reply = try await call(.volumeInfo)
        return try parseReply(.volumeInfo) {
            var info = VolumeInfo()
            info.attributes = try reply.u16()
            info.creationDate = try reply.u32()
            info.modificationDate = try reply.u32()
            info.freeBytes = try reply.u64()
            info.totalBytes = try reply.u64()
            info.blockSize = reply.remaining >= 4 ? try reply.u32() : 4096
            if isReadOnly { info.attributes |= 0x0001 }
            return info
        }
    }

    public func enumerate(directoryID: UInt32, path: String) async throws -> [ServerFileInfo] {
        var reply = try await call(.volumeEnumerate) {
            $0.u32(directoryID)
            $0.string(path)
        }
        return try parseReply(.volumeEnumerate) {
            let count = Int(try reply.u16())
            return try (0..<count).map { _ in try Self.fileInfo(&reply) }
        }
    }

    public func getFileDirParams(directoryID: UInt32, path: String) async throws -> ServerFileInfo {
        var reply = try await call(.volumeGetInfo) {
            $0.u32(directoryID)
            $0.string(path)
        }
        return try parseReply(.volumeGetInfo) { try Self.fileInfo(&reply) }
    }

    public func createFile(directoryID: UInt32, name: String) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }
        _ = try await call(.volumeCreateFile) {
            $0.u32(directoryID)
            $0.string(name)
        }
    }

    public func createDirectory(directoryID: UInt32, name: String) async throws -> UInt32 {
        if isReadOnly { throw AFPVolumeError.volLocked }
        var reply = try await call(.volumeCreateDirectory) {
            $0.u32(directoryID)
            $0.string(name)
        }
        return try parseReply(.volumeCreateDirectory) { try reply.u32() }
    }

    public func delete(directoryID: UInt32, path: String) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }
        _ = try await call(.volumeDelete) {
            $0.u32(directoryID)
            $0.string(path)
        }
    }

    public func rename(directoryID: UInt32, oldPath: String, newName: String) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }
        _ = try await call(.volumeRename) {
            $0.u32(directoryID)
            $0.string(oldPath)
            $0.string(newName)
        }
    }

    public func openFork(directoryID: UInt32, path: String, resourceFork: Bool, accessMode: UInt16) async throws -> any ForkHandle {
        // AFP access mode bit 1 is write access.
        if isReadOnly && accessMode & 0x0002 != 0 { throw AFPVolumeError.volLocked }
        var reply = try await call(.forkOpen) {
            $0.u32(directoryID)
            $0.string(path)
            $0.bool(resourceFork)
            $0.u16(accessMode)
        }
        let canWrite = !isReadOnly && accessMode & 0x0002 != 0
        return HostFork(handle: try parseReply(.forkOpen) { try reply.u32() }, canWrite: canWrite, host: host)
    }

    public func setFileDirParams(directoryID: UInt32, path: String, params: SettableFileDirParams) async throws {
        if isReadOnly { throw AFPVolumeError.volLocked }
        _ = try await call(.volumeSetInfo) {
            $0.u32(directoryID)
            $0.string(path)
            $0.u16(params.bitmap)
            $0.u16(params.attributes)
            $0.u32(params.creationDate)
            $0.u32(params.modificationDate)
            $0.bytes(Array(params.finderInfo.prefix(32)) + [UInt8](repeating: 0, count: max(0, 32 - params.finderInfo.count)))
        }
    }

    /// File info: u32 node ID, u32 parent ID, u8 flags (bit 0: directory),
    /// u16 attributes, u32 creation date, u32 modification date, 32 bytes
    /// Finder info, u64 data fork length, u64 resource fork length, u16
    /// offspring count, str name.
    static func fileInfo(_ reader: inout RecordReader) throws -> ServerFileInfo {
        var info = ServerFileInfo()
        info.nodeID = try reader.u32()
        info.parentDirectoryID = try reader.u32()
        info.isDirectory = try reader.u8() & 0x01 != 0
        info.attributes = try reader.u16()
        info.creationDate = try reader.u32()
        info.modificationDate = try reader.u32()
        var finderInfo = [UInt8]()
        for _ in 0..<32 { finderInfo.append(try reader.u8()) }
        info.finderInfo = Data(finderInfo)
        info.dataForkLength = Int64(bitPattern: try reader.u64())
        info.resourceForkLength = Int64(bitPattern: try reader.u64())
        info.offspringCount = try reader.u16()
        info.name = try reader.string()
        return info
    }
}

/// An open fork on the host, named by the handle the host chose.
struct HostFork: ForkHandle {
    let handle: UInt32
    /// Opened for writing on a writable volume. Checked here as well as in
    /// the session handler, so the host never sees a write it did not grant.
    let canWrite: Bool
    let host: any VolumeCalling

    private func call(_ op: EmbedOp, _ fill: (inout RecordWriter) -> Void = { _ in }) async throws -> RecordReader {
        var writer = RecordWriter()
        writer.u32(handle)
        fill(&writer)
        return try await hostCall(host, op, writer.buffer)
    }

    /// At most `length` bytes: a host that answers more is refused (MiscErr).
    func read(offset: Int64, length: Int32) async throws -> Data {
        var reply = try await call(.forkRead) {
            $0.u64(UInt64(max(0, offset)))
            $0.u32(UInt32(max(0, length)))
        }
        let bytes = reply.rest()
        guard bytes.count <= Int(max(0, length)) else { throw AFPVolumeError(.miscErr, "forkRead answered \(bytes.count) of \(length) bytes") }
        return Data(bytes)
    }

    /// The end offset the host reports, which must lie within the write
    /// (offset … offset + count; less is a short write).
    func write(offset: Int64, data: Data) async throws -> Int64 {
        guard canWrite else { throw AFPVolumeError.accessDenied }
        let start = max(0, offset)
        var reply = try await call(.forkWrite) {
            $0.u64(UInt64(start))
            $0.bytes(data)
        }
        let end = try parseReply(.forkWrite) { Int64(bitPattern: try reply.u64()) }
        guard end >= start, end <= start + Int64(data.count) else { throw AFPVolumeError(.miscErr, "forkWrite end offset \(end) outside the write") }
        return end
    }

    func getLength() async throws -> Int64 {
        var reply = try await call(.forkGetLength)
        let length = try parseReply(.forkGetLength) { Int64(bitPattern: try reply.u64()) }
        guard length >= 0 else { throw AFPVolumeError(.miscErr, "forkGetLength answered a negative length") }
        return length
    }

    func setLength(_ length: Int64) async throws {
        guard canWrite else { throw AFPVolumeError.accessDenied }
        _ = try await call(.forkSetLength) { $0.u64(UInt64(max(0, length))) }
    }

    func flush() async throws {
        do {
            _ = try await call(.forkFlush)
        } catch where declined(error) {
            // Hosts that do not implement forkFlush write through.
            return
        }
    }

    func close() async throws {
        try await close(reason: .client)
    }

    func close(reason: ForkCloseReason) async throws {
        _ = try await call(.forkClose) { $0.u8(reason.rawValue) }
    }
}

/// The host's Desktop database storage for one volume. A declined call
/// (-2 / -5024) becomes `callNotSupported`, which the server answers from
/// its in-memory database; -5012 is "none" for the calls that look
/// something up or remove it (get icon, icon info, APPL and comment; remove
/// APPL; remove comment), and an error like any other for the calls that
/// store something. Everything the host returns is bounded before use.
struct HostDesktopDatabase: AFPDesktopDatabase {
    let volumeID: UInt16
    let host: any VolumeCalling

    private func call(_ op: EmbedOp, noneIsAnswer: Bool = true, _ fill: (inout RecordWriter) -> Void) async throws -> RecordReader? {
        var writer = RecordWriter()
        writer.u16(volumeID)
        fill(&writer)
        do {
            return try await hostCall(host, op, writer.buffer)
        } catch let error as AFPVolumeError where noneIsAnswer && error.resultCode == AFPResultCode.itemNotFound.rawValue {
            return nil
        }
    }

    func icon(creator: UInt32, fileType: UInt32, iconType: UInt8) async throws -> AFPDesktopIcon? {
        guard var reply = try await call(.dtGetIcon, { $0.u32(creator); $0.u32(fileType); $0.u8(iconType) }) else { return nil }
        let tag = try parseReply(.dtGetIcon) { try reply.u32() }
        let bitmap = reply.rest()
        guard bitmap.count <= AFPDesktopLimits.maxIconBytes else { throw AFPVolumeError(.miscErr, "icon too large") }
        return AFPDesktopIcon(tag: tag, bitmap: Data(bitmap))
    }

    func iconInfo(creator: UInt32, index: UInt16) async throws -> AFPDesktopIconInfo? {
        guard var reply = try await call(.dtGetIconInfo, { $0.u32(creator); $0.u16(index) }) else { return nil }
        return try parseReply(.dtGetIconInfo) {
            AFPDesktopIconInfo(tag: try reply.u32(), fileType: try reply.u32(), iconType: try reply.u8(), size: try reply.u16())
        }
    }

    func addIcon(creator: UInt32, fileType: UInt32, iconType: UInt8, icon: AFPDesktopIcon) async throws {
        _ = try await call(.dtAddIcon, noneIsAnswer: false) {
            $0.u32(creator); $0.u32(fileType); $0.u8(iconType); $0.u32(icon.tag); $0.bytes(icon.bitmap)
        }
    }

    func addAPPL(creator: UInt32, mapping: AFPApplMapping) async throws {
        _ = try await call(.dtAddAppl, noneIsAnswer: false) {
            $0.u32(creator); $0.u32(mapping.tag); $0.u32(mapping.directoryID); $0.string(mapping.name)
        }
    }

    func removeAPPL(creator: UInt32, directoryID: UInt32, name: String) async throws -> Bool {
        try await call(.dtRemoveAppl, { $0.u32(creator); $0.u32(directoryID); $0.string(name) }) != nil
    }

    func appl(creator: UInt32, index: UInt16) async throws -> AFPApplMapping? {
        guard var reply = try await call(.dtGetAppl, { $0.u32(creator); $0.u16(index) }) else { return nil }
        let (tag, directoryID, name) = try parseReply(.dtGetAppl) { (try reply.u32(), try reply.u32(), try reply.string()) }
        guard !name.isEmpty, name.utf8.count <= 255 else { throw AFPVolumeError(.miscErr, "dtGetAppl answered a bad name") }
        return AFPApplMapping(directoryID: directoryID, name: name, tag: tag)
    }

    func comment(nodeID: UInt32) async throws -> Data? {
        guard var reply = try await call(.dtGetComment, { $0.u32(nodeID) }) else { return nil }
        return Data(reply.rest().prefix(AFPDesktopLimits.maxCommentLength))
    }

    @discardableResult
    func setComment(nodeID: UInt32, comment: Data?) async throws -> Bool {
        // -5012 answers a removal ("there was none"), never a store.
        try await call(.dtSetComment, noneIsAnswer: comment == nil, { $0.u32(nodeID); $0.bytes(comment ?? Data()) }) != nil
    }
}
