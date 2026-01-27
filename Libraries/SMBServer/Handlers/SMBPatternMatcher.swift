// SMBPatternMatcher.swift
// SMBServer
//
// SMB wildcard pattern matching for directory queries.
// Supports * (match any characters) and ? (match single character).

/// SMB wildcard pattern matching utilities.
///
/// SMB uses DOS-style wildcard patterns for directory queries:
/// - `*` matches any sequence of characters (including empty)
/// - `?` matches exactly one character
/// - Pattern matching is case-insensitive
public enum SMBPatternMatcher {

    /// Check if a filename matches an SMB wildcard pattern.
    ///
    /// - Parameters:
    ///   - name: The filename to check
    ///   - pattern: The wildcard pattern (supports * and ?)
    /// - Returns: `true` if the name matches the pattern
    ///
    /// Special patterns:
    /// - `*` matches everything
    /// - `*.*` matches any filename containing a dot
    public static func matches(_ name: String, pattern: String) -> Bool {
        // Handle common patterns
        if pattern == "*" { return true }
        if pattern == "*.*" { return name.contains(".") }

        // If no wildcards, do exact case-insensitive match
        if !pattern.contains("*") && !pattern.contains("?") {
            return name.lowercased() == pattern.lowercased()
        }

        // Convert SMB wildcard pattern to simple recursive matching
        return wildcardMatch(name.lowercased(), pattern.lowercased())
    }

    /// Wildcard matching algorithm for * and ? patterns.
    ///
    /// Uses an iterative approach with backtracking for efficiency.
    /// - Parameters:
    ///   - str: The string to match (should be lowercased)
    ///   - pattern: The pattern to match against (should be lowercased)
    /// - Returns: `true` if the string matches the pattern
    public static func wildcardMatch(_ str: String, _ pattern: String) -> Bool {
        var si = str.startIndex
        var pi = pattern.startIndex

        var starIdx: String.Index? = nil
        var matchIdx = str.startIndex

        while si < str.endIndex {
            if pi < pattern.endIndex && (pattern[pi] == "?" || pattern[pi] == str[si]) {
                si = str.index(after: si)
                pi = pattern.index(after: pi)
            } else if pi < pattern.endIndex && pattern[pi] == "*" {
                starIdx = pi
                matchIdx = si
                pi = pattern.index(after: pi)
            } else if let star = starIdx {
                pi = pattern.index(after: star)
                matchIdx = str.index(after: matchIdx)
                si = matchIdx
            } else {
                return false
            }
        }

        while pi < pattern.endIndex && pattern[pi] == "*" {
            pi = pattern.index(after: pi)
        }

        return pi == pattern.endIndex
    }
}
