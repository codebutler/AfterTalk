// AFPVolumeStateStore.swift
// AFPServer
//
// Keeps what a shared folder cannot hold itself (file and directory IDs, AFP attributes, backup
// dates, ProDOS info and the Desktop database) in a private file outside the share, so it
// survives a server restart.

#if !os(WASI)
public import Foundation
import AFPProtocol
import Dispatch
import Utilities
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Swift 6.3 (Xcode 26.6) wants `unsafe` on these standard library calls; 6.4 warns about it.

@unsafe
private func withRawBytes<R>(_ bytes: [UInt8], _ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
    #if compiler(>=6.4)
    return try bytes.withUnsafeBytes { try unsafe body($0) }
    #else
    return try unsafe bytes.withUnsafeBytes { try unsafe body($0) }
    #endif
}

@unsafe
private func withMutableRawBytes<R>(_ bytes: inout [UInt8], _ body: (UnsafeMutableRawBufferPointer) throws -> R) rethrows -> R {
    #if compiler(>=6.4)
    return try bytes.withUnsafeMutableBytes { try unsafe body($0) }
    #else
    return try unsafe bytes.withUnsafeMutableBytes { try unsafe body($0) }
    #endif
}

/// Which host object a path led to when its ID was issued: inode number, creation time and kind.
///
/// *Inside AppleTalk, 2nd Ed.* Ch. 13 p. 13-15: "the Directory ID uniquely identifies a directory
/// within a volume". A saved path alone cannot promise that: the file there may have been
/// replaced while the server was stopped, or after the last save before a crash. An ID is used
/// again only for an object with the same identity.
struct AFPHostIdentity: Equatable, Sendable {
    /// `st_ino`. Reused by most Linux file systems soon after a deletion, hence `created`.
    var inode: UInt64
    /// Creation time in nanoseconds since 1970; 0 when the file system does not record it.
    var created: Int64
    /// The file type bits of `st_mode`, shifted down (directory 4, regular file 8, link 10).
    var kind: UInt8

    init(inode: UInt64, created: Int64, kind: UInt8) {
        self.inode = inode
        self.created = created
        self.kind = kind
    }

    /// The object at `path` itself (a symbolic link is not followed), or nil if there is none.
    /// Blocks: call it on a volume's own queue.
    init?(path: String) {
        #if canImport(Darwin)
        var info = stat()
        guard unsafe lstat(path, &info) == 0 else { return nil }
        self.init(
            inode: UInt64(info.st_ino),
            created: Int64(info.st_birthtimespec.tv_sec) &* 1_000_000_000 &+ Int64(info.st_birthtimespec.tv_nsec),
            kind: UInt8(truncatingIfNeeded: info.st_mode >> 12)
        )
        #else
        // Linux gives the creation time only through statx(2), which the Glibc module does not
        // import. `struct statx` is kernel ABI: stx_mask at 0, stx_mode at 28, stx_ino at 32,
        // stx_btime at 80 (seconds) and 88 (nanoseconds), 256 bytes in all (statx(2)).
        if let statx = unsafe Self.statxCall {
            var buffer = [UInt8](repeating: 0, count: 256)
            let atSymlinkNoFollow: Int32 = 0x100
            let typeInodeBirth: UInt32 = 0x001 | 0x100 | 0x800 // STATX_TYPE | STATX_INO | STATX_BTIME
            let result = unsafe withMutableRawBytes(&buffer) {
                unsafe statx(AT_FDCWD, path, atSymlinkNoFollow, typeInodeBirth, $0.baseAddress)
            }
            if result == 0 {
                let fields = unsafe withRawBytes(buffer) {
                    unsafe (
                        mask: $0.load(fromByteOffset: 0, as: UInt32.self),
                        mode: $0.load(fromByteOffset: 28, as: UInt16.self),
                        inode: $0.load(fromByteOffset: 32, as: UInt64.self),
                        seconds: $0.load(fromByteOffset: 80, as: Int64.self),
                        nanoseconds: $0.load(fromByteOffset: 88, as: UInt32.self)
                    )
                }
                self.init(
                    inode: fields.inode,
                    created: fields.mask & 0x800 == 0 ? 0 : fields.seconds &* 1_000_000_000 &+ Int64(fields.nanoseconds),
                    kind: UInt8(truncatingIfNeeded: fields.mode >> 12)
                )
                return
            }
            // ENOSYS or EPERM: an old kernel or a container that filters the call.
            guard errno == ENOSYS || errno == EPERM else { return nil }
        }
        var info = stat()
        guard unsafe lstat(path, &info) == 0 else { return nil }
        self.init(inode: UInt64(info.st_ino), created: 0, kind: UInt8(truncatingIfNeeded: info.st_mode >> 12))
        #endif
    }

    #if !canImport(Darwin)
    private typealias StatxCall = @convention(c) (Int32, UnsafePointer<CChar>?, Int32, UInt32, UnsafeMutableRawPointer?) -> Int32
    /// glibc's `statx` (2.28 and later), or nil.
    private static let statxCall: StatxCall? = unsafe dlsym(nil, "statx").map { unsafe unsafeBitCast($0, to: StatxCall.self) }
    #endif
}

/// Keeps clients away from the store directory when it lies inside the folder they share, for
/// example when that is a whole home folder. They could otherwise read what is saved about other
/// shared folders, or put a store of their own in its place.
///
/// Objects are recognized by device and inode, so another spelling or a link does not get past.
struct AFPStoreGuard: Sendable {
    /// A file or folder of the host, whatever path leads to it.
    private struct Object: Hashable {
        var device: UInt64
        var inode: UInt64

        /// `following` is about the last path element only.
        init?(_ path: String, following: Bool) {
            var info = stat()
            guard unsafe (following ? stat(path, &info) : lstat(path, &info)) == 0 else { return nil }
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(info.st_ino)
        }
    }

    private let store: Object
    /// The store directory, the folders it is in, and the links on the way there.
    private let fixed: Set<Object>
    /// The store directory's own name.
    let name: String

    /// Nil when `directory` does not exist or is not below the shared folder `root`.
    init?(root: URL, directory: URL) {
        var lexical = directory.standardizedFileURL
        var resolved = lexical.resolvingSymlinksInPath()
        guard let root = Object(root.path, following: true), let store = Object(resolved.path, following: true),
              store != root else { return nil }
        name = resolved.lastPathComponent
        self.store = store
        var fixed: Set<Object> = []
        while let object = Object(resolved.path, following: true), object != root {
            if resolved.path == "/" { return nil }
            fixed.insert(object)
            resolved.deleteLastPathComponent()
        }
        while lexical.path != "/" {
            if let object = Object(lexical.path, following: false) { fixed.insert(object) }
            lexical.deleteLastPathComponent()
        }
        self.fixed = fixed
    }

    /// Whether `url`, which has no links in it, is the store directory or something in it. `root`
    /// is the shared folder, itself without links.
    func hides(_ url: URL, below root: URL) -> Bool {
        var path = root.path
        for part in url.standardizedFileURL.pathComponents.dropFirst(root.pathComponents.count) {
            path += "/" + part
            guard let object = Object(path, following: true) else { return false }
            if object == store { return true }
        }
        return false
    }

    /// Whether moving or deleting `url` itself would take the store away from where it is looked for.
    func needs(_ url: URL) -> Bool {
        Object(url.path, following: false).map(fixed.contains) ?? false
    }
}

/// Keeps files of this computer, such as the keys of the daemon, out of a shared folder that is
/// around them.
///
/// By path and not by file as ``AFPStoreGuard``: such a file may be created or replaced while the
/// folder is shared.
struct AFPPrivatePaths: Sendable {
    /// Those in the shared folder, or around it. Without symbolic links.
    private let paths: [String]
    /// Their own names.
    let names: Set<String>

    init(_ paths: [String], root: URL) {
        let root = Self.resolved(root)
        self.paths = paths.map { Self.resolved(URL(fileURLWithPath: $0)) }
            .filter { HostPath.isPath($0, in: root) || HostPath.isPath(root, in: $0) }
        names = Set(self.paths.map { URL(fileURLWithPath: $0).lastPathComponent })
    }

    /// In the form in which the volume compares paths.
    private static func resolved(_ url: URL) -> String {
        url.resolvingExistingSymlinks.resolvingSymlinksInPath().path
    }

    /// Whether `url`, which has no links in it, is private or lies in a private folder.
    func hides(_ url: URL) -> Bool {
        guard !paths.isEmpty else { return false }
        let path = url.standardizedFileURL.path
        return paths.contains { HostPath.isPath(path, in: $0) }
    }

    /// Whether moving or deleting `url` itself would take a private file away from its path.
    func needs(_ url: URL) -> Bool {
        guard !paths.isEmpty else { return false }
        let path = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
        return paths.contains { HostPath.isPath($0, in: path) }
    }
}

/// Everything saved for one shared folder, as the volume holds it in memory.
///
/// Handed over whole: dictionaries are copy-on-write, so the volume keeps serving while the store
/// encodes and writes its copy on another queue.
struct AFPVolumeState: Sendable {
    /// Path key → node ID (``LocalFilesystemVolume``).
    var nodeIDs: [[UInt8]: UInt32] = [:]
    var paths: [UInt32: String] = [:]
    var identities: [UInt32: AFPHostIdentity] = [:]
    /// AFP attributes (*Inside AppleTalk, 2nd Ed.* Ch. 13 pp. 13-17, 13-20), by path key.
    var attributes: [[UInt8]: UInt16] = [:]
    /// Backup dates (p. 13-22), by path key.
    var backupDates: [[UInt8]: UInt32] = [:]
    /// Creation dates the host cannot store (p. 13-22), by path key.
    var creationDates: [[UInt8]: UInt32] = [:]
    /// ProDOS info (p. 13-18), by path key.
    var proDOSInfo: [[UInt8]: AFPProDOSInfo] = [:]
    var desktop = AFPDesktopContents()
}

/// One saved file or folder.
struct AFPStoredNode: Sendable, Equatable {
    var nodeID: UInt32
    var path: String
    var identity: AFPHostIdentity
    var attributes: UInt16?
    var backupDate: UInt32?
    var creationDate: UInt32?
    var proDOSInfo: Data?
}

/// The private store of one shared folder.
///
/// Two files in the store directory, named by a hash of the folder's resolved path:
/// - `<hash>.ids`: 24 bytes, written in place and synced *before* any ID it covers is issued.
///   Every ID below its `next` may have been given to a client, so after a crash numbering goes
///   on from there and the unissued rest of the block is skipped. *Inside AppleTalk, 2nd Ed.*
///   Ch. 13 p. 13-15 (each Directory ID is permanent and unique) and the Finder's habit of saving
///   them (pp. 13-11 to 13-12) are why an ID must not come back for something else. This file is also the
///   lock: a second server on the same folder cannot take it.
/// - `<hash>.db`: the nodes and the Desktop database, replaced atomically.
///
/// All methods except ``write(_:)`` and ``finish(_:next:)`` block; call them on a volume's queue.
///
/// Unchecked because each variable is used on one queue only, the volume's or ``queue``, as noted beside it.
public final class AFPVolumeStateStore: @unchecked Sendable {
    /// Why a folder's state cannot be kept.
    enum Failure: Error, CustomStringConvertible {
        case inUse
        case isShared
        case notPrivate(String)
        case system(String, Int32)

        var description: String {
            switch self {
            case .inUse: "another server is sharing the same folder"
            case .isShared: "the shared folder is the one that holds this data"
            case .notPrivate(let path): "\(path) belongs to another user or is not a folder"
            case .system(let call, let code): "\(call) failed: errno \(code)"
            }
        }
    }

    /// Bounds on what is read back and written: a damaged or planted file cannot exhaust memory,
    /// and a huge share cannot fill the disk. Nodes past the limit get new IDs after a restart.
    struct Limits: Sendable {
        var maxNodes = 1_000_000
        var maxFileBytes = 128 * 1024 * 1024
    }

    /// What was found at opening.
    struct Contents {
        var nodes: [AFPStoredNode] = []
        var desktop = AFPDesktopContents()
        /// The first ID that may be issued.
        var nextID: UInt32
        /// The server that wrote the store stopped normally, so it is up to date.
        var stoppedCleanly = false
        /// What was wrong with the old files, for the log.
        var problems: [String] = []
    }

    /// IDs reserved at a time: one small synced write per 16,384 new files. More than 100,000
    /// crashes fit into the ID space.
    static let reservationBlock: UInt32 = 16_384
    /// Numbering stops here. Never reached by counting; a record beyond it is damaged.
    static let maxNodeID: UInt32 = 0xF000_0000
    private static let recordMagic = Array("AFPIDS01".utf8)
    private static let contentsMagic = Array("AFPVOL01".utf8)

    /// Resolved path of the shared folder; prefix it to a volume-relative path.
    let rootPath: String
    private let limits: Limits
    private let directory: String
    private let baseName: String
    private var contentsPath: String { directory + "/" + baseName + ".db" }
    /// `<hash>.ids`, open and locked for as long as the store is in use.
    private let recordFD: Int32
    /// Writes happen here, never on the cooperative pool or the volume's queue.
    private let queue = DispatchQueue(label: "com.codebutler.aftertalk.volume.state", qos: .utility)
    /// The first ID not covered by the record on disk. Only the volume's queue touches it.
    private(set) var reservedEnd: UInt32 = 0
    /// ``finish(_:next:)`` ran, so the files may belong to another server now. Only ``queue`` touches it.
    private var finished = false

    /// The per-user place for volume state, shared by the command line, the daemon and the
    /// desktop app so a folder keeps its IDs whichever of them shares it.
    ///
    /// macOS: `~/Library/Application Support/AfterTalk/Shared Folders`. Linux:
    /// `$XDG_DATA_HOME/aftertalk/shared-folders`, else `~/.local/share/aftertalk/shared-folders`
    /// (XDG Base Directory Specification; a relative `XDG_DATA_HOME` is ignored as it requires).
    public static var defaultDirectory: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("AfterTalk/Shared Folders", isDirectory: true)
        #else
        let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"] ?? ""
        let base = xdg.hasPrefix("/")
            ? URL(fileURLWithPath: xdg, isDirectory: true)
            : home.appendingPathComponent(".local/share", isDirectory: true)
        return base.appendingPathComponent("aftertalk/shared-folders", isDirectory: true)
        #endif
    }

    /// Where numbering starts when the IDs issued before are unknown (a new or lost store, or none
    /// at all): a random place above the reserved 0, 1 and 2 (*Inside AppleTalk, 2nd Ed.* Ch. 13
    /// p. 13-15), so IDs a client may still hold are unlikely to mean something else. Below 2^30
    /// because HFS directory IDs are signed (*Inside Macintosh: Files*, Ch. 2).
    static func freshStart() -> UInt32 { UInt32.random(in: 0x1_0000..<0x4000_0000) }

    /// A random start with none of `used` within 16 million IDs of it, on either side.
    static func freshStart(awayFrom used: [UInt32]) -> UInt32 {
        let distance: UInt32 = 1 << 24
        var start = freshStart()
        // A damaged store might leave no such place, so the search ends.
        for _ in 0..<100 where used.contains(where: { max($0, start) - min($0, start) < distance }) { start = freshStart() }
        return start
    }

    /// Opens, or creates, the store of the folder `root` in `directory`.
    static func open(root: URL, directory: URL, limits: Limits = Limits()) throws -> (store: AFPVolumeStateStore, contents: Contents) {
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        try makePrivate(directory)
        try refuseSharing(rootPath: rootPath, directory: directory)

        // The name says nothing about the folder; the hash is for a fixed-length, valid file name.
        let baseName = MD5Hash.hash(Array(rootPath.utf8)).hex(uppercase: false)
        let recordPath = directory.path + "/" + baseName + ".ids"
        let fd = unsafe Foundation.open(recordPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.system("open \(recordPath)", errno) }
        do {
            // flock(2) is released by the kernel when the process ends, however it ends.
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                throw errno == EWOULDBLOCK ? Failure.inUse : Failure.system("flock", errno)
            }
            _ = fchmod(fd, 0o600)
            let store = AFPVolumeStateStore(
                rootPath: rootPath, limits: limits, directory: directory.path, baseName: baseName, recordFD: fd
            )
            return (store, try store.load())
        } catch {
            close(fd)
            throw error
        }
    }

    private init(rootPath: String, limits: Limits, directory: String, baseName: String, recordFD: Int32) {
        self.rootPath = rootPath
        self.limits = limits
        self.directory = directory
        self.baseName = baseName
        self.recordFD = recordFD
    }

    deinit { close(recordFD) }

    // MARK: - Directory

    /// A store inside the shared folder is hidden from clients (``AFPStoreGuard``), but nothing is
    /// left to share when it is that folder.
    private static func refuseSharing(rootPath: String, directory: URL) throws {
        var root = stat(), store = stat()
        guard unsafe stat(rootPath, &root) == 0 else { throw Failure.system("stat \(rootPath)", errno) }
        guard unsafe stat(directory.path, &store) == 0 else { throw Failure.system("stat \(directory.path)", errno) }
        if root.st_ino == store.st_ino, root.st_dev == store.st_dev { throw Failure.isShared }
    }

    /// Creates the directory with mode 0700, or checks that it is this user's and closes it to others.
    private static func makePrivate(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let fd = unsafe Foundation.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.system("open \(directory.path)", errno) }
        defer { close(fd) }
        var info = stat()
        guard unsafe fstat(fd, &info) == 0 else { throw Failure.system("fstat", errno) }
        guard info.st_uid == geteuid() else { throw Failure.notPrivate(directory.path) }
        if info.st_mode & 0o077 != 0, fchmod(fd, 0o700) != 0 { throw Failure.system("fchmod", errno) }
    }

    // MARK: - ID record

    /// Durably marks every ID below `end` as possibly issued. Nothing below `end` may be issued
    /// before this returns; when it throws, nothing at or above ``reservedEnd`` may be.
    func reserve(upTo end: UInt32) throws {
        try writeRecord(next: end, clean: false)
        reservedEnd = end
    }

    /// Record layout, big-endian: magic (8), next (4), clean stop flag (4), checksum of the first
    /// 16 bytes (8). Smaller than a disk sector, so a power failure leaves the old or the new
    /// one; anything else fails the checksum.
    private func writeRecord(next: UInt32, clean: Bool) throws {
        var bytes = Self.recordMagic
        bytes.appendInteger(next)
        bytes.appendInteger(UInt32(clean ? 1 : 0))
        bytes.appendInteger(Self.checksum(bytes[...]))
        let written = unsafe withRawBytes(bytes) { unsafe pwrite(recordFD, $0.baseAddress, $0.count, 0) }
        guard written == bytes.count else { throw Failure.system("write", written < 0 ? errno : ENOSPC) }
        guard fsync(recordFD) == 0 else { throw Failure.system("fsync", errno) }
    }

    /// The record on disk; nil when it is damaged, `(nil, false)` when there is none yet.
    private func readRecord() -> (next: UInt32?, clean: Bool)? {
        var bytes = [UInt8](repeating: 0, count: 25)
        let count = unsafe withMutableRawBytes(&bytes) { unsafe pread(recordFD, $0.baseAddress, $0.count, 0) }
        if count == 0 { return (nil, false) }
        guard count == 24, bytes.starts(with: Self.recordMagic) else { return nil }
        var reader = StateReader(bytes[8..<24])
        guard let next: UInt32 = reader.integer(), let clean: UInt32 = reader.integer(), let sum: UInt64 = reader.integer(),
              sum == Self.checksum(bytes[..<16]), next > 2, next <= Self.maxNodeID else { return nil }
        return (next, clean == 1)
    }

    // MARK: - Loading

    /// Reads both files, then reserves the first block so IDs can be issued.
    private func load() throws -> Contents {
        let record = readRecord()
        var contents = Contents(nextID: record?.next ?? Self.freshStart())
        if record == nil { contents.problems.append("the ID record is damaged") }
        contents.stoppedCleanly = record?.clean ?? false
        do {
            if let bytes = try readContentsFile() {
                if let decoded = Self.decode(bytes, limits: limits) {
                    contents.nodes = decoded.nodes
                    contents.desktop = decoded.desktop
                } else {
                    contents.problems.append("the saved state is damaged; kept as \(baseName).db.damaged")
                    try setAside()
                }
            }
        } catch Failure.notPrivate(let path) {
            contents.problems.append("\(path) is not a usable file; kept as \(baseName).db.damaged")
            try setAside()
        }
        // With the record lost, or an older copy in its place, more IDs were issued than were
        // saved, and nobody knows how many. Numbering then starts far away from all saved ones.
        let last = contents.nodes.lazy.map(\.nodeID).max() ?? 0
        if record == nil || last >= contents.nextID {
            contents.nextID = Self.freshStart(awayFrom: contents.nodes.map(\.nodeID))
        }
        try reserve(upTo: contents.nextID + Self.reservationBlock)
        return contents
    }

    /// The bytes of `<hash>.db`, or nil if there is none. Throws `notPrivate` for something that
    /// is not a plain file of acceptable size, and `system` when it cannot be read: then the store
    /// is left alone, since it may be intact.
    private func readContentsFile() throws -> [UInt8]? {
        let fd = unsafe Foundation.open(contentsPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            if errno == ELOOP { throw Failure.notPrivate(contentsPath) }
            throw Failure.system("open \(contentsPath)", errno)
        }
        defer { close(fd) }
        var info = stat()
        guard unsafe fstat(fd, &info) == 0 else { throw Failure.system("fstat", errno) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= limits.maxFileBytes else {
            throw Failure.notPrivate(contentsPath)
        }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        var filled = 0
        while filled < bytes.count {
            let count = unsafe withMutableRawBytes(&bytes) { unsafe read(fd, $0.baseAddress! + filled, $0.count - filled) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw Failure.system("read", errno) }
            if count == 0 { break }
            filled += count
        }
        return Array(bytes.prefix(filled))
    }

    /// Keeps a file that cannot be used, for whoever wants to look at it. One is kept.
    private func setAside() throws {
        guard unsafe rename(contentsPath, contentsPath + ".damaged") == 0 else { throw Failure.system("rename", errno) }
    }

    // MARK: - Saving

    /// Replaces the saved state; returns how long it took. Runs on the store's queue, so writes
    /// happen in the order they were asked for. A save that comes after ``finish(_:next:)`` is
    /// older than what that saved, and does nothing.
    func write(_ state: AFPVolumeState) async throws -> Duration {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Duration, any Error>) in
            queue.async { done.resume(with: Result { self.finished ? .zero : try self.writeContents(state) }) }
        }
    }

    /// The last save of a normal stop: the state, then the exact next ID, so the unused rest of
    /// the block is not lost. If the state cannot be saved the record stays as after a crash.
    ///
    /// Either way another server can open the store as soon as this returns. The lock is given up
    /// here and not left to `deinit`: the block below still holds the store when the caller goes
    /// on, and on a busy machine the next server came first and found the store in use.
    func finish(_ state: AFPVolumeState, next: UInt32) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            queue.async {
                let result = Result {
                    _ = try self.writeContents(state)
                    try self.writeRecord(next: next, clean: true)
                }
                self.finished = true
                _ = flock(self.recordFD, LOCK_UN)
                done.resume(with: result)
            }
        }
    }

    /// Writes a new file beside the old one, syncs it and renames it over: a crash at any point
    /// leaves one complete file.
    private func writeContents(_ state: AFPVolumeState) throws -> Duration {
        let started = ContinuousClock.now
        let bytes = Self.encode(state, limits: limits)
        let temporary = contentsPath + ".new"
        _ = unsafe unlink(temporary)
        let fd = unsafe Foundation.open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.system("open \(temporary)", errno) }
        do {
            defer { close(fd) }
            var offset = 0
            while offset < bytes.count {
                let count = unsafe withRawBytes(bytes) {
                    unsafe Foundation.write(fd, $0.baseAddress! + offset, $0.count - offset)
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure.system("write", count < 0 ? errno : ENOSPC) }
                offset += count
            }
            guard fsync(fd) == 0 else { throw Failure.system("fsync", errno) }
        } catch {
            _ = unsafe unlink(temporary)
            throw error
        }
        guard unsafe rename(temporary, contentsPath) == 0 else {
            let code = errno
            _ = unsafe unlink(temporary)
            throw Failure.system("rename", code)
        }
        // Make the rename itself durable. If this fails the old file may come back after a power
        // failure, which the identities and the ID record already allow for.
        let directoryFD = unsafe Foundation.open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if directoryFD >= 0 {
            _ = fsync(directoryFD)
            close(directoryFD)
        }
        return ContinuousClock.now - started
    }

    // MARK: - Format

    private static let hasAttributes: UInt8 = 1, hasBackupDate: UInt8 = 2, hasProDOSInfo: UInt8 = 4,
        hasCreationDate: UInt8 = 8

    /// Layout of `<hash>.db`, big-endian: magic (8); node, icon, APPL and comment counts (4 each);
    /// then the records; then a checksum of all before it (8). A node is ID (4), flags (1), kind
    /// (1), inode (8), creation time (8), path length (2), path in UTF-8, then attributes (2),
    /// backup date (4) and ProDOS info (6) as the flags say.
    static func encode(_ state: AFPVolumeState, limits: Limits) -> [UInt8] {
        var bytes = contentsMagic
        bytes.reserveCapacity(min(limits.maxFileBytes, 64 + state.nodeIDs.count * 80))
        bytes.append(contentsOf: [UInt8](repeating: 0, count: 16)) // counts, filled in below
        var count: UInt32 = 0

        func append(_ key: [UInt8], _ nodeID: UInt32) {
            guard count < limits.maxNodes, let path = state.paths[nodeID],
                  let identity = state.identities[nodeID] ?? (nodeID == 2 ? AFPHostIdentity(inode: 0, created: 0, kind: 4) : nil),
                  path.utf8.count <= Int(UInt16.max), bytes.count + path.utf8.count + 64 <= limits.maxFileBytes else { return }
            let attributes = state.attributes[key], backupDate = state.backupDates[key]
            let creationDate = state.creationDates[key]
            let proDOSInfo = state.proDOSInfo[key]?.wireData
            bytes.appendInteger(nodeID)
            bytes.append((attributes == nil ? 0 : hasAttributes) | (backupDate == nil ? 0 : hasBackupDate)
                | (proDOSInfo == nil ? 0 : hasProDOSInfo) | (creationDate == nil ? 0 : hasCreationDate))
            bytes.append(identity.kind)
            bytes.appendInteger(identity.inode)
            bytes.appendInteger(identity.created)
            bytes.appendInteger(UInt16(path.utf8.count))
            bytes.append(contentsOf: path.utf8)
            if let attributes { bytes.appendInteger(attributes) }
            if let backupDate { bytes.appendInteger(backupDate) }
            if let proDOSInfo { bytes.append(contentsOf: proDOSInfo) }
            if let creationDate { bytes.appendInteger(creationDate) }
            count += 1
        }
        if state.nodeIDs.count <= limits.maxNodes {
            for (key, nodeID) in state.nodeIDs { append(key, nodeID) }
        } else {
            // Too many for the file: folders (the IDs clients keep) and set values come first.
            func matters(_ key: [UInt8], _ nodeID: UInt32) -> Bool {
                nodeID == 2 || state.identities[nodeID]?.kind == 4 || state.desktop.comments[nodeID] != nil
                    || state.attributes[key] != nil || state.backupDates[key] != nil || state.proDOSInfo[key] != nil
                    || state.creationDates[key] != nil
            }
            for (key, nodeID) in state.nodeIDs where matters(key, nodeID) { append(key, nodeID) }
            for (key, nodeID) in state.nodeIDs where !matters(key, nodeID) { append(key, nodeID) }
        }

        for icon in state.desktop.icons {
            bytes.appendInteger(icon.creator)
            bytes.appendInteger(icon.fileType)
            bytes.append(icon.iconType)
            bytes.appendInteger(icon.icon.tag)
            bytes.appendBlock(icon.icon.bitmap)
        }
        for appl in state.desktop.appls {
            bytes.appendInteger(appl.creator)
            bytes.appendInteger(appl.mapping.directoryID)
            bytes.appendInteger(appl.mapping.tag)
            bytes.appendBlock(appl.mapping.name.utf8)
        }
        for (nodeID, comment) in state.desktop.comments {
            bytes.appendInteger(nodeID)
            bytes.appendBlock(comment)
        }
        var counts: [UInt8] = []
        counts.appendInteger(count)
        counts.appendInteger(UInt32(state.desktop.icons.count))
        counts.appendInteger(UInt32(state.desktop.appls.count))
        counts.appendInteger(UInt32(state.desktop.comments.count))
        bytes.replaceSubrange(8..<24, with: counts)
        bytes.appendInteger(checksum(bytes[...]))
        return bytes
    }

    /// The inverse of ``encode(_:limits:)``; nil unless every byte is as that writes it. The
    /// checksum finds damage, the checks after it keep a planted file from doing harm: no reserved
    /// or repeated ID, no path that leaves the share.
    static func decode(_ bytes: [UInt8], limits: Limits) -> (nodes: [AFPStoredNode], desktop: AFPDesktopContents)? {
        guard bytes.count >= 32, bytes.starts(with: contentsMagic) else { return nil }
        var trailer = StateReader(bytes[(bytes.count - 8)...])
        guard let sum: UInt64 = trailer.integer(), sum == checksum(bytes[..<(bytes.count - 8)]) else { return nil }
        var reader = StateReader(bytes[8..<(bytes.count - 8)])
        guard let nodeCount: UInt32 = reader.integer(), let iconCount: UInt32 = reader.integer(),
              let applCount: UInt32 = reader.integer(), let commentCount: UInt32 = reader.integer(),
              nodeCount <= limits.maxNodes else { return nil }

        var nodes: [AFPStoredNode] = []
        var seen: Set<UInt32> = []
        for _ in 0..<nodeCount {
            guard let nodeID: UInt32 = reader.integer(), let flags = reader.byte(), let kind = reader.byte(),
                  let inode: UInt64 = reader.integer(), let created: Int64 = reader.integer(),
                  let path = reader.string(), nodeID >= 2, nodeID < maxNodeID, seen.insert(nodeID).inserted,
                  nodeID == 2 ? path.isEmpty : isPlainRelativePath(path) else { return nil }
            var node = AFPStoredNode(
                nodeID: nodeID, path: path, identity: AFPHostIdentity(inode: inode, created: created, kind: kind)
            )
            if flags & hasAttributes != 0 {
                guard let value: UInt16 = reader.integer() else { return nil }
                node.attributes = value
            }
            if flags & hasBackupDate != 0 {
                guard let value: UInt32 = reader.integer() else { return nil }
                node.backupDate = value
            }
            if flags & hasProDOSInfo != 0 {
                guard let value = reader.take(AFPProDOSInfo.wireLength) else { return nil }
                node.proDOSInfo = Data(value)
            }
            if flags & hasCreationDate != 0 {
                guard let value: UInt32 = reader.integer() else { return nil }
                node.creationDate = value
            }
            nodes.append(node)
        }

        // `InMemoryDesktopDatabase` applies its own limits when it takes these.
        var desktop = AFPDesktopContents()
        for _ in 0..<iconCount {
            guard let creator: UInt32 = reader.integer(), let fileType: UInt32 = reader.integer(),
                  let iconType = reader.byte(), let tag: UInt32 = reader.integer(), let bitmap = reader.block() else { return nil }
            desktop.icons.append((creator, fileType, iconType, AFPDesktopIcon(tag: tag, bitmap: Data(bitmap))))
        }
        for _ in 0..<applCount {
            guard let creator: UInt32 = reader.integer(), let directoryID: UInt32 = reader.integer(),
                  let tag: UInt32 = reader.integer(), let name = reader.string() else { return nil }
            desktop.appls.append((creator, AFPApplMapping(directoryID: directoryID, name: name, tag: tag)))
        }
        for _ in 0..<commentCount {
            guard let nodeID: UInt32 = reader.integer(), let comment = reader.block() else { return nil }
            desktop.comments[nodeID] = Data(comment)
        }
        return reader.isAtEnd ? (nodes, desktop) : nil
    }

    private static func isPlainRelativePath(_ path: String) -> Bool {
        !path.utf8.contains(0) && path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) }
    }

    /// FNV-1a, 64 bit: finds torn and damaged files. It is not a defence against someone who can
    /// write into the private directory; ``decode(_:limits:)`` checks every field for that.
    static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return hash
    }
}

/// Reads the store's fields; nil past the end.
private struct StateReader {
    private var rest: ArraySlice<UInt8>

    init(_ bytes: ArraySlice<UInt8>) { rest = bytes }

    var isAtEnd: Bool { rest.isEmpty }

    mutating func byte() -> UInt8? { rest.popFirst() }

    mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
        guard rest.count >= count else { return nil }
        defer { rest = rest.dropFirst(count) }
        return rest.prefix(count)
    }

    mutating func integer<T: FixedWidthInteger>() -> T? {
        take(T.bitWidth / 8)?.reduce(T.zero) { $0 << 8 | T(truncatingIfNeeded: $1) }
    }

    /// A 2-byte length and that many bytes.
    mutating func block() -> ArraySlice<UInt8>? {
        guard let count: UInt16 = integer() else { return nil }
        return take(Int(count))
    }

    /// A block of valid UTF-8.
    mutating func string() -> String? {
        block().flatMap { String(validating: $0, as: UTF8.self) }
    }
}

extension [UInt8] {
    fileprivate mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        for shift in stride(from: T.bitWidth - 8, through: 0, by: -8) {
            append(UInt8(truncatingIfNeeded: value >> T(shift)))
        }
    }

    /// A 2-byte length and the bytes. Everything stored this way is far shorter than 64 KB (icons
    /// at most 1024 bytes, comments 199, names 255 characters).
    fileprivate mutating func appendBlock(_ content: some Collection<UInt8>) {
        let content = content.prefix(Int(UInt16.max))
        appendInteger(UInt16(content.count))
        append(contentsOf: content)
    }
}
#endif
