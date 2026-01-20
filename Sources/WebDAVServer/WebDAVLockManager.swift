// WebDAVLockManager.swift
// WebDAVServer
//
// RFC 4918 compliant lock management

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

    var isExpired: Bool {
        Date().timeIntervalSince(createdAt) > timeout
    }

    var expiresAt: Date {
        createdAt.addingTimeInterval(timeout)
    }

    var remainingSeconds: Int {
        max(0, Int(timeout - Date().timeIntervalSince(createdAt)))
    }
}

/// Manages WebDAV locks with proper RFC 4918 semantics
actor WebDAVLockManager {
    private var locks: [String: WebDAVLock] = [:]  // token -> lock
    private var pathToTokens: [String: Set<String>] = [:]  // path -> tokens

    /// Default lock timeout (1 hour)
    private let defaultTimeout: TimeInterval = 3600

    /// Maximum lock timeout (24 hours)
    private let maxTimeout: TimeInterval = 86400

    // MARK: - Lock Operations

    /// Create a new lock on a resource
    /// Returns the lock token if successful, throws if conflict
    func createLock(
        path: String,
        owner: String?,
        depth: WebDAVLock.LockDepth,
        scope: WebDAVLock.LockScope,
        timeout: TimeInterval?
    ) throws -> WebDAVLock {
        // Clean up expired locks first
        cleanupExpiredLocks()

        let normalizedPath = normalizePath(path)

        // Check for conflicts
        if let conflict = findConflictingLock(path: normalizedPath, scope: scope, depth: depth) {
            throw LockError.conflict(existingToken: conflict.token)
        }

        // Generate unique lock token
        let token = "opaquelocktoken:\(UUID().uuidString)"

        // Calculate timeout
        let actualTimeout = min(timeout ?? defaultTimeout, maxTimeout)

        let lock = WebDAVLock(
            token: token,
            path: normalizedPath,
            owner: owner,
            depth: depth,
            scope: scope,
            type: .write,
            timeout: actualTimeout,
            createdAt: Date()
        )

        locks[token] = lock
        pathToTokens[normalizedPath, default: []].insert(token)

        return lock
    }

    /// Refresh an existing lock
    func refreshLock(token: String, timeout: TimeInterval?) throws -> WebDAVLock {
        cleanupExpiredLocks()

        guard let existingLock = locks[token] else {
            throw LockError.notFound
        }

        let actualTimeout = min(timeout ?? defaultTimeout, maxTimeout)

        let refreshedLock = WebDAVLock(
            token: existingLock.token,
            path: existingLock.path,
            owner: existingLock.owner,
            depth: existingLock.depth,
            scope: existingLock.scope,
            type: existingLock.type,
            timeout: actualTimeout,
            createdAt: Date()  // Reset the clock
        )

        locks[token] = refreshedLock
        return refreshedLock
    }

    /// Remove a lock
    func unlock(token: String) throws {
        guard let lock = locks[token] else {
            throw LockError.notFound
        }

        locks.removeValue(forKey: token)
        pathToTokens[lock.path]?.remove(token)
        if pathToTokens[lock.path]?.isEmpty == true {
            pathToTokens.removeValue(forKey: lock.path)
        }
    }

    /// Check if a path is locked and if the provided tokens allow access
    func checkLockAccess(path: String, submittedTokens: Set<String>) -> LockAccessResult {
        cleanupExpiredLocks()

        let normalizedPath = normalizePath(path)

        // Find all locks affecting this path
        let affectingLocks = findLocksAffecting(path: normalizedPath)

        if affectingLocks.isEmpty {
            return .unlocked
        }

        // Check if any submitted token matches
        for lock in affectingLocks {
            if submittedTokens.contains(lock.token) {
                return .accessGranted(lock: lock)
            }
        }

        // Locked but no valid token submitted
        return .locked(locks: affectingLocks)
    }

    /// Get all active locks on a specific path (for lockdiscovery)
    func getLocksOnPath(path: String) -> [WebDAVLock] {
        cleanupExpiredLocks()
        let normalizedPath = normalizePath(path)
        return findLocksAffecting(path: normalizedPath)
    }

    /// Get lock by token
    func getLock(token: String) -> WebDAVLock? {
        cleanupExpiredLocks()
        return locks[token]
    }

    // MARK: - Helper Methods

    private func normalizePath(_ path: String) -> String {
        var normalized = path
        if !normalized.hasPrefix("/") {
            normalized = "/" + normalized
        }
        // Remove trailing slash for consistency (except root)
        if normalized.count > 1 && normalized.hasSuffix("/") {
            normalized = String(normalized.dropLast())
        }
        return normalized
    }

    private func findConflictingLock(
        path: String,
        scope: WebDAVLock.LockScope,
        depth: WebDAVLock.LockDepth
    ) -> WebDAVLock? {
        let affectingLocks = findLocksAffecting(path: path)

        for lock in affectingLocks {
            // Exclusive locks conflict with everything
            if lock.scope == .exclusive || scope == .exclusive {
                return lock
            }
        }

        // Also check if we're trying to lock a parent with depth infinity
        // when children are locked
        if depth == .infinity {
            for (lockedPath, tokens) in pathToTokens {
                if lockedPath.hasPrefix(path + "/") {
                    for token in tokens {
                        if let lock = locks[token], !lock.isExpired {
                            if lock.scope == .exclusive || scope == .exclusive {
                                return lock
                            }
                        }
                    }
                }
            }
        }

        return nil
    }

    private func findLocksAffecting(path: String) -> [WebDAVLock] {
        var result: [WebDAVLock] = []

        // Direct locks on this path
        if let tokens = pathToTokens[path] {
            for token in tokens {
                if let lock = locks[token], !lock.isExpired {
                    result.append(lock)
                }
            }
        }

        // Parent locks with depth infinity
        var parentPath = path
        while let lastSlash = parentPath.lastIndex(of: "/"), lastSlash != parentPath.startIndex {
            parentPath = String(parentPath[..<lastSlash])
            if let tokens = pathToTokens[parentPath] {
                for token in tokens {
                    if let lock = locks[token], !lock.isExpired, lock.depth == .infinity {
                        result.append(lock)
                    }
                }
            }
        }

        // Check root
        if let tokens = pathToTokens["/"] {
            for token in tokens {
                if let lock = locks[token], !lock.isExpired, lock.depth == .infinity {
                    result.append(lock)
                }
            }
        }

        return result
    }

    private func cleanupExpiredLocks() {
        let expiredTokens = locks.filter { $0.value.isExpired }.map { $0.key }
        for token in expiredTokens {
            if let lock = locks[token] {
                pathToTokens[lock.path]?.remove(token)
                if pathToTokens[lock.path]?.isEmpty == true {
                    pathToTokens.removeValue(forKey: lock.path)
                }
            }
            locks.removeValue(forKey: token)
        }
    }

    enum LockError: Error {
        case conflict(existingToken: String)
        case notFound
        case tokenRequired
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
    func buildActiveLockXML(serverHost: String) -> String {
        let scopeElement = scope == .exclusive ? "<D:exclusive/>" : "<D:shared/>"
        let depthValue = depth == .zero ? "0" : "infinity"
        let ownerElement = owner.map { "<D:owner>\(escapeXML($0))</D:owner>" } ?? ""
        let timeoutValue = "Second-\(remainingSeconds)"

        return """
        <D:activelock>
            <D:locktype><D:write/></D:locktype>
            <D:lockscope>\(scopeElement)</D:lockscope>
            <D:depth>\(depthValue)</D:depth>
            \(ownerElement)
            <D:timeout>\(timeoutValue)</D:timeout>
            <D:locktoken>
                <D:href>\(token)</D:href>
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
    }
}
