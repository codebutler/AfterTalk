// WaybackURLRewriter.swift
// RetroProxy
//
// Cross-platform Wayback Machine URL date-pin validation, archive endpoint mapping,
// and structural URL unwrapping.

import Foundation

/// Maps origin HTTP endpoints to Internet Archive Wayback Machine date-pinned raw
/// endpoints and unwraps archived links back to clean `http://` URLs.
///
/// Uses the Wayback `id_` ("identity") modifier so the archive returns unmodified
/// original response bytes without injecting the modern JavaScript Wayback toolbar
/// (which crashes or freezes 68k/PPC browsers).
public enum WaybackURLRewriter {
    /// Validates a Wayback timestamp pin (`YYYY`, `YYYYMM`, `YYYYMMDD`, or up to
    /// `YYYYMMDDhhmmss`, starting from the Internet Archive's 1996 founding year).
    public static func isValidDatePin(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4, trimmed.count <= 14, trimmed.allSatisfy(\.isNumber) else {
            return false
        }
        guard let year = Int(trimmed.prefix(4)), year >= 1996, year <= 2099 else {
            return false
        }
        if trimmed.count >= 6 {
            let start = trimmed.index(trimmed.startIndex, offsetBy: 4)
            let end = trimmed.index(start, offsetBy: 2)
            guard let month = Int(trimmed[start..<end]), month >= 1, month <= 12 else { return false }
        }
        if trimmed.count >= 8 {
            let start = trimmed.index(trimmed.startIndex, offsetBy: 6)
            let end = trimmed.index(start, offsetBy: 2)
            guard let day = Int(trimmed[start..<end]), day >= 1, day <= 31 else { return false }
        }
        return true
    }

    /// Maps an origin ``HTTPTargetEndpoint`` (e.g. `http://www.apple.com/index.html`)
    /// to its Wayback Machine raw-archive endpoint
    /// (`https://web.archive.org/web/<datePin>id_/http://www.apple.com/index.html`).
    ///
    /// Returns `original` unchanged if it already targets `web.archive.org/web/...`, or
    /// `nil` if `datePin` fails ``isValidDatePin(_:)``.
    public static func archiveEndpoint(
        for original: HTTPTargetEndpoint,
        datePin: String,
        waybackBaseURL: String = "https://web.archive.org"
    ) -> HTTPTargetEndpoint? {
        let cleanDate = datePin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidDatePin(cleanDate) else { return nil }

        // Avoid double-wrapping URLs that already point into the Wayback Machine.
        if original.host.lowercased() == "web.archive.org" && original.pathAndQuery.hasPrefix("/web/") {
            return original
        }

        let base = waybackBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullURL = "\(base)/web/\(cleanDate)id_/\(original.absoluteURLString)"
        return HTTPTargetEndpoint.parse(absoluteURL: fullURL)
    }

    /// Structurally unwraps a Wayback Machine archive URL back to a clean `http://` URL
    /// so clicking links in a vintage browser remains transparently date-pinned through
    /// the proxy.
    public static func unwrapWaybackURL(_ rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawURL }

        let lower = trimmed.lowercased()
        let pathSlice: Substring
        if lower.hasPrefix("https://web.archive.org/web/") {
            pathSlice = trimmed.dropFirst("https://web.archive.org".count)
        } else if lower.hasPrefix("http://web.archive.org/web/") {
            pathSlice = trimmed.dropFirst("http://web.archive.org".count)
        } else if lower.hasPrefix("//web.archive.org/web/") {
            pathSlice = trimmed.dropFirst("//web.archive.org".count)
        } else if lower.hasPrefix("/web/") {
            pathSlice = trimmed[...]
        } else {
            return rawURL
        }

        // Parse `/web/<4..14 digits><optional ascii modifier flags>/<inner-url>`.
        let afterWeb = pathSlice.dropFirst("/web/".count)
        guard let slashIdx = afterWeb.firstIndex(of: "/") else { return rawURL }
        let stampToken = afterWeb[..<slashIdx]
        let digitPrefix = stampToken.prefix(while: { $0.isASCII && $0.isNumber })
        let flagsSuffix = stampToken.dropFirst(digitPrefix.count)
        guard digitPrefix.count >= 4, digitPrefix.count <= 14,
              flagsSuffix.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || $0 == "_" }) else {
            return rawURL
        }

        let inner = String(afterWeb[afterWeb.index(after: slashIdx)...])
        let innerLower = inner.lowercased()
        if innerLower.hasPrefix("https://") {
            return "http://" + inner.dropFirst("https://".count)
        }
        if innerLower.hasPrefix("http://") {
            return inner
        }
        return rawURL
    }
}
