// SMBSession.swift
// SMBServer
//
// Manages SMB2 sessions and their associated resources

import Foundation

/// Represents an authenticated SMB2 session
public actor SMBSession {
    /// Unique session ID assigned by server
    public let sessionId: UInt64

    /// Session flags (guest, anonymous, etc.)
    public var flags: SMB2SessionFlags

    /// Active tree connections for this session
    private var treeConnections: [UInt32: SMBTreeConnection] = [:]

    /// Next tree ID to assign
    private var nextTreeId: UInt32 = 1

    /// Creation time
    public let createdAt: Date

    /// Last activity time
    public var lastActivityAt: Date

    public init(sessionId: UInt64, flags: SMB2SessionFlags = .isGuest) {
        self.sessionId = sessionId
        self.flags = flags
        self.createdAt = Date()
        self.lastActivityAt = Date()
    }

    // MARK: - Tree Connections

    /// Add a new tree connection
    public func addTreeConnection(shareName: String) -> SMBTreeConnection {
        let treeId = nextTreeId
        nextTreeId += 1

        let connection = SMBTreeConnection(
            treeId: treeId,
            shareName: shareName,
            sessionId: sessionId
        )
        treeConnections[treeId] = connection
        lastActivityAt = Date()
        return connection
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
    public func addOpenFile(path: String, streamName: String? = nil, isDirectory: Bool, isPipe: Bool = false) -> SMBOpenFile {
        let id = fileIdCounter.next()
        let fileId = SMB2FileId(persistent: id, volatile: id)

        let openFile = SMBOpenFile(
            fileId: fileId,
            path: path,
            streamName: streamName,
            isDirectory: isDirectory,
            treeId: treeId,
            isPipe: isPipe
        )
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

    /// Get all open files
    public func allOpenFiles() -> [SMBOpenFile] {
        return openFiles.values
    }

    /// Number of open files
    public var openFileCount: Int {
        return openFiles.count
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

    /// Creation time
    public let openedAt: Date

    /// Directory enumeration state (for QUERY_DIRECTORY)
    private let _enumerationIndex = LockedValue<Int>(0)
    private let _enumerationPattern = LockedValue<String?>(nil)

    /// Pipe response data (for named pipes)
    private let _pipeData = LockedValue<Data?>(nil)

    /// Delete-on-close flag (for FileDispositionInformation)
    private let _deleteOnClose = LockedValue<Bool>(false)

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

    public init(fileId: SMB2FileId, path: String, streamName: String? = nil, isDirectory: Bool, treeId: UInt32, isPipe: Bool = false) {
        self.fileId = fileId
        self.path = path
        self.streamName = streamName
        self.isDirectory = isDirectory
        self.isPipe = isPipe
        self.treeId = treeId
        self.openedAt = Date()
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
}
