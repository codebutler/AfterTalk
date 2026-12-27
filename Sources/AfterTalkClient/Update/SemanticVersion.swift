// SemanticVersion.swift
// AfterTalkClient
//
// Semantic Versioning 2.0.0 parsing and precedence comparison used by the
// channel-aware update checker (`UpdateCheckService`) to decide whether the
// release advertised in `latest.json` is newer than the running build.
//
// Specification: https://semver.org/spec/v2.0.0.html (§2 normal version,
// §9 pre-release, §10 build metadata, §11 precedence).

import Foundation

/// A Semantic Versioning 2.0.0 version (`MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD]`).
///
/// Parsing is intentionally lenient in two places so real-world AfterTalk version strings
/// round-trip cleanly:
/// - A leading `v`/`V` (Git tag form, e.g. `v1.2.0`) is ignored.
/// - Missing minor/patch components are treated as `0` (`CFBundleShortVersionString` values
///   such as `1.0` become `1.0.0`).
///
/// Precedence follows SemVer 2.0.0 §11 exactly: build metadata (§10) is ignored for both
/// ordering and equality, and a pre-release version has lower precedence than the associated
/// normal version (`1.0.0-beta.2 < 1.0.0`).
public struct SemanticVersion: Sendable, Hashable, Comparable, Codable, CustomStringConvertible {
    /// A single dot-separated pre-release identifier (SemVer 2.0.0 §9).
    public enum PrereleaseIdentifier: Sendable, Hashable, Comparable, CustomStringConvertible {
        /// Identifier consisting only of digits, compared numerically (§11.4.1).
        case numeric(UInt64)
        /// Identifier containing letters or hyphens, compared lexically in ASCII order (§11.4.2).
        case alphanumeric(String)

        public var description: String {
            switch self {
            case .numeric(let value): return String(value)
            case .alphanumeric(let value): return value
            }
        }

        /// SemVer 2.0.0 §11.4.3: numeric identifiers always have lower precedence than
        /// alphanumeric identifiers.
        public static func < (lhs: PrereleaseIdentifier, rhs: PrereleaseIdentifier) -> Bool {
            switch (lhs, rhs) {
            case let (.numeric(a), .numeric(b)):
                return a < b
            case let (.alphanumeric(a), .alphanumeric(b)):
                // ASCII (byte-wise) ordering, not locale-aware collation.
                return Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8))
            case (.numeric, .alphanumeric):
                return true
            case (.alphanumeric, .numeric):
                return false
            }
        }
    }

    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [PrereleaseIdentifier]
    public let buildMetadata: [String]

    /// Creates a version from explicit components.
    public init(
        major: Int,
        minor: Int = 0,
        patch: Int = 0,
        prerelease: [PrereleaseIdentifier] = [],
        buildMetadata: [String] = []
    ) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease
        self.buildMetadata = buildMetadata
    }

    /// Parses a SemVer string, returning `nil` when it is not a valid version.
    ///
    /// Accepted forms: `1`, `1.2`, `1.2.3`, `v1.2.3`, `1.2.3-beta.1`, `1.2.3+exp.sha.5114f85`,
    /// `1.2.3-rc.1+build.7`. Surrounding whitespace is trimmed.
    public init?(_ rawString: String) {
        var text = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.first == "v" || text.first == "V" {
            text.removeFirst()
        }
        guard !text.isEmpty else { return nil }

        // §10: build metadata follows the first "+"; it never participates in precedence.
        var build: [String] = []
        if let plus = text.firstIndex(of: "+") {
            let buildPart = String(text[text.index(after: plus)...])
            text = String(text[..<plus])
            let identifiers = buildPart.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !identifiers.isEmpty,
                  identifiers.allSatisfy({ !$0.isEmpty && $0.allSatisfy(Self.isIdentifierCharacter) }) else {
                return nil
            }
            build = identifiers
        }

        // §9: the pre-release section follows the first "-" after the normal version.
        var pre: [PrereleaseIdentifier] = []
        if let dash = text.firstIndex(of: "-") {
            let prePart = String(text[text.index(after: dash)...])
            text = String(text[..<dash])
            let identifiers = prePart.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !identifiers.isEmpty else { return nil }
            for identifier in identifiers {
                guard !identifier.isEmpty, identifier.allSatisfy(Self.isIdentifierCharacter) else { return nil }
                if identifier.allSatisfy(\.isASCIIDigit) {
                    // §9: numeric identifiers MUST NOT include leading zeroes.
                    guard identifier == "0" || identifier.first != "0",
                          let value = UInt64(identifier) else { return nil }
                    pre.append(.numeric(value))
                } else {
                    pre.append(.alphanumeric(identifier))
                }
            }
        }

        // §2: MAJOR.MINOR.PATCH are non-negative integers (minor/patch default to 0 here).
        let core = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard (1...3).contains(core.count) else { return nil }
        var numbers: [Int] = []
        for component in core {
            guard !component.isEmpty,
                  component.allSatisfy(\.isASCIIDigit),
                  let value = Int(component) else { return nil }
            numbers.append(value)
        }
        while numbers.count < 3 { numbers.append(0) }

        self.init(major: numbers[0], minor: numbers[1], patch: numbers[2], prerelease: pre, buildMetadata: build)
    }

    /// `true` when the version carries a pre-release section (e.g. `1.3.0-beta.1`).
    public var isPrerelease: Bool { !prerelease.isEmpty }

    /// Canonical SemVer string (`1.2.3-beta.1+build.5`).
    public var description: String {
        var result = "\(major).\(minor).\(patch)"
        if !prerelease.isEmpty {
            result += "-" + prerelease.map(\.description).joined(separator: ".")
        }
        if !buildMetadata.isEmpty {
            result += "+" + buildMetadata.joined(separator: ".")
        }
        return result
    }

    // MARK: Equatable / Hashable (build metadata ignored per §10)

    public static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        lhs.major == rhs.major && lhs.minor == rhs.minor && lhs.patch == rhs.patch
            && lhs.prerelease == rhs.prerelease
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(major)
        hasher.combine(minor)
        hasher.combine(patch)
        hasher.combine(prerelease)
    }

    // MARK: Comparable (§11)

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        // §11.2: compare MAJOR, MINOR, PATCH numerically, left to right.
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // §11.3: a pre-release version has lower precedence than the normal version.
        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true): return false
        case (false, true): return true
        case (true, false): return false
        case (false, false): break
        }

        // §11.4: compare identifiers left to right; a larger set wins when all preceding are equal.
        for (a, b) in zip(lhs.prerelease, rhs.prerelease) where a != b {
            return a < b
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }

    // MARK: Codable (encoded as the canonical string)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = SemanticVersion(raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid Semantic Version string: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    /// SemVer 2.0.0 §9/§10 identifier alphabet: `[0-9A-Za-z-]`.
    private static func isIdentifierCharacter(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return (0x30...0x39).contains(ascii)      // 0-9
            || (0x41...0x5A).contains(ascii)      // A-Z
            || (0x61...0x7A).contains(ascii)      // a-z
            || ascii == 0x2D                      // "-"
    }
}

private extension Character {
    /// ASCII `0`–`9` only (excludes other Unicode decimal digits such as Arabic-Indic numerals).
    var isASCIIDigit: Bool {
        guard let ascii = asciiValue else { return false }
        return (0x30...0x39).contains(ascii)
    }
}
