// DirectoryEnumerationCache.swift
// SMBServer
//
// Bounded cache for directory enumeration results to reduce AFP calls.

import Foundation

/// Cache for directory enumeration results to reduce AFP calls.
struct DirectoryEnumerationCache {
    /// Cache entry storing directory entry metadata and timing info
    struct CacheEntry {
        let entry: SMBDirectoryEntry
        let mtime: Date          // File's modification time for staleness detection
        let cachedAt: Date       // When this entry was cached
    }

    /// Cache storage: Key = "dirPath/fileName"
    private var entries: [String: CacheEntry] = [:]

    /// TTL for cache entries (5 seconds as per design doc)
    let ttl: TimeInterval

    /// Maximum entries retained in cache to prevent unbounded memory growth
    let maxEntries: Int

    /// Injectable clock for deterministic testing without sleeps
    private let now: @Sendable () -> Date

    /// Initialize with custom TTL, capacity, and optional clock
    init(
        ttl: TimeInterval = 5.0,
        maxEntries: Int = 4096,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.ttl = ttl
        self.maxEntries = max(1, maxEntries)
        self.now = now
    }

    /// Make a cache key from directory path and filename
    func makeKey(dirPath: String, fileName: String) -> String {
        if dirPath.isEmpty {
            return fileName
        }
        return "\(dirPath)/\(fileName)"
    }

    /// Populate cache from directory enumeration results
    mutating func populate(dirPath: String, entries: [SMBDirectoryEntry]) {
        let current = now()
        for entry in entries {
            // Skip . and .. entries - they don't get queried individually
            guard entry.fileName != "." && entry.fileName != ".." else { continue }

            let key = makeKey(dirPath: dirPath, fileName: entry.fileName)
            let mtime = fileTimeToDate(entry.lastWriteTime)
            self.entries[key] = CacheEntry(entry: entry, mtime: mtime, cachedAt: current)
        }
        evictIfNeeded(now: current)
    }

    /// Look up a cached entry
    func get(dirPath: String, fileName: String) -> SMBDirectoryEntry? {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        guard let cached = entries[key] else {
            return nil
        }

        let age = now().timeIntervalSince(cached.cachedAt)
        if age < ttl {
            return cached.entry
        }

        return nil
    }

    /// Get cached entry with mtime for validation after TTL expires
    func getWithMtime(dirPath: String, fileName: String) -> (entry: SMBDirectoryEntry, mtime: Date, isExpired: Bool)? {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        guard let cached = entries[key] else {
            return nil
        }

        let age = now().timeIntervalSince(cached.cachedAt)
        let isExpired = age >= ttl
        return (cached.entry, cached.mtime, isExpired)
    }

    /// Refresh TTL for an entry (used when mtime validation passes)
    mutating func refreshTTL(dirPath: String, fileName: String) {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        guard let cached = entries[key] else { return }
        entries[key] = CacheEntry(entry: cached.entry, mtime: cached.mtime, cachedAt: now())
    }

    /// Update a cached entry (used when mtime validation fails and fresh data is fetched)
    mutating func update(dirPath: String, fileName: String, entry: SMBDirectoryEntry) {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        let current = now()
        let mtime = fileTimeToDate(entry.lastWriteTime)
        entries[key] = CacheEntry(entry: entry, mtime: mtime, cachedAt: current)
        evictIfNeeded(now: current)
    }

    /// Invalidate a specific cache entry (called on write operations)
    mutating func invalidate(path: String) {
        entries.removeValue(forKey: path)
    }

    /// Invalidate all entries in a directory (called when directory contents change)
    mutating func invalidateDirectory(dirPath: String) {
        let prefix = dirPath.isEmpty ? "" : "\(dirPath)/"
        entries = entries.filter { key, _ in
            if dirPath.isEmpty {
                return key.contains("/")
            }
            return !key.hasPrefix(prefix)
        }
    }

    /// Clear all cached entries
    mutating func clear() {
        entries.removeAll()
    }

    /// Get the number of cached entries (for testing)
    var count: Int {
        entries.count
    }

    private mutating func evictIfNeeded(now current: Date) {
        guard entries.count > maxEntries else { return }
        // First prune expired entries
        entries = entries.filter { current.timeIntervalSince($0.value.cachedAt) < ttl }
        guard entries.count > maxEntries else { return }
        // Evict oldest entries down to maxEntries
        let overflow = entries.count - maxEntries
        let oldestKeys = entries
            .sorted { $0.value.cachedAt < $1.value.cachedAt }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            entries.removeValue(forKey: key)
        }
    }

    /// Convert FILETIME (100-ns intervals since 1601) to Date
    private func fileTimeToDate(_ fileTime: UInt64) -> Date {
        let unixTime = Double(fileTime) / 10_000_000.0 - 11644473600.0
        return Date(timeIntervalSince1970: unixTime)
    }
}
