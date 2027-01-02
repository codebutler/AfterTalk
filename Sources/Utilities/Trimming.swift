// Trimming.swift
// Utilities

/// The one way to remove white space from both ends of a text.
///
/// Each of these looks at single Unicode scalars, so a line end of CR and LF is removed like any other.
/// They need no `CharacterSet`, which the browser build does not have.
extension StringProtocol {
    /// This text without white space and line ends at both ends, as Unicode defines them. That includes
    /// the no-break space. Use it for names and settings that a person typed.
    public func trimmingWhitespace() -> String {
        trimmingScalars { $0.properties.isWhitespace }
    }

    /// This text without spaces, tabs, CR and LF at both ends. Use it for file formats and protocols,
    /// where other white space can be part of the value.
    public func trimmingASCIIWhitespace() -> String {
        trimmingScalars { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" }
    }

    /// This text without spaces and tabs at both ends. Use it where a line end has a meaning.
    public func trimmingSpacesAndTabs() -> String {
        trimmingScalars { $0 == " " || $0 == "\t" }
    }

    private func trimmingScalars(_ isRemoved: (Unicode.Scalar) -> Bool) -> String {
        let scalars = unicodeScalars
        guard let first = scalars.firstIndex(where: { !isRemoved($0) }),
              let last = scalars.lastIndex(where: { !isRemoved($0) }) else { return "" }
        return String(String.UnicodeScalarView(scalars[first...last]))
    }
}
