// PathSeparators.swift
// Utilities
//
// Finding path separators in names the way a file system does.

/// A `Character` can be several code points: "/" followed by a combining accent is one `Character`, and it is
/// not equal to "/". A file system looks at bytes and still sees the separator. So names that become part of a
/// path are searched, changed and split with these, and not with `contains`, `map` or `split` of `String`.
extension StringProtocol {
    /// Whether the string has any of the ASCII characters in `characters`, whatever follows them.
    public func containsASCII(anyOf characters: StaticString) -> Bool {
        let wanted = String(describing: characters).utf8
        return utf8.contains { wanted.contains($0) }
    }

    /// The string with each code point replaced. Those for which `transform` returns nil are left out.
    public func replacingScalars(_ transform: (Unicode.Scalar) -> Unicode.Scalar?) -> String {
        var result = String.UnicodeScalarView()
        result.append(contentsOf: unicodeScalars.lazy.compactMap(transform))
        return String(result)
    }

    /// The parts between every `separator`.
    public func splitScalars(
        separator: Unicode.Scalar, omittingEmptySubsequences: Bool = true
    ) -> [String] {
        unicodeScalars.split(separator: separator, omittingEmptySubsequences: omittingEmptySubsequences)
            .map { String(String.UnicodeScalarView($0)) }
    }
}
