// StaticFileServer.swift
// WebBridge
//
// Spec-compliant HTTP request target parser, canonical path-traversal guard,
// and static asset resolver for serving the Classic Platinum Web UI and
// `AfterTalkEmbed.wasm`.
//
// Specifications cited:
// - RFC 9110 (HTTP Semantics), Section 7.1 & Section 8.3 (Content-Type)
// - RFC 3986 (URI Generic Syntax), Section 2.1 (Percent-Encoding) & Section 3.3 (Path)
//
// All URI parsing and percent-decoding is implemented with explicit byte-level
// scanners (zero regular expressions).

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Result of resolving an HTTP request target to a local static file.
public enum StaticFileResolution: Equatable, Sendable {
    /// A valid regular file strictly contained within the allowed root (or explicit WASM path).
    case file(url: URL, contentType: String)
    /// The request target was syntactically invalid or attempted directory traversal (`400`/`403`).
    case forbidden(reason: String)
    /// No regular file exists at the resolved safe path (`404`).
    case notFound
}

/// Parsed HTTP request target components per RFC 3986 Section 3.3 (Path) and 3.4 (Query).
public struct ParsedHTTPTarget: Equatable, Sendable {
    /// A single decoded `name=value` query string entry.
    public struct QueryItem: Equatable, Sendable {
        public let name: String
        public let value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// Raw path portion before any `?` query string or `#` fragment.
    public let rawPath: String
    /// Key-value query parameters parsed from `k=v&...` after `?`.
    public let queryItems: [QueryItem]

    /// Parse an HTTP/1.1 origin-form request target (e.g. `"/ws?hub=demo"` or `"/index.html"`).
    ///
    /// Implemented as a deterministic scanner over UTF-8 code units (no regexes).
    public static func parse(_ uri: String) -> ParsedHTTPTarget {
        // Strip fragment (`#...`) if a client erroneously sent one.
        let beforeFragment: Substring
        if let hashIdx = uri.firstIndex(of: "#") {
            beforeFragment = uri[..<hashIdx]
        } else {
            beforeFragment = uri[...]
        }

        // Split path and query at the first `?` (RFC 3986 Section 3.4).
        guard let qIdx = beforeFragment.firstIndex(of: "?") else {
            return ParsedHTTPTarget(rawPath: String(beforeFragment), queryItems: [])
        }

        let rawPath = String(beforeFragment[..<qIdx])
        let queryString = beforeFragment[beforeFragment.index(after: qIdx)...]
        var items: [QueryItem] = []

        for pair in queryString.split(separator: "&", omittingEmptySubsequences: true) {
            if let eqIdx = pair.firstIndex(of: "=") {
                let rawKey = String(pair[..<eqIdx])
                let rawVal = String(pair[pair.index(after: eqIdx)...])
                let key = StaticFileResolver.percentDecode(rawKey) ?? rawKey
                let val = StaticFileResolver.percentDecode(rawVal) ?? rawVal
                items.append(QueryItem(name: key, value: val))
            } else {
                let rawKey = String(pair)
                let key = StaticFileResolver.percentDecode(rawKey) ?? rawKey
                items.append(QueryItem(name: key, value: ""))
            }
        }
        return ParsedHTTPTarget(rawPath: rawPath, queryItems: items)
    }

    /// Return the first query parameter value matching `name`, if present.
    public func queryValue(for name: String) -> String? {
        queryItems.first(where: { $0.name == name })?.value
    }
}

/// Secure static file resolver with canonical path-traversal and symlink-escape protection.
///
/// ### Security Invariants
/// 1. Rejects any raw or percent-encoded NUL byte (`0x00`), backslash (`\`), or `..` path segment.
/// 2. Rejects malformed percent-encoding sequences (`%` not followed by two ASCII hex digits).
/// 3. Resolves symlinks on both the configured root directory and the target file, then verifies
///    the canonical file path lies strictly inside the canonical root boundary (`root + "/"`),
///    preventing prefix-collision attacks (e.g. `/tmp/web` vs `/tmp/web-secret`) and symlink escapes.
/// 4. Optionally maps `/AfterTalkEmbed.wasm` directly to an explicitly configured `.wasm` binary
///    (e.g., `.build-wasm/dist/AfterTalkEmbed.wasm`) so users do not have to copy it into `Web/`.
public struct StaticFileResolver: Sendable {
    /// Canonicalized (symlink-resolved) document root directory URL.
    public let canonicalRootURL: URL

    /// Optional explicit filesystem path to `AfterTalkEmbed.wasm` served at `/AfterTalkEmbed.wasm`.
    public let wasmFileURL: URL?

    /// Create a static file resolver anchored to `rootDirectory`.
    ///
    /// - Parameters:
    ///   - rootDirectory: Directory containing the static browser UI assets (`index.html`, etc.).
    ///   - wasmFileURL: Optional explicit path to `AfterTalkEmbed.wasm` (if absent inside `rootDirectory`).
    public init(rootDirectory: URL, wasmFileURL: URL? = nil) {
        self.canonicalRootURL = rootDirectory.standardizedFileURL.resolvingSymlinksInPath()
        self.wasmFileURL = wasmFileURL?.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Resolve an HTTP request URI (e.g. `"/"`, `"/app.js?v=1"`, `"/AfterTalkEmbed.wasm"`)
    /// to a safe regular file or rejection status.
    public func resolve(uri: String) -> StaticFileResolution {
        let parsed = ParsedHTTPTarget.parse(uri)
        let rawPath = parsed.rawPath

        // Origin-form HTTP request paths must begin with `/` (RFC 9110 Section 7.1).
        guard rawPath.hasPrefix("/") else {
            return .forbidden(reason: "Request target must begin with '/'")
        }

        // Strict RFC 3986 Section 2.1 percent-decoding; reject malformed hex escapes or NUL bytes.
        guard let decoded = Self.percentDecode(rawPath) else {
            return .forbidden(reason: "Malformed percent-encoding in request path")
        }

        // Reject NUL bytes and Windows-style backslashes before segment inspection.
        if decoded.utf8.contains(0) || decoded.contains("\\") {
            return .forbidden(reason: "Disallowed control character or backslash in path")
        }

        // Also check raw path for encoded path separators (`%2f` / `%2F` / `%5c` / `%5C`),
        // which are commonly used in double-encoding traversal attempts.
        if Self.containsEncodedSeparator(rawPath) {
            return .forbidden(reason: "Encoded path separator is not permitted")
        }

        // Split into path segments and explicitly reject `.` and `..` traversal components.
        let rawSegments = decoded.split(separator: "/", omittingEmptySubsequences: false)
        var cleanSegments: [String] = []
        for segment in rawSegments {
            if segment.isEmpty { continue }
            if segment == "." || segment == ".." {
                return .forbidden(reason: "Path traversal segment '\(segment)' is not permitted")
            }
            cleanSegments.append(String(segment))
        }

        // Default directory index: `/` → `index.html`.
        if cleanSegments.isEmpty {
            cleanSegments = ["index.html"]
        }

        // Serve explicit `--wasm` override at `/AfterTalkEmbed.wasm` if configured and readable.
        if cleanSegments == ["AfterTalkEmbed.wasm"], let overrideURL = wasmFileURL {
            if Self.isRegularFile(overrideURL) {
                return .file(url: overrideURL, contentType: Self.contentType(forExtension: "wasm"))
            }
        }

        // Construct candidate URL under the canonical root and resolve symlinks.
        var candidate = canonicalRootURL
        for segment in cleanSegments {
            candidate.appendPathComponent(segment, isDirectory: false)
        }
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()

        // Enforce strict canonical boundary: resolved path MUST lie inside canonicalRootURL + "/".
        let rootPath = canonicalRootURL.path.hasSuffix("/")
            ? canonicalRootURL.path
            : canonicalRootURL.path + "/"
        guard resolved.path.hasPrefix(rootPath) else {
            return .forbidden(reason: "Resolved path escapes document root")
        }

        guard Self.isRegularFile(resolved) else {
            return .notFound
        }

        return .file(url: resolved, contentType: Self.contentType(forExtension: resolved.pathExtension))
    }

    /// Check whether `AfterTalkEmbed.wasm` is currently available to serve at `/AfterTalkEmbed.wasm`.
    public func isWasmAvailable() -> Bool {
        if case .file = resolve(uri: "/AfterTalkEmbed.wasm") {
            return true
        }
        return false
    }

    /// Strict RFC 3986 Section 2.1 percent-decoder implemented with an explicit byte scanner.
    /// Returns `nil` on truncated or non-hex `%XX` sequences or invalid UTF-8 output.
    public static func percentDecode(_ input: String) -> String? {
        let bytes = Array(input.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)

        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x25 { // '%'
                guard i + 2 < bytes.count,
                      let hi = hexNibble(bytes[i + 1]),
                      let lo = hexNibble(bytes[i + 2]) else {
                    return nil
                }
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(b)
                i += 1
            }
        }
        return String(bytes: out, encoding: .utf8)
    }

    /// Return `true` if `rawPath` contains `%2F`, `%2f`, `%5C`, `%5c`, or `%00`.
    private static func containsEncodedSeparator(_ rawPath: String) -> Bool {
        let bytes = Array(rawPath.utf8)
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0x25,
               let hi = hexNibble(bytes[i + 1]),
               let lo = hexNibble(bytes[i + 2]) {
                let decoded = (hi << 4) | lo
                if decoded == 0x2F || decoded == 0x5C || decoded == 0x00 {
                    return true
                }
                i += 3
            } else {
                i += 1
            }
        }
        return false
    }

    private static func hexNibble(_ ascii: UInt8) -> UInt8? {
        switch ascii {
        case 0x30...0x39: return ascii - 0x30          // '0'...'9'
        case 0x41...0x46: return ascii - 0x41 + 10     // 'A'...'F'
        case 0x61...0x66: return ascii - 0x61 + 10     // 'a'...'f'
        default: return nil
        }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        #if os(WASI)
        return FileManager.default.fileExists(atPath: url.path)
        #else
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        return !isDir.boolValue
        #endif
    }

    /// Map a lowercase file extension to an RFC 9110 Section 8.3 MIME Content-Type.
    public static func contentType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "wasm": return "application/wasm"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "ico": return "image/x-icon"
        case "txt", "md": return "text/plain; charset=utf-8"
        case "ttf": return "font/ttf"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }
}
