// ToolCallSummary.swift
// Utilities
//
// The one line that the MCP Activity window shows for a call from an AI assistant.

/// Says what a tool call acted on, from its arguments.
///
/// Used by the MCP server and by the web demo, whose argument types differ.
public enum ToolCallSummary {
    /// Arguments that say what the call acted on. They come first, in this order.
    private static let subjects = [
        "action", "path", "target", "source", "destination", "printer", "saved_server", "host", "computer", "volume",
    ]

    /// Arguments that are left out: the content of files and messages, pictures, and what may hold a password.
    private static func isPrivate(_ name: String) -> Bool {
        let name = name.lowercased()
        return name.contains("password") || name.contains("content") || name.contains("base64") || name.contains("secret")
            || ["text", "turn_server", "data"].contains(name)
    }

    /// The names of the arguments worth showing, the most telling first.
    public static func shownNames(_ names: some Sequence<String>) -> [String] {
        let names = Set(names).filter { !isPrivate($0) }
        return subjects.filter(names.contains) + names.subtracting(subjects).sorted()
    }

    /// Joins arguments in the order of ``shownNames(_:)``. Those after the sixth are left out.
    public static func text(_ arguments: [(name: String, value: String)]) -> String {
        arguments.prefix(6).map { "\($0.name)=\(line($0.value, limit: 80))" }.joined(separator: ", ")
    }

    /// `text` as one line of at most `limit` characters.
    public static func line(_ text: String, limit: Int) -> String {
        let start = String(text.prefix(limit + 1))
        let oneLine = String(start.map { $0.isNewline || $0 == "\t" ? " " : $0 })
        return oneLine.sanitizedForDisplay().truncated(to: limit)
    }
}
