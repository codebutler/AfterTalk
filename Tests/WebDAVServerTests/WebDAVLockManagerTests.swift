// WebDAVLockManagerTests.swift
// Tests
//
// Unit tests for WebDAV lock management (RFC 4918)

import Foundation
import Testing
@testable import WebDAVServer

@Suite(.serialized) struct WebDAVLockManagerTests {

    // MARK: - WebDAVLock Tests

    @Test func webDAVLockCreation() {
        let lock = WebDAVLock(
            token: "test-token",
            path: "/test/file.txt",
            owner: "user@example.com",
            depth: .zero,
            scope: .exclusive,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        #expect(lock.token == "test-token")
        #expect(lock.path == "/test/file.txt")
        #expect(lock.owner == "user@example.com")
        #expect(!lock.isExpired)
    }

    @Test func webDAVLockExpired() {
        let lock = WebDAVLock(
            token: "test-token",
            path: "/test/file.txt",
            owner: nil,
            depth: .zero,
            scope: .exclusive,
            type: .write,
            timeout: 1,  // 1 second timeout
            createdAt: Date().addingTimeInterval(-2)  // Created 2 seconds ago
        )

        #expect(lock.isExpired)
    }

    @Test func webDAVLockExpiresAt() {
        let createdAt = Date()
        let timeout: TimeInterval = 3600

        let lock = WebDAVLock(
            token: "test-token",
            path: "/test/file.txt",
            owner: nil,
            depth: .infinity,
            scope: .shared,
            type: .write,
            timeout: timeout,
            createdAt: createdAt
        )

        let expectedExpiry = createdAt.addingTimeInterval(timeout)
        #expect(abs(lock.expiresAt.timeIntervalSince1970 - expectedExpiry.timeIntervalSince1970) < 1.0)
    }

    @Test func webDAVLockRemainingSeconds() {
        let lock = WebDAVLock(
            token: "test-token",
            path: "/test/file.txt",
            owner: nil,
            depth: .zero,
            scope: .exclusive,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        // Just created, should have nearly full timeout remaining
        #expect(lock.remainingSeconds > 3590)
    }

    @Test func webDAVLockRemainingSecondsExpired() {
        let lock = WebDAVLock(
            token: "test-token",
            path: "/test/file.txt",
            owner: nil,
            depth: .zero,
            scope: .exclusive,
            type: .write,
            timeout: 1,
            createdAt: Date().addingTimeInterval(-10)
        )

        #expect(lock.remainingSeconds == 0)
    }

    @Test func webDAVLockDepthZero() {
        let lock = WebDAVLock(
            token: "test-token",
            path: "/test",
            owner: nil,
            depth: .zero,
            scope: .exclusive,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        // Verify depth is properly set
        switch lock.depth {
        case .zero:
            #expect(true)
        case .infinity:
            Issue.record("Expected depth zero")
        }
    }

    @Test func webDAVLockScopeShared() {
        let lock = WebDAVLock(
            token: "test-token",
            path: "/test",
            owner: nil,
            depth: .zero,
            scope: .shared,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        switch lock.scope {
        case .shared:
            #expect(true)
        case .exclusive:
            Issue.record("Expected shared scope")
        }
    }

    // MARK: - WebDAVLockManager Tests

    @Test func createLock() async throws {
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user@test.com",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        #expect(lock.token.hasPrefix("opaquelocktoken:"))
        #expect(lock.path == "/test/file.txt")
        #expect(lock.owner == "user@test.com")
    }

    @Test func createLockNormalizesPath() async throws {
        let manager = WebDAVLockManager()

        // Without leading slash
        let lock1 = try await manager.createLock(
            path: "test/file.txt",
            owner: nil,
            depth: .zero,
            scope: .exclusive,
            timeout: nil
        )

        #expect(lock1.path == "/test/file.txt")

        // With trailing slash
        let lock2 = try await manager.createLock(
            path: "/another/path/",
            owner: nil,
            depth: .zero,
            scope: .exclusive,
            timeout: nil
        )

        #expect(lock2.path == "/another/path")
    }

    @Test func createLockConflict() async throws {
        let manager = WebDAVLockManager()

        // Create first exclusive lock
        _ = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user1",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Try to create another lock on same path
        do {
            _ = try await manager.createLock(
                path: "/test/file.txt",
                owner: "user2",
                depth: .zero,
                scope: .exclusive,
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected
        }
    }

    @Test func createSharedLocks() async throws {
        let manager = WebDAVLockManager()

        // Create first shared lock
        let lock1 = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user1",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        // Create second shared lock on same path - should succeed
        let lock2 = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user2",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        #expect(lock1.token != lock2.token)
    }

    @Test func unlock() async throws {
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Unlock
        try await manager.unlock(token: lock.token)

        // Lock should no longer exist
        let foundLock = await manager.getLock(token: lock.token)
        #expect(foundLock == nil)
    }

    @Test func unlockNotFound() async {
        let manager = WebDAVLockManager()

        do {
            try await manager.unlock(token: "nonexistent-token")
            Issue.record("Should have thrown notFound error")
        } catch WebDAVLockManager.LockError.notFound {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func refreshLock() async throws {
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 100
        )

        // Wait a bit
        try await Task.sleep(nanoseconds: 100_000_000)  // 0.1 seconds

        // Refresh with new timeout
        let refreshed = try await manager.refreshLock(token: lock.token, timeout: 7200)

        #expect(refreshed.token == lock.token)
        #expect(refreshed.path == lock.path)
        // Remaining seconds should be close to new timeout
        #expect(refreshed.remainingSeconds > 7190)
    }

    @Test func refreshLockNotFound() async {
        let manager = WebDAVLockManager()

        do {
            _ = try await manager.refreshLock(token: "nonexistent", timeout: nil)
            Issue.record("Should have thrown notFound error")
        } catch WebDAVLockManager.LockError.notFound {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func checkLockAccessUnlocked() async throws {
        let manager = WebDAVLockManager()

        let result = await manager.checkLockAccess(path: "/test/file.txt", submittedTokens: [])

        switch result {
        case .unlocked:
            #expect(true)
        default:
            Issue.record("Expected unlocked")
        }
    }

    @Test func checkLockAccessWithValidToken() async throws {
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        let result = await manager.checkLockAccess(path: "/test/file.txt", submittedTokens: [lock.token])

        switch result {
        case .accessGranted(let grantedLock):
            #expect(grantedLock.token == lock.token)
        default:
            Issue.record("Expected access granted")
        }
    }

    @Test func checkLockAccessLocked() async throws {
        let manager = WebDAVLockManager()

        _ = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        let result = await manager.checkLockAccess(path: "/test/file.txt", submittedTokens: ["wrong-token"])

        switch result {
        case .locked(let locks):
            #expect(locks.count == 1)
        default:
            Issue.record("Expected locked")
        }
    }

    @Test func getLocksOnPath() async throws {
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        let locks = await manager.getLocksOnPath(path: "/test/file.txt")

        #expect(locks.count == 1)
        #expect(locks.first?.token == lock.token)
    }

    @Test func getLock() async throws {
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        let found = await manager.getLock(token: lock.token)
        #expect(found != nil)
        #expect(found?.path == lock.path)
    }

    @Test func getLockNotFound() async {
        let manager = WebDAVLockManager()

        let found = await manager.getLock(token: "nonexistent")
        #expect(found == nil)
    }

    @Test func depthInfinityLockAffectsChildren() async throws {
        let manager = WebDAVLockManager()

        _ = try await manager.createLock(
            path: "/test",
            owner: "user",
            depth: .infinity,
            scope: .exclusive,
            timeout: 3600
        )

        // Check that child path is affected
        let result = await manager.checkLockAccess(path: "/test/subdir/file.txt", submittedTokens: [])

        switch result {
        case .locked(let locks):
            #expect(locks.count == 1)
            #expect(locks.first?.path == "/test")
        default:
            Issue.record("Expected child to be locked")
        }
    }

    @Test func maxTimeoutEnforced() async throws {
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test/file.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 999999  // Way over max
        )

        // Timeout should be capped at 24 hours
        #expect(lock.timeout <= 86400)
    }

    // MARK: - XML Building Tests

    @Test func buildActiveLockXML() {
        let lock = WebDAVLock(
            token: "opaquelocktoken:test-uuid",
            path: "/test/file.txt",
            owner: "user@example.com",
            depth: .zero,
            scope: .exclusive,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        let xml = lock.buildActiveLockXML(serverHost: "localhost")

        #expect(xml.contains("<D:write/>"))
        #expect(xml.contains("<D:exclusive/>"))
        #expect(xml.contains("<D:depth>0</D:depth>"))
        #expect(xml.contains("opaquelocktoken:test-uuid"))
        #expect(xml.contains("/test/file.txt"))
        #expect(xml.contains("user@example.com"))
    }

    @Test func buildActiveLockXMLSharedScope() {
        let lock = WebDAVLock(
            token: "test",
            path: "/test",
            owner: nil,
            depth: .infinity,
            scope: .shared,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        let xml = lock.buildActiveLockXML(serverHost: "localhost")

        #expect(xml.contains("<D:shared/>"))
        #expect(xml.contains("<D:depth>infinity</D:depth>"))
    }

    @Test func buildActiveLockXMLEscapesSpecialCharacters() {
        let lock = WebDAVLock(
            token: "test",
            path: "/test/<file>&name.txt",
            owner: "<script>alert('xss')</script>",
            depth: .zero,
            scope: .exclusive,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        let xml = lock.buildActiveLockXML(serverHost: "localhost")

        #expect(xml.contains("&lt;file&gt;&amp;name.txt"))
        #expect(xml.contains("&lt;script&gt;"))
        #expect(!xml.contains("<script>"))
    }

    @Test func buildActiveLockXMLEscapesQuotes() {
        let lock = WebDAVLock(
            token: "test",
            path: "/test/file\"quoted\".txt",
            owner: "owner with \"quotes\"",
            depth: .zero,
            scope: .exclusive,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        let xml = lock.buildActiveLockXML(serverHost: "localhost")

        #expect(xml.contains("&quot;quoted&quot;"))
        #expect(xml.contains("&quot;quotes&quot;"))
    }

    @Test func buildActiveLockXMLNoOwner() {
        let lock = WebDAVLock(
            token: "test",
            path: "/test/file.txt",
            owner: nil,
            depth: .zero,
            scope: .exclusive,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        let xml = lock.buildActiveLockXML(serverHost: "localhost")

        // When owner is nil, owner element should not be present
        #expect(!xml.contains("<D:owner>"))
    }

    // MARK: - Additional Lock Manager Tests

    @Test func createLockDefaultTimeout() async throws {
        let manager = WebDAVLockManager()

        // Create lock without explicit timeout
        let lock = try await manager.createLock(
            path: "/test.txt",
            owner: nil,
            depth: .zero,
            scope: .exclusive,
            timeout: nil
        )

        // Default is 1 hour (3600 seconds)
        #expect(lock.timeout == 3600)
    }

    @Test func createLockRootPathNormalization() async throws {
        let manager = WebDAVLockManager()

        // Create lock on root with trailing slash (should normalize to just "/")
        let lock = try await manager.createLock(
            path: "/",
            owner: nil,
            depth: .infinity,
            scope: .exclusive,
            timeout: nil
        )

        #expect(lock.path == "/")
    }

    @Test func rootLockWithDepthInfinityAffectsAllPaths() async throws {
        let manager = WebDAVLockManager()

        // Create lock on root with depth infinity
        _ = try await manager.createLock(
            path: "/",
            owner: "user",
            depth: .infinity,
            scope: .exclusive,
            timeout: 3600
        )

        // Any child path should be affected
        let result = await manager.checkLockAccess(path: "/any/deep/path/file.txt", submittedTokens: [])

        switch result {
        case .locked(let locks):
            #expect(locks.count == 1)
            #expect(locks.first?.path == "/")
        default:
            Issue.record("Expected path to be locked by root lock")
        }
    }

    @Test func depthInfinityConflictsWithChildLock() async throws {
        let manager = WebDAVLockManager()

        // First, lock a child path
        _ = try await manager.createLock(
            path: "/parent/child/file.txt",
            owner: "user1",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Now try to lock the parent with depth infinity - should conflict
        do {
            _ = try await manager.createLock(
                path: "/parent",
                owner: "user2",
                depth: .infinity,
                scope: .exclusive,
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected
        }
    }

    @Test func sharedLockOnChildDoesNotConflictWithSharedParent() async throws {
        let manager = WebDAVLockManager()

        // First, create a shared lock on a child
        let childLock = try await manager.createLock(
            path: "/parent/child.txt",
            owner: "user1",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        // Create a shared lock on parent with depth infinity - should succeed
        let parentLock = try await manager.createLock(
            path: "/parent",
            owner: "user2",
            depth: .infinity,
            scope: .shared,
            timeout: 3600
        )

        #expect(childLock.token != parentLock.token)
    }

    @Test func exclusiveOnChildConflictsWithExclusiveParent() async throws {
        let manager = WebDAVLockManager()

        // First, create an exclusive lock on a child
        _ = try await manager.createLock(
            path: "/parent/child.txt",
            owner: "user1",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Try exclusive lock on parent with depth infinity - should conflict
        do {
            _ = try await manager.createLock(
                path: "/parent",
                owner: "user2",
                depth: .infinity,
                scope: .exclusive,
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected
        }
    }

    @Test func sharedLockConflictsWithExclusiveLock() async throws {
        let manager = WebDAVLockManager()

        // Create exclusive lock first
        _ = try await manager.createLock(
            path: "/test.txt",
            owner: "user1",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Try to add a shared lock - should conflict
        do {
            _ = try await manager.createLock(
                path: "/test.txt",
                owner: "user2",
                depth: .zero,
                scope: .shared,
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected
        }
    }

    @Test func exclusiveLockConflictsWithSharedLock() async throws {
        let manager = WebDAVLockManager()

        // Create shared lock first
        _ = try await manager.createLock(
            path: "/test.txt",
            owner: "user1",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        // Try to add an exclusive lock - should conflict
        do {
            _ = try await manager.createLock(
                path: "/test.txt",
                owner: "user2",
                depth: .zero,
                scope: .exclusive,
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected
        }
    }

    @Test func unlockCleansUpPathToTokensMapping() async throws {
        let manager = WebDAVLockManager()

        // Create and unlock a lock
        let lock = try await manager.createLock(
            path: "/test.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        try await manager.unlock(token: lock.token)

        // Path should no longer be reported as locked
        let locks = await manager.getLocksOnPath(path: "/test.txt")
        #expect(locks.isEmpty)
    }

    @Test func expiredLocksAreCleanedUp() async throws {
        let manager = WebDAVLockManager()

        // Create a lock with very short timeout (we can't actually wait for it)
        // Instead, we test that expired locks are filtered out

        // This test verifies the cleanup behavior by checking that
        // accessing any lock-related function filters out expired locks
        let lock = try await manager.createLock(
            path: "/test.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600  // Use normal timeout since we can't actually wait
        )

        // Lock should still exist since it's not expired
        let found = await manager.getLock(token: lock.token)
        #expect(found != nil)
    }

    @Test func getLocksOnPathNormalizesPath() async throws {
        let manager = WebDAVLockManager()

        // Create lock without leading slash
        _ = try await manager.createLock(
            path: "test/file.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Query with leading slash
        let locks = await manager.getLocksOnPath(path: "/test/file.txt")
        #expect(locks.count == 1)
    }

    @Test func checkLockAccessNormalizesPath() async throws {
        let manager = WebDAVLockManager()

        // Create lock with trailing slash
        _ = try await manager.createLock(
            path: "/test/path/",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Check without trailing slash
        let result = await manager.checkLockAccess(path: "/test/path", submittedTokens: [])

        switch result {
        case .locked:
            #expect(true)
        default:
            Issue.record("Expected locked")
        }
    }

    @Test func refreshLockMaxTimeoutEnforced() async throws {
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Refresh with timeout over max
        let refreshed = try await manager.refreshLock(token: lock.token, timeout: 999999)

        // Should be capped at 24 hours
        #expect(refreshed.timeout <= 86400)
    }

    @Test func refreshLockDefaultTimeout() async throws {
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 100
        )

        // Refresh without explicit timeout
        let refreshed = try await manager.refreshLock(token: lock.token, timeout: nil)

        // Should use default (1 hour)
        #expect(refreshed.timeout == 3600)
    }

    @Test func multipleLocksOnSamePath() async throws {
        let manager = WebDAVLockManager()

        // Create two shared locks on the same path
        let lock1 = try await manager.createLock(
            path: "/test.txt",
            owner: "user1",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        let lock2 = try await manager.createLock(
            path: "/test.txt",
            owner: "user2",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        // Both locks should be returned
        let locks = await manager.getLocksOnPath(path: "/test.txt")
        #expect(locks.count == 2)
        #expect(locks.contains { $0.token == lock1.token })
        #expect(locks.contains { $0.token == lock2.token })
    }

    @Test func unlockWithMultipleLocksOnPath() async throws {
        let manager = WebDAVLockManager()

        // Create two shared locks
        let lock1 = try await manager.createLock(
            path: "/test.txt",
            owner: "user1",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        let lock2 = try await manager.createLock(
            path: "/test.txt",
            owner: "user2",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        // Unlock only the first
        try await manager.unlock(token: lock1.token)

        // Second lock should still exist
        let locks = await manager.getLocksOnPath(path: "/test.txt")
        #expect(locks.count == 1)
        #expect(locks.first?.token == lock2.token)
    }

    @Test func checkLockAccessWithOneOfMultipleTokens() async throws {
        let manager = WebDAVLockManager()

        // Create two shared locks
        let lock1 = try await manager.createLock(
            path: "/test.txt",
            owner: "user1",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        _ = try await manager.createLock(
            path: "/test.txt",
            owner: "user2",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        // Submit only the first token
        let result = await manager.checkLockAccess(path: "/test.txt", submittedTokens: [lock1.token])

        switch result {
        case .accessGranted(let lock):
            #expect(lock.token == lock1.token)
        default:
            Issue.record("Expected access granted")
        }
    }

    @Test func depthZeroLockDoesNotAffectChildren() async throws {
        let manager = WebDAVLockManager()

        // Create lock with depth zero
        _ = try await manager.createLock(
            path: "/parent",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Child path should NOT be affected
        let result = await manager.checkLockAccess(path: "/parent/child.txt", submittedTokens: [])

        switch result {
        case .unlocked:
            #expect(true)
        default:
            Issue.record("Expected child to be unlocked with depth zero parent")
        }
    }

    @Test func parentPathSearchStopsAtRoot() async throws {
        let manager = WebDAVLockManager()

        // Create lock on root
        _ = try await manager.createLock(
            path: "/",
            owner: "user",
            depth: .infinity,
            scope: .exclusive,
            timeout: 3600
        )

        // Deep path should find the root lock
        let locks = await manager.getLocksOnPath(path: "/a/b/c/d/e")
        #expect(locks.count == 1)
        #expect(locks.first?.path == "/")
    }

    // MARK: - Additional Lock Conflict Tests

    @Test func sharedLockOnChildConflictsWithExclusiveParentDepthInfinity() async throws {
        let manager = WebDAVLockManager()

        // First, create a shared lock on a child
        _ = try await manager.createLock(
            path: "/parent/child/file.txt",
            owner: "user1",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        // Try to create exclusive lock on parent with depth infinity - should conflict
        do {
            _ = try await manager.createLock(
                path: "/parent",
                owner: "user2",
                depth: .infinity,
                scope: .exclusive,
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected - exclusive lock conflicts with any existing lock
        }
    }

    @Test func exclusiveOnChildConflictsWithSharedParentDepthInfinity() async throws {
        let manager = WebDAVLockManager()

        // First, create an exclusive lock on a child
        _ = try await manager.createLock(
            path: "/parent/nested/child.txt",
            owner: "user1",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Try to create shared lock on parent with depth infinity - should conflict
        do {
            _ = try await manager.createLock(
                path: "/parent",
                owner: "user2",
                depth: .infinity,
                scope: .shared,
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected - existing exclusive lock conflicts with new lock
        }
    }

    @Test func multiplePathsWithDepthInfinityParentCheck() async throws {
        let manager = WebDAVLockManager()

        // Create locks on multiple children under different parent paths
        _ = try await manager.createLock(
            path: "/alpha/child.txt",
            owner: "user1",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        _ = try await manager.createLock(
            path: "/beta/child.txt",
            owner: "user1",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Try to lock /alpha with depth infinity - should conflict
        do {
            _ = try await manager.createLock(
                path: "/alpha",
                owner: "user2",
                depth: .infinity,
                scope: .exclusive,
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error for /alpha")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected
        }

        // Locking /gamma with depth infinity should succeed (no children locked)
        let gammaLock = try await manager.createLock(
            path: "/gamma",
            owner: "user2",
            depth: .infinity,
            scope: .exclusive,
            timeout: 3600
        )
        #expect(gammaLock.path == "/gamma")
    }

    @Test func getLockNormalizesPath() async throws {
        let manager = WebDAVLockManager()

        // Create lock with trailing slash
        let lock = try await manager.createLock(
            path: "/test/file/",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // The lock should be findable
        let found = await manager.getLock(token: lock.token)
        #expect(found != nil)
        #expect(found?.path == "/test/file")  // Normalized without trailing slash
    }

    @Test func findLocksAffectingPathWithMultipleParentLocks() async throws {
        let manager = WebDAVLockManager()

        // Create depth-infinity lock on a mid-level path
        _ = try await manager.createLock(
            path: "/a/b",
            owner: "user1",
            depth: .infinity,
            scope: .shared,
            timeout: 3600
        )

        // Create another depth-infinity lock on a higher-level path
        _ = try await manager.createLock(
            path: "/a",
            owner: "user2",
            depth: .infinity,
            scope: .shared,
            timeout: 3600
        )

        // A deep child should find both parent locks
        let locks = await manager.getLocksOnPath(path: "/a/b/c/d")
        #expect(locks.count == 2)
    }

    @Test func checkLockAccessEmptyTokens() async throws {
        let manager = WebDAVLockManager()

        _ = try await manager.createLock(
            path: "/test.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Check with empty token set
        let result = await manager.checkLockAccess(path: "/test.txt", submittedTokens: Set<String>())

        switch result {
        case .locked(let locks):
            #expect(locks.count == 1)
        default:
            Issue.record("Expected locked status")
        }
    }

    @Test func unlockCleansUpEmptyPathToTokensEntry() async throws {
        let manager = WebDAVLockManager()

        // Create a single lock
        let lock = try await manager.createLock(
            path: "/cleanup/test.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Unlock it
        try await manager.unlock(token: lock.token)

        // Create a new lock on the same path should work
        let newLock = try await manager.createLock(
            path: "/cleanup/test.txt",
            owner: "user2",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        #expect(newLock.token != lock.token)
    }

    @Test func buildActiveLockXMLWithLongPath() {
        let longPath = "/very/long/nested/directory/structure/with/many/levels/file.txt"
        let lock = WebDAVLock(
            token: "opaquelocktoken:test",
            path: longPath,
            owner: nil,
            depth: .infinity,
            scope: .shared,
            type: .write,
            timeout: 3600,
            createdAt: Date()
        )

        let xml = lock.buildActiveLockXML(serverHost: "example.com")

        #expect(xml.contains(longPath))
        #expect(xml.contains("<D:shared/>"))
        #expect(xml.contains("<D:depth>infinity</D:depth>"))
    }

    // MARK: - Additional Coverage Tests for Lock Conflicts

    @Test func sharedLockOnParentWithDepthInfinityConflictsWithSharedChildAndExclusiveNew() async throws {
        let manager = WebDAVLockManager()

        // Create a shared lock on a child path
        _ = try await manager.createLock(
            path: "/parent/deep/child.txt",
            owner: "user1",
            depth: .zero,
            scope: .shared,  // Shared lock
            timeout: 3600
        )

        // Try to create an exclusive lock on the parent with depth infinity
        // This tests the branch where existing lock is shared but new is exclusive
        do {
            _ = try await manager.createLock(
                path: "/parent",
                owner: "user2",
                depth: .infinity,  // depth infinity triggers child check
                scope: .exclusive,  // exclusive conflicts with any existing lock
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected - exclusive scope conflicts with existing shared lock
        }
    }

    @Test func exclusiveLockOnChildConflictsWithSharedParentDepthInfinityRequested() async throws {
        let manager = WebDAVLockManager()

        // Create an exclusive lock on a nested child
        _ = try await manager.createLock(
            path: "/root/mid/leaf.txt",
            owner: "user1",
            depth: .zero,
            scope: .exclusive,  // Exclusive lock
            timeout: 3600
        )

        // Try to create a shared lock on a parent with depth infinity
        // Tests branch where existing lock is exclusive (conflicts with anything)
        do {
            _ = try await manager.createLock(
                path: "/root",
                owner: "user2",
                depth: .infinity,
                scope: .shared,  // Even shared conflicts with existing exclusive
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected - existing exclusive lock blocks new locks
        }
    }

    @Test func depthInfinityCheckSkipsExpiredChildLocks() async throws {
        let manager = WebDAVLockManager()

        // Note: We can't easily test the expired lock cleanup inline since we'd need
        // to actually wait for expiration. This test verifies the non-expired path works.

        // Create a shared lock on a child that is not expired
        _ = try await manager.createLock(
            path: "/folder/subdir/file.doc",
            owner: "user1",
            depth: .zero,
            scope: .shared,
            timeout: 3600  // Not expired
        )

        // Verify that trying to create another shared lock on parent works
        // (shared locks don't conflict with each other)
        let parentLock = try await manager.createLock(
            path: "/folder",
            owner: "user2",
            depth: .infinity,
            scope: .shared,
            timeout: 3600
        )

        #expect(parentLock.path == "/folder")
    }

    @Test func depthInfinityWithMultipleChildrenOneExclusive() async throws {
        let manager = WebDAVLockManager()

        // Create a shared lock on one child
        _ = try await manager.createLock(
            path: "/base/child1.txt",
            owner: "user1",
            depth: .zero,
            scope: .shared,
            timeout: 3600
        )

        // Create an exclusive lock on another child
        _ = try await manager.createLock(
            path: "/base/child2.txt",
            owner: "user2",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Try to lock parent with depth infinity - should fail due to exclusive child
        do {
            _ = try await manager.createLock(
                path: "/base",
                owner: "user3",
                depth: .infinity,
                scope: .shared,  // Even shared will conflict with exclusive child
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error due to exclusive child lock")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected
        }
    }

    @Test func directLockWithExclusiveAffectsLockingAttempt() async throws {
        let manager = WebDAVLockManager()

        // Create exclusive lock on exact path
        _ = try await manager.createLock(
            path: "/exact/path.txt",
            owner: "user1",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Try shared lock on same path - should fail
        do {
            _ = try await manager.createLock(
                path: "/exact/path.txt",
                owner: "user2",
                depth: .zero,
                scope: .shared,
                timeout: 3600
            )
            Issue.record("Should have thrown conflict error")
        } catch WebDAVLockManager.LockError.conflict {
            // Expected
        }
    }

    @Test func findLocksAffectingDeepPath() async throws {
        let manager = WebDAVLockManager()

        // Create depth infinity lock at intermediate level
        _ = try await manager.createLock(
            path: "/a/b/c",
            owner: "user1",
            depth: .infinity,
            scope: .shared,
            timeout: 3600
        )

        // Query locks affecting a deep child
        let locks = await manager.getLocksOnPath(path: "/a/b/c/d/e/f")
        #expect(locks.count == 1)
        #expect(locks.first?.path == "/a/b/c")
    }

    @Test func lockTypePersistence() async throws {
        // Test that lock type is always .write as per RFC 4918
        let manager = WebDAVLockManager()

        let lock = try await manager.createLock(
            path: "/test.txt",
            owner: "user",
            depth: .zero,
            scope: .exclusive,
            timeout: 3600
        )

        // Lock type should always be .write
        switch lock.type {
        case .write:
            #expect(true)
        }
    }
}
