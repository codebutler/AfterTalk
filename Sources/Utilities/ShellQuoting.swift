// ShellQuoting.swift
// Utilities
//
// Text as one word of a POSIX shell command.

extension String {
    /// The text in single quotes (POSIX.1-2017 XCU §2.2.2), where the shell takes every byte as it is. A `'` of
    /// the text closes the quotes, stands escaped, and opens them again: `'\''`.
    ///
    /// This goes by code points, as the shell does: a `Character` can be a `'` together with an accent, which
    /// does not equal `'`.
    public var shellSingleQuoted: String {
        var quoted = String.UnicodeScalarView("'".unicodeScalars)
        for scalar in unicodeScalars {
            if scalar == "'" {
                quoted.append(contentsOf: "'\\''".unicodeScalars)
            } else {
                quoted.append(scalar)
            }
        }
        quoted.append("'")
        return String(quoted)
    }
}
