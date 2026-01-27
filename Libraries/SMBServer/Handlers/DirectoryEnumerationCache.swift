// DirectoryEnumerationCache.swift
// SMBServer
//
// Cache for directory enumeration results to reduce AFP calls.
// When macOS Finder lists a directory, it first does QUERY_DIRECTORY with pattern=*
// (getting all entries), then immediately does individual QUERY_DIRECTORY calls for
// each file (with specific filename patterns). This cache serves those individual
// queries from the initial enumeration results.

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

    /// Initialize with custom TTL (default 5 seconds)
    init(ttl: TimeInterval = 5.0) {
        self.ttl = ttl
    }

    /// Make a cache key from directory path and filename
    func makeKey(dirPath: String, fileName: String) -> String {
        if dirPath.isEmpty {
            return fileName
        }
        return "\(dirPath)/\(fileName)"
    }

    /// Populate cache from directory enumeration results
    /// - Parameters:
    ///   - dirPath: The directory path that was enumerated
    ///   - entries: The directory entries returned from enumeration
    mutating func populate(dirPath: String, entries: [SMBDirectoryEntry]) {
        let now = Date()
        for entry in entries {
            // Skip . and .. entries - they don't get queried individually
            guard entry.fileName != "." && entry.fileName != ".." else { continue }

            let key = makeKey(dirPath: dirPath, fileName: entry.fileName)
            // Convert FILETIME back to Date for mtime
            let mtime = fileTimeToDate(entry.lastWriteTime)
            self.entries[key] = CacheEntry(entry: entry, mtime: mtime, cachedAt: now)
        }
    }

    /// Look up a cached entry
    /// - Parameters:
    ///   - dirPath: The directory path
    ///   - fileName: The filename to look up
    /// - Returns: The cached entry if found and within TTL, nil otherwise
    func get(dirPath: String, fileName: String) -> SMBDirectoryEntry? {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        guard let cached = entries[key] else {
            return nil
        }

        // Check TTL
        let age = Date().timeIntervalSince(cached.cachedAt)
        if age < ttl {
            return cached.entry
        }

        // TTL expired - return nil (caller will fetch fresh and can validate mtime)
        return nil
    }

    /// Get cached entry with mtime for validation after TTL expires
    /// - Parameters:
    ///   - dirPath: The directory path
    ///   - fileName: The filename to look up
    /// - Returns: Tuple of (entry, mtime, isExpired) if found, nil if not in cache
    func getWithMtime(dirPath: String, fileName: String) -> (entry: SMBDirectoryEntry, mtime: Date, isExpired: Bool)? {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        guard let cached = entries[key] else {
            return nil
        }

        let age = Date().timeIntervalSince(cached.cachedAt)
        let isExpired = age >= ttl
        return (cached.entry, cached.mtime, isExpired)
    }

    /// Refresh TTL for an entry (used when mtime validation passes)
    /// - Parameters:
    ///   - dirPath: The directory path
    ///   - fileName: The filename
    mutating func refreshTTL(dirPath: String, fileName: String) {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        guard let cached = entries[key] else { return }
        entries[key] = CacheEntry(entry: cached.entry, mtime: cached.mtime, cachedAt: Date())
    }

    /// Update a cached entry (used when mtime validation fails and fresh data is fetched)
    /// - Parameters:
    ///   - dirPath: The directory path
    ///   - fileName: The filename
    ///   - entry: The new entry data
    mutating func update(dirPath: String, fileName: String, entry: SMBDirectoryEntry) {
        let key = makeKey(dirPath: dirPath, fileName: fileName)
        let mtime = fileTimeToDate(entry.lastWriteTime)
        entries[key] = CacheEntry(entry: entry, mtime: mtime, cachedAt: Date())
    }

    /// Invalidate a specific cache entry (called on write operations)
    /// - Parameters:
    ///   - path: Full file path (e.g., "dir/subdir/filename")
    mutating func invalidate(path: String) {
        entries.removeValue(forKey: path)
    }

    /// Invalidate all entries in a directory (called when directory contents change)
    /// - Parameter dirPath: The directory path
    mutating func invalidateDirectory(dirPath: String) {
        let prefix = dirPath.isEmpty ? "" : "\(dirPath)/"
        entries = entries.filter { key, _ in
            if dirPath.isEmpty {
                // Root directory: remove entries that don't contain /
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

    /// Convert FILETIME (100-ns intervals since 1601) to Date
    private func fileTimeToDate(_ fileTime: UInt64) -> Date {
        let unixTime = Double(fileTime) / 10_000_000.0 - 11644473600.0
        return Date(timeIntervalSince1970: unixTime)
    }
}
