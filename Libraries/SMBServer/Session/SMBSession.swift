// SMBSession.swift
// SMBServer
//
// Manages SMB2 sessions and their associated resources

import Foundation

/// Lifecycle state of an SMB2 session (per MS-SMB2 Section 3.3.1.8)
public enum SMBSessionState: Sendable, Equatable {
    /// Session setup handshake (e.g. NTLMSSP_CHALLENGE sent) is still in progress
    case inProgress
    /// Session is fully authenticated and usable for TREE_CONNECT and file commands
    case valid
    /// Session has expired or been logged off
    case expired
}

/// Represents an authenticated SMB2 session
public actor SMBSession {
    /// Unique session ID assigned by server
    public let sessionId: UInt64

    /// Session flags (guest, anonymous, etc.)
    public var flags: SMB2SessionFlags

    /// Current session lifecycle state
    public private(set) var state: SMBSessionState

    /// Pending NTLMSSP 8-byte server challenge while `state == .inProgress`
    public private(set) var pendingChallenge: Data?

    /// Authenticated username (nil for guest/anonymous)
    public private(set) var username: String?

    /// Active tree connections for this session
    private var treeConnections: [UInt32: SMBTreeConnection] = [:]

    /// Next tree ID to assign
    private var nextTreeId: UInt32 = 1

    /// Creation time
    public let createdAt: Date

    /// Last activity time
    public var lastActivityAt: Date

    public init(
        sessionId: UInt64,
        flags: SMB2SessionFlags = .isGuest,
        state: SMBSessionState = .valid,
        pendingChallenge: Data? = nil
    ) {
        self.sessionId = sessionId
        self.flags = flags
        self.state = state
        self.pendingChallenge = pendingChallenge
        self.createdAt = Date()
        self.lastActivityAt = Date()
    }

    /// Whether this session has completed authentication and is valid for commands
    public var isValid: Bool {
        state == .valid
    }

    /// Set a pending NTLMSSP challenge for an in-progress session
    public func setPendingChallenge(_ challenge: Data?) {
        self.pendingChallenge = challenge
        self.lastActivityAt = Date()
    }

    /// Mark the session as authenticated and clear any pending challenge
    public func markValid(flags: SMB2SessionFlags, username: String? = nil) {
        self.flags = flags
        self.username = username
        self.pendingChallenge = nil
        self.state = .valid
        self.lastActivityAt = Date()
    }

    /// Mark the session expired/logged off
    public func markExpired() {
        self.pendingChallenge = nil
        self.state = .expired
        self.lastActivityAt = Date()
    }

    // MARK: - Tree Connections

    /// Add a new tree connection
    public func addTreeConnection(
        shareName: String,
        shareType: SMB2ShareType = .disk,
        maximalAccess: UInt32 = 0x001F01FF
    ) -> SMBTreeConnection {
        let treeId = nextTreeId
        nextTreeId += 1

        let connection = SMBTreeConnection(
            treeId: treeId,
            shareName: shareName,
            sessionId: sessionId,
            shareType: shareType,
            maximalAccess: maximalAccess
        )
        treeConnections[treeId] = connection
        lastActivityAt = Date()
        return connection
    }

    /// Remove and return all tree connections (used on LOGOFF / disconnect)
    public func removeAllTreeConnections() -> [SMBTreeConnection] {
        let all = Array(treeConnections.values)
        treeConnections.removeAll()
        lastActivityAt = Date()
        return all
    }

    /// Get a tree connection by ID
    public func getTreeConnection(_ treeId: UInt32) -> SMBTreeConnection? {
        lastActivityAt = Date()
        return treeConnections[treeId]
    }

    /// Remove a tree connection
    public func removeTreeConnection(_ treeId: UInt32) -> SMBTreeConnection? {
        lastActivityAt = Date()
        return treeConnections.removeValue(forKey: treeId)
    }

    /// Get all tree connections
    public func allTreeConnections() -> [SMBTreeConnection] {
        return Array(treeConnections.values)
    }

    /// Number of active tree connections
    public var treeConnectionCount: Int {
        return treeConnections.count
    }

    /// Update activity timestamp
    public func touch() {
        lastActivityAt = Date()
    }
}

/// Represents a tree connection (mounted share)
public final class SMBTreeConnection: Sendable {
    /// Unique tree ID within the session
    public let treeId: UInt32

    /// Name of the share
    public let shareName: String

    /// Parent session ID
    public let sessionId: UInt64

    /// Share type
    public let shareType: SMB2ShareType

    /// Share capabilities
    public let capabilities: SMB2ShareCapabilities

    /// Maximal access rights
    public let maximalAccess: UInt32

    /// Open files in this tree connection
    private let openFiles = LockedDictionary<SMB2FileId, SMBOpenFile>()

    /// Next file ID counter
    private let fileIdCounter = LockedCounter()

    public init(
        treeId: UInt32,
        shareName: String,
        sessionId: UInt64,
        shareType: SMB2ShareType = .disk,
        capabilities: SMB2ShareCapabilities = [],
        maximalAccess: UInt32 = 0x001F01FF
    ) {
        self.treeId = treeId
        self.shareName = shareName
        self.sessionId = sessionId
        self.shareType = shareType
        self.capabilities = capabilities
        self.maximalAccess = maximalAccess
    }

    // MARK: - Open Files

    /// Add an open file and assign a file ID
    public func addOpenFile(
        path: String,
        streamName: String? = nil,
        isDirectory: Bool,
        isPipe: Bool = false,
        oplockLevel: UInt8 = 0,
        desiredAccess: UInt32 = 0x001F01FF
    ) -> SMBOpenFile {
        let id = fileIdCounter.next()
        let fileId = SMB2FileId(persistent: id, volatile: id)

        let openFile = SMBOpenFile(
            fileId: fileId,
            path: path,
            streamName: streamName,
            isDirectory: isDirectory,
            treeId: treeId,
            isPipe: isPipe,
            desiredAccess: desiredAccess
        )
        openFile.oplockLevel = oplockLevel
        openFiles[fileId] = openFile
        return openFile
    }

    /// Get an open file by ID
    public func getOpenFile(_ fileId: SMB2FileId) -> SMBOpenFile? {
        return openFiles[fileId]
    }

    /// Remove an open file
    public func removeOpenFile(_ fileId: SMB2FileId) -> SMBOpenFile? {
        return openFiles.removeValue(forKey: fileId)
    }

    /// Remove and return all open files (used on tree disconnect / connection close)
    public func removeAllOpenFiles() -> [SMBOpenFile] {
        return openFiles.removeAll()
    }

    /// Get all open files
    public func allOpenFiles() -> [SMBOpenFile] {
        return openFiles.values
    }

    /// Number of open files
    public var openFileCount: Int {
        return openFiles.count
    }
}

/// Represents a byte-range lock on a file
public struct ByteRangeLock: Sendable, Equatable {
    /// Starting offset of the locked range
    public let offset: UInt64

    /// Length of the locked range
    public let length: UInt64

    /// Whether this is a shared (read) lock (false = exclusive/write lock)
    public let isShared: Bool

    /// Session that owns this lock
    public let sessionId: UInt64

    public init(offset: UInt64, length: UInt64, isShared: Bool, sessionId: UInt64) {
        self.offset = offset
        self.length = length
        self.isShared = isShared
        self.sessionId = sessionId
    }

    /// Check if this lock overlaps with a given range (overflow-safe)
    public func overlaps(offset: UInt64, length: UInt64) -> Bool {
        // Zero-length lock extends to UInt64.max; saturating add prevents overflow traps on large offset+length
        let selfEnd: UInt64
        if self.length == 0 {
            selfEnd = UInt64.max
        } else {
            let (sum, overflow) = self.offset.addingReportingOverflow(self.length)
            selfEnd = overflow ? UInt64.max : sum
        }

        let otherEnd: UInt64
        if length == 0 {
            otherEnd = UInt64.max
        } else {
            let (sum, overflow) = offset.addingReportingOverflow(length)
            otherEnd = overflow ? UInt64.max : sum
        }

        return self.offset < otherEnd && offset < selfEnd
    }

    /// Check if this lock conflicts with a requested lock
    public func conflicts(with request: ByteRangeLock) -> Bool {
        // No conflict if ranges don't overlap
        guard overlaps(offset: request.offset, length: request.length) else {
            return false
        }

        // Same session can always upgrade/modify its own locks
        if sessionId == request.sessionId {
            return false
        }

        // Shared locks don't conflict with each other
        if isShared && request.isShared {
            return false
        }

        // Any other overlapping combination conflicts
        return true
    }
}

/// Represents an open file or directory
public final class SMBOpenFile: Sendable {
    /// File ID assigned by server
    public let fileId: SMB2FileId

    /// Path relative to share root
    public let path: String

    /// Alternate data stream name (nil for data fork, "AFP_Resource" for resource fork)
    public let streamName: String?

    /// Whether this is a directory
    public let isDirectory: Bool

    /// Whether this is a named pipe
    public let isPipe: Bool

    /// Parent tree ID
    public let treeId: UInt32

    /// Access mask granted when this handle was opened
    public let desiredAccess: UInt32

    /// Creation time
    public let openedAt: Date

    /// Directory enumeration state (for QUERY_DIRECTORY)
    private let _enumerationIndex = LockedValue<Int>(0)
    private let _enumerationPattern = LockedValue<String?>(nil)

    /// Pipe response data (for named pipes)
    private let _pipeData = LockedValue<Data?>(nil)

    /// Delete-on-close flag (for FileDispositionInformation)
    private let _deleteOnClose = LockedValue<Bool>(false)

    /// Byte-range locks held on this file
    private let _locks = LockedValue<[ByteRangeLock]>([])

    /// Current oplock level granted for this file (MS-SMB2 Section 2.2.14)
    /// 0x00 = None, 0x01 = Level II, 0x08 = Exclusive, 0x09 = Batch
    private let _oplockLevel = LockedValue<UInt8>(0)

    public var enumerationIndex: Int {
        get { _enumerationIndex.value }
        set { _enumerationIndex.value = newValue }
    }

    public var enumerationPattern: String? {
        get { _enumerationPattern.value }
        set { _enumerationPattern.value = newValue }
    }

    public var pipeData: Data? {
        get { _pipeData.value }
        set { _pipeData.value = newValue }
    }

    public var deleteOnClose: Bool {
        get { _deleteOnClose.value }
        set { _deleteOnClose.value = newValue }
    }

    /// Current locks on this file
    public var locks: [ByteRangeLock] {
        get { _locks.value }
    }

    /// Current oplock level (0x00=None, 0x01=LevelII, 0x08=Exclusive, 0x09=Batch)
    public var oplockLevel: UInt8 {
        get { _oplockLevel.value }
        set { _oplockLevel.value = newValue }
    }

    public init(
        fileId: SMB2FileId,
        path: String,
        streamName: String? = nil,
        isDirectory: Bool,
        treeId: UInt32,
        isPipe: Bool = false,
        desiredAccess: UInt32 = 0x001F01FF
    ) {
        self.fileId = fileId
        self.path = path
        self.streamName = streamName
        self.isDirectory = isDirectory
        self.isPipe = isPipe
        self.treeId = treeId
        self.desiredAccess = desiredAccess
        self.openedAt = Date()
    }

    /// Attempt to acquire a lock atomically. Returns nil on success, or the conflicting lock on failure.
    public func acquireLock(_ lock: ByteRangeLock) -> ByteRangeLock? {
        return _locks.withLock { currentLocks in
            for existingLock in currentLocks {
                if existingLock.conflicts(with: lock) {
                    return existingLock
                }
            }
            currentLocks.append(lock)
            return nil
        }
    }

    /// Release a lock atomically. Returns true if a matching lock was found and released.
    public func releaseLock(offset: UInt64, length: UInt64, sessionId: UInt64) -> Bool {
        return _locks.withLock { currentLocks in
            let originalCount = currentLocks.count
            currentLocks.removeAll { lock in
                lock.offset == offset && lock.length == length && lock.sessionId == sessionId
            }
            return currentLocks.count < originalCount
        }
    }

    /// Release all locks held by a specific session atomically (used when session disconnects)
    public func releaseAllLocks(forSession sessionId: UInt64) {
        _locks.withLock { currentLocks in
            currentLocks.removeAll { $0.sessionId == sessionId }
        }
    }

    /// Check if a read operation is allowed for the given range and session
    public func canRead(offset: UInt64, length: UInt64, sessionId: UInt64) -> Bool {
        let currentLocks = _locks.value

        for lock in currentLocks {
            // Skip if ranges don't overlap
            guard lock.overlaps(offset: offset, length: length) else {
                continue
            }

            // Same session can always read
            if lock.sessionId == sessionId {
                continue
            }

            // Can read if the lock is shared
            if lock.isShared {
                continue
            }

            // Exclusive lock by another session blocks read
            return false
        }

        return true
    }

    /// Check if a write operation is allowed for the given range and session
    public func canWrite(offset: UInt64, length: UInt64, sessionId: UInt64) -> Bool {
        let currentLocks = _locks.value

        for lock in currentLocks {
            // Skip if ranges don't overlap
            guard lock.overlaps(offset: offset, length: length) else {
                continue
            }

            // Same session can always write
            if lock.sessionId == sessionId {
                continue
            }

            // Any lock by another session blocks write
            return false
        }

        return true
    }
}

// MARK: - Thread-Safe Helpers

/// Thread-safe counter
/// Note: @unchecked Sendable because we use NSLock for synchronization
final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func next() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

/// Thread-safe dictionary
/// Note: @unchecked Sendable because we use NSLock for synchronization
final class LockedDictionary<Key: Hashable, Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var dictionary: [Key: Value] = [:]

    subscript(key: Key) -> Value? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return dictionary[key]
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            dictionary[key] = newValue
        }
    }

    func removeValue(forKey key: Key) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return dictionary.removeValue(forKey: key)
    }

    func removeAll() -> [Value] {
        lock.lock()
        defer { lock.unlock() }
        let all = Array(dictionary.values)
        dictionary.removeAll()
        return all
    }

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return Array(dictionary.values)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return dictionary.count
    }
}

/// Thread-safe value wrapper
/// Note: @unchecked Sendable because we use NSLock for synchronization
final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _value = newValue
        }
    }

    func withLock<R>(_ body: (inout T) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&_value)
    }
}
