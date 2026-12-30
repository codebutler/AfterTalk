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

/// Structured Gregorian `(year, month, day)` components for a Wayback Machine
/// `YYYYMMDD` date pin (`1996` through the current year), with automatic leap-year
/// and month-length day clamping.
public struct WaybackDateComponents: Sendable, Equatable {
    /// Internet Archive Wayback Machine founding year.
    public static let minYear = 1996

    /// English month labels ordered January (`1`) through December (`12`).
    public static let monthNames: [String] = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December",
    ]

    /// Zero-padded two-digit ISO month strings (`"01"` through `"12"`).
    public static let paddedMonths: [String] = (1...12).map { $0 < 10 ? "0\($0)" : "\($0)" }

    /// Zero-padded two-digit ISO day strings (`"01"` through `"28"`/`"29"`/`"30"`/`"31"`) for the given `(year, month)`.
    public static func paddedDays(year: Int, month: Int) -> [String] {
        (1...daysInMonth(year: year, month: month)).map { $0 < 10 ? "0\($0)" : "\($0)" }
    }

    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int, maxYear: Int = Self.defaultMaxYear) {
        let upperYear = max(Self.minYear, maxYear)
        let clampedYear = min(max(year, Self.minYear), upperYear)
        let clampedMonth = min(max(month, 1), 12)
        let maxDay = Self.daysInMonth(year: clampedYear, month: clampedMonth)
        self.year = clampedYear
        self.month = clampedMonth
        self.day = min(max(day, 1), maxDay)
    }

    /// Current Gregorian calendar year (at least `2026`).
    public static var defaultMaxYear: Int {
        max(2026, Calendar(identifier: .gregorian).component(.year, from: Date()))
    }

    /// Exact number of days in the specified Gregorian `(year, month)` accounting for leap years.
    public static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12:
            return 31
        case 4, 6, 9, 11:
            return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default:
            return 31
        }
    }

    /// Parses a Wayback timestamp pin (`YYYY`, `YYYYMM`, `YYYYMMDD`, or `YYYYMMDDhhmmss`)
    /// into clamped Gregorian components, falling back to `1999-12-31` if invalid.
    public static func parse(_ raw: String, maxYear: Int = Self.defaultMaxYear) -> WaybackDateComponents {
        let digits = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard digits.count >= 4,
              digits.allSatisfy(\.isNumber),
              let parsedYear = Int(digits.prefix(4)),
              parsedYear >= Self.minYear else {
            return WaybackDateComponents(year: 1999, month: 12, day: 31, maxYear: maxYear)
        }
        let upperYear = max(Self.minYear, maxYear)
        let year = min(max(parsedYear, Self.minYear), upperYear)

        let month: Int
        if digits.count >= 6 {
            let mStart = digits.index(digits.startIndex, offsetBy: 4)
            let mEnd = digits.index(mStart, offsetBy: 2)
            month = min(max(Int(digits[mStart..<mEnd]) ?? 12, 1), 12)
        } else {
            month = 12
        }

        let maxDay = Self.daysInMonth(year: year, month: month)
        let day: Int
        if digits.count >= 8 {
            let dStart = digits.index(digits.startIndex, offsetBy: 6)
            let dEnd = digits.index(dStart, offsetBy: 2)
            day = min(max(Int(digits[dStart..<dEnd]) ?? maxDay, 1), maxDay)
        } else {
            day = maxDay
        }

        return WaybackDateComponents(year: year, month: month, day: day, maxYear: maxYear)
    }

    /// Formats the clamped components back to an 8-digit Wayback `YYYYMMDD` date pin.
    public var yyyymmdd: String {
        let clampedDay = min(max(day, 1), Self.daysInMonth(year: year, month: month))
        let mStr = month < 10 ? "0\(month)" : "\(month)"
        let dStr = clampedDay < 10 ? "0\(clampedDay)" : "\(clampedDay)"
        return "\(year)\(mStr)\(dStr)"
    }
}
