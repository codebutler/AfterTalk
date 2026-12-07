// WebDAVLockManager.swift
// WebDAVServer
//
// RFC 4918 compliant lock management with injectable clock, path binding, and descendant checks

import Foundation

/// Represents a WebDAV lock
struct WebDAVLock: Sendable {
    let token: String
    let path: String
    let owner: String?
    let depth: LockDepth
    let scope: LockScope
    let type: LockType
    let timeout: TimeInterval
    let createdAt: Date

    enum LockDepth: Sendable {
        case zero
        case infinity
    }

    enum LockScope: Sendable {
        case exclusive
        case shared
    }

    enum LockType: Sendable {
        case write
    }

    func isExpired(at now: Date) -> Bool {
        now.timeIntervalSince(createdAt) > timeout
    }

    var isExpired: Bool {
        isExpired(at: Date())
    }

    var expiresAt: Date {
        createdAt.addingTimeInterval(timeout)
    }

    func remainingSeconds(at now: Date) -> Int {
        max(0, Int(timeout - now.timeIntervalSince(createdAt)))
    }

    var remainingSeconds: Int {
        remainingSeconds(at: Date())
    }

    /// Returns whether this lock covers the given normalized path
    func covers(normalizedPath target: String) -> Bool {
        if target.caseInsensitiveCompare(path) == .orderedSame {
            return true
        }
        guard depth == .infinity else { return false }
        let prefix = path == "/" ? "/" : path + "/"
        return target.lowercased().hasPrefix(prefix.lowercased())
    }
}

/// Manages WebDAV locks with RFC 4918 semantics
actor WebDAVLockManager {
    private var locks: [String: WebDAVLock] = [:]  // token -> lock
    private var pathToTokens: [String: Set<String>] = [:]  // lowercase normalized path -> tokens

    /// Default lock timeout (1 hour)
    private let defaultTimeout: TimeInterval = 3600

    /// Maximum lock timeout (24 hours)
    private let maxTimeout: TimeInterval = 86400

    /// Maximum concurrent locks to prevent lock-table exhaustion DoS
    private let maxLocks: Int

    /// Injectable clock for deterministic testing
    private let now: @Sendable () -> Date

    init(maxLocks: Int = 10_000, now: @escaping @Sendable () -> Date = Date.init) {
        self.maxLocks = max(1, maxLocks)
        self.now = now
    }

    // MARK: - Lock Operations

    /// Create a new lock on a resource
    func createLock(
        path: String,
        owner: String?,
        depth: WebDAVLock.LockDepth,
        scope: WebDAVLock.LockScope,
        timeout: TimeInterval?
    ) throws -> WebDAVLock {
        let current = now()
        cleanupExpiredLocks(at: current)

        let normalizedPath = normalizePath(path)

        if let conflict = findConflictingLock(path: normalizedPath, scope: scope, depth: depth, at: current) {
            throw LockError.conflict(existingPath: conflict.path, existingToken: conflict.token)
        }

        guard locks.count < maxLocks else {
            throw LockError.capacityExceeded
        }

        let token = "opaquelocktoken:\(UUID().uuidString)"
        let clampedTimeout = max(1, min(timeout ?? defaultTimeout, maxTimeout))

        let lock = WebDAVLock(
            token: token,
            path: normalizedPath,
            owner: owner,
            depth: depth,
            scope: scope,
            type: .write,
            timeout: clampedTimeout,
            createdAt: current
        )

        locks[token] = lock
        pathToTokens[pathKey(normalizedPath), default: []].insert(token)

        return lock
    }

    /// Refresh an existing lock (verifies path binding when `path` is provided)
    func refreshLock(token: String, path: String? = nil, timeout: TimeInterval?) throws -> WebDAVLock {
        let current = now()
        cleanupExpiredLocks(at: current)

        guard let existingLock = locks[token] else {
            throw LockError.notFound
        }

        if let reqPath = path {
            let normalizedReq = normalizePath(reqPath)
            guard existingLock.covers(normalizedPath: normalizedReq) else {
                throw LockError.pathMismatch
            }
        }

        let clampedTimeout = max(1, min(timeout ?? defaultTimeout, maxTimeout))

        let refreshedLock = WebDAVLock(
            token: existingLock.token,
            path: existingLock.path,
            owner: existingLock.owner,
            depth: existingLock.depth,
            scope: existingLock.scope,
            type: existingLock.type,
            timeout: clampedTimeout,
            createdAt: current
        )

        locks[token] = refreshedLock
        return refreshedLock
    }

    /// Remove a lock (verifies path binding when `path` is provided)
    func unlock(token: String, path: String? = nil) throws {
        let current = now()
        cleanupExpiredLocks(at: current)

        guard let lock = locks[token] else {
            throw LockError.notFound
        }

        if let reqPath = path {
            let normalizedReq = normalizePath(reqPath)
            guard lock.covers(normalizedPath: normalizedReq) else {
                throw LockError.pathMismatch
            }
        }

        locks.removeValue(forKey: token)
        let key = pathKey(lock.path)
        pathToTokens[key]?.remove(token)
        if pathToTokens[key]?.isEmpty == true {
            pathToTokens.removeValue(forKey: key)
        }
    }

    /// Check if a path (and optionally its descendants for DELETE/MOVE) is locked
    func checkLockAccess(
        path: String,
        submittedTokens: Set<String>,
        includeDescendants: Bool = false
    ) -> LockAccessResult {
        let current = now()
        cleanupExpiredLocks(at: current)

        let normalizedPath = normalizePath(path)
        var affectingLocks = findLocksAffecting(path: normalizedPath, at: current)

        if includeDescendants {
            let descendantLocks = findDescendantLocks(under: normalizedPath, at: current)
            for lock in descendantLocks where !affectingLocks.contains(where: { $0.token == lock.token }) {
                affectingLocks.append(lock)
            }
        }

        if affectingLocks.isEmpty {
            return .unlocked
        }

        // Group locks by their normalized lock root path per RFC 4918 §6.1:
        // - Exclusive locks must have their exact token submitted.
        // - Shared locks on a given path are satisfied if ANY ONE shared lock token
        //   on that path is submitted.
        var locksByPath: [String: [WebDAVLock]] = [:]
        var orderedKeys: [String] = []
        for lock in affectingLocks {
            let key = pathKey(lock.path)
            if locksByPath[key] == nil {
                orderedKeys.append(key)
            }
            locksByPath[key, default: []].append(lock)
        }

        var unsatisfied: [WebDAVLock] = []
        var firstMatchedLock: WebDAVLock?

        for key in orderedKeys {
            guard let group = locksByPath[key] else { continue }
            let exclusiveLocks = group.filter { $0.scope == .exclusive }
            if !exclusiveLocks.isEmpty {
                for lock in exclusiveLocks {
                    if submittedTokens.contains(lock.token) {
                        if firstMatchedLock == nil { firstMatchedLock = lock }
                    } else {
                        unsatisfied.append(lock)
                    }
                }
            } else {
                // All locks in this group are shared locks — any one submitted token satisfies the group
                if let matched = group.first(where: { submittedTokens.contains($0.token) }) {
                    if firstMatchedLock == nil { firstMatchedLock = matched }
                } else {
                    unsatisfied.append(contentsOf: group)
                }
            }
        }

        if unsatisfied.isEmpty, let matched = firstMatchedLock {
            return .accessGranted(lock: matched)
        }

        return .locked(locks: unsatisfied)
    }

    /// Get all active locks on a specific path (for lockdiscovery)
    func getLocksOnPath(path: String) -> [WebDAVLock] {
        let current = now()
        cleanupExpiredLocks(at: current)
        let normalizedPath = normalizePath(path)
        return findLocksAffecting(path: normalizedPath, at: current)
    }

    /// Get lock by token
    func getLock(token: String) -> WebDAVLock? {
        let current = now()
        cleanupExpiredLocks(at: current)
        return locks[token]
    }

    /// Remove all locks covering a deleted path or its descendants
    func removeLocksUnder(path: String) {
        let normalizedPath = normalizePath(path)
        let prefix = normalizedPath == "/" ? "/" : normalizedPath + "/"
        let lowerPath = normalizedPath.lowercased()
        let lowerPrefix = prefix.lowercased()

        let tokensToRemove = locks.values.filter { lock in
            let lockLower = lock.path.lowercased()
            return lockLower == lowerPath || lockLower.hasPrefix(lowerPrefix)
        }.map(\.token)

        for token in tokensToRemove {
            if let lock = locks.removeValue(forKey: token) {
                let key = pathKey(lock.path)
                pathToTokens[key]?.remove(token)
                if pathToTokens[key]?.isEmpty == true {
                    pathToTokens.removeValue(forKey: key)
                }
            }
        }
    }

    // MARK: - Helper Methods

    private func normalizePath(_ path: String) -> String {
        var normalized = path
        if !normalized.hasPrefix("/") {
            normalized = "/" + normalized
        }
        if normalized.count > 1 && normalized.hasSuffix("/") {
            normalized = String(normalized.dropLast())
        }
        return normalized
    }

    private func pathKey(_ normalizedPath: String) -> String {
        normalizedPath.lowercased()
    }

    private func findConflictingLock(
        path: String,
        scope: WebDAVLock.LockScope,
        depth: WebDAVLock.LockDepth,
        at current: Date
    ) -> WebDAVLock? {
        let affectingLocks = findLocksAffecting(path: path, at: current)

        for lock in affectingLocks {
            if lock.scope == .exclusive || scope == .exclusive {
                return lock
            }
        }

        if depth == .infinity {
            let descendants = findDescendantLocks(under: path, at: current)
            for lock in descendants {
                if lock.scope == .exclusive || scope == .exclusive {
                    return lock
                }
            }
        }

        return nil
    }

    private func findDescendantLocks(under normalizedPath: String, at current: Date) -> [WebDAVLock] {
        let lowerPath = normalizedPath.lowercased()
        let lowerPrefix = normalizedPath == "/" ? "/" : lowerPath + "/"
        var result: [WebDAVLock] = []

        for (lockedKey, tokens) in pathToTokens {
            if lockedKey != lowerPath && lockedKey.hasPrefix(lowerPrefix) {
                for token in tokens {
                    if let lock = locks[token], !lock.isExpired(at: current) {
                        result.append(lock)
                    }
                }
            }
        }
        return result
    }

    private func findLocksAffecting(path: String, at current: Date) -> [WebDAVLock] {
        var result: [WebDAVLock] = []
        let key = pathKey(path)

        // Direct locks on this path
        if let tokens = pathToTokens[key] {
            for token in tokens {
                if let lock = locks[token], !lock.isExpired(at: current) {
                    result.append(lock)
                }
            }
        }

        // Ancestor locks with depth infinity
        var parentPath = key
        while let lastSlash = parentPath.lastIndex(of: "/"), lastSlash != parentPath.startIndex {
            parentPath = String(parentPath[..<lastSlash])
            if let tokens = pathToTokens[parentPath] {
                for token in tokens {
                    if let lock = locks[token], !lock.isExpired(at: current), lock.depth == .infinity {
                        result.append(lock)
                    }
                }
            }
        }

        // Check root (only if `path` itself isn't root, to avoid duplicating direct root locks)
        if key != "/", let tokens = pathToTokens["/"] {
            for token in tokens {
                if let lock = locks[token], !lock.isExpired(at: current), lock.depth == .infinity {
                    result.append(lock)
                }
            }
        }

        return result
    }

    private func cleanupExpiredLocks(at current: Date) {
        let expiredTokens = locks.filter { $0.value.isExpired(at: current) }.map(\.key)
        for token in expiredTokens {
            if let lock = locks.removeValue(forKey: token) {
                let key = pathKey(lock.path)
                pathToTokens[key]?.remove(token)
                if pathToTokens[key]?.isEmpty == true {
                    pathToTokens.removeValue(forKey: key)
                }
            }
        }
    }

    enum LockError: Error, Equatable {
        case conflict(existingPath: String, existingToken: String)
        case notFound
        case pathMismatch
        case tokenRequired
        case capacityExceeded
    }

    enum LockAccessResult {
        case unlocked
        case accessGranted(lock: WebDAVLock)
        case locked(locks: [WebDAVLock])
    }
}

// MARK: - XML Building Helpers

extension WebDAVLock {
    /// Build activelock XML element for this lock
    func buildActiveLockXML(serverHost: String, now: Date = Date()) -> String {
        let scopeElement = scope == .exclusive ? "<D:exclusive/>" : "<D:shared/>"
        let depthValue = depth == .zero ? "0" : "infinity"
        let ownerElement = owner.map { "<D:owner>\(escapeXML($0))</D:owner>" } ?? ""
        let timeoutValue = "Second-\(remainingSeconds(at: now))"

        return """
        <D:activelock>
            <D:locktype><D:write/></D:locktype>
            <D:lockscope>\(scopeElement)</D:lockscope>
            <D:depth>\(depthValue)</D:depth>
            \(ownerElement)
            <D:timeout>\(timeoutValue)</D:timeout>
            <D:locktoken>
                <D:href>\(escapeXML(token))</D:href>
            </D:locktoken>
            <D:lockroot>
                <D:href>\(escapeXML(path))</D:href>
            </D:lockroot>
        </D:activelock>
        """
    }

    private func escapeXML(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
