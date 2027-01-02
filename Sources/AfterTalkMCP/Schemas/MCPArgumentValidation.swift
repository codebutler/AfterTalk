// MCPArgumentValidation.swift
// AfterTalkMCP
//
// Shared range, environment-variable, and host-path checks for caller-supplied MCP tool arguments.
// Every value here comes from an MCP client, so no conversion may trap: one bad call would end the
// desktop app or daemon together with all its sessions.

#if !os(WASI)
import AfterTalkDaemon
import Foundation
import Utilities

/// Range-checked conversions for numeric MCP tool arguments.
enum MCPArgument {
    /// Longest wait a single tool call may ask for.
    static let maximumSeconds: Double = 86_400

    /// Converts caller-supplied seconds to a duration between `minimumMilliseconds` and 24 hours.
    static func duration(seconds: Double, minimumMilliseconds: Int = 0) -> Duration {
        .milliseconds(max(minimumMilliseconds, milliseconds(seconds: seconds)))
    }

    /// Limits caller-supplied seconds to 0 seconds through 24 hours.
    static func boundedSeconds(_ seconds: Double) -> Double {
        seconds.isNaN ? 0 : min(max(seconds, 0), maximumSeconds)
    }

    /// Converts caller-supplied seconds to whole milliseconds, limited to 0 seconds through 24 hours.
    static func milliseconds(seconds: Double) -> Int {
        Int((boundedSeconds(seconds) * 1000.0).rounded())
    }

    /// How long to wait for a remote screen to stop changing, from 50 ms to 5 s. The session is locked for other
    /// calls meanwhile.
    static func settleMilliseconds(_ raw: Int?, default fallback: Int) -> Int {
        min(max(raw ?? fallback, 50), 5000)
    }

    /// Decodes a piece of a UTF-8 text whose first and last characters may have been cut.
    ///
    /// A character has up to three continuation bytes (`10xxxxxx`) after its first byte (RFC 3629, §3), so
    /// at most three bytes are dropped at each end. Returns `nil` when the rest is not UTF-8.
    /// `unfinishedBytes` is how many were dropped at the end; the next piece should start with them.
    static func utf8Text(inWindow bytes: Data) -> (text: String, unfinishedBytes: Int)? {
        let start = bytes.prefix(3).prefix { $0 & 0xC0 == 0x80 }.count
        var window = bytes.dropFirst(start)
        if let text = String(data: window, encoding: .utf8) { return (text, 0) }
        guard let last = window.lastIndex(where: { $0 & 0xC0 != 0x80 }), window.endIndex - last <= 3 else { return nil }
        // Only a character that is really unfinished may be dropped.
        let length = switch window[last] {
        case 0xC2...0xDF: 2
        case 0xE0...0xEF: 3
        case 0xF0...0xF4: 4
        default: 1
        }
        guard window.endIndex - last < length else { return nil }
        let unfinished = window.endIndex - last
        window = window[..<last]
        return String(data: window, encoding: .utf8).map { ($0, unfinished) }
    }

    /// Returns `raw` (or `fallback` when omitted) as a UDP/TCP port. `0` asks for an ephemeral port.
    static func port(_ raw: Int?, name: String, default fallback: UInt16) throws -> UInt16 {
        guard let raw else { return fallback }
        guard let port = UInt16(exactly: raw) else {
            throw AfterTalkMCPError.invalidArgument("'\(name)' must be a port between 0 and 65535 (got \(raw)).")
        }
        return port
    }

    /// Returns `raw` (or `fallback` when omitted) as an unsigned 32-bit value.
    static func uint32(_ raw: Int?, name: String, default fallback: UInt32) throws -> UInt32 {
        try integer(raw, name: name, default: fallback)
    }

    /// Returns `raw` (or `fallback` when omitted) as a `T` within `range`. A number that does not
    /// fit is refused: quietly using the nearest one starts a service on another node or network
    /// than the caller asked for.
    static func integer<T: FixedWidthInteger & Sendable>(
        _ raw: Int?, name: String, default fallback: T, in range: ClosedRange<T> = T.min...T.max
    ) throws -> T {
        try optionalInteger(raw, name: name, in: range) ?? fallback
    }

    /// ``integer(_:name:default:in:)`` for a field without a default.
    static func optionalInteger<T: FixedWidthInteger & Sendable>(
        _ raw: Int?, name: String, in range: ClosedRange<T> = T.min...T.max
    ) throws -> T? {
        guard let raw else { return nil }
        guard let value = T(exactly: raw), range.contains(value) else {
            throw AfterTalkMCPError.invalidArgument(
                "'\(name)' must be between \(range.lowerBound) and \(range.upperBound) (got \(raw))."
            )
        }
        return value
    }

    /// The part of `data` that starts at `offset` and holds at most `length` bytes.
    static func window(of data: Data, offset: Int, length: Int) -> Data {
        Data(data.dropFirst(max(0, offset)).prefix(max(0, length)))
    }
}

/// Reads secrets that an MCP client refers to by environment variable name.
///
/// The client also chooses the server the secret is sent to, so only variables that were set for
/// AfterTalk may be named. Otherwise any client, even a read-only one, could send for example
/// `AWS_SECRET_ACCESS_KEY` to a server of its choice.
public enum MCPCredentialEnvironment {
    /// Required prefix of every variable name an MCP client may refer to.
    public static let requiredPrefix = "AFTERTALK_"

    /// Whether an MCP client may refer to the variable `name`.
    public static func isAllowed(_ name: String) -> Bool {
        name.hasPrefix(requiredPrefix)
    }

    /// Returns the value of `name`; throws when the name is not allowed or the variable is not set,
    /// or during a call that may not use stored passwords (``MCPStoredSecrets``).
    public static func value(named name: String, argument: String) throws -> String {
        try MCPStoredSecrets.require(for: "'\(argument)'")
        guard isAllowed(name) else {
            throw AfterTalkMCPError.invalidArgument(
                "'\(argument)' can only name an environment variable that begins with \(requiredPrefix) (got '\(name)')."
            )
        }
        guard let value = ProcessInfo.processInfo.environment[name] else {
            throw AfterTalkMCPError.invalidArgument("Environment variable '\(name)' (from '\(argument)') is not set.")
        }
        return value
    }
}

/// Whether the current tool call may use passwords that this computer holds: environment variables,
/// saved servers and the macOS Keychain.
///
/// Calls by read-only clients may not. Signing in to a server is not a mutating call, and the client
/// chooses the server, so it could otherwise have a password it never saw sent to a host it controls.
/// ``MCPToolRegistrar`` sets the value for each call.
enum MCPStoredSecrets {
    @TaskLocal static var areAllowed = true

    /// Throws when the current call may not use the stored password that `source` refers to.
    static func require(for source: String) throws {
        guard areAllowed else {
            throw AfterTalkMCPError.accessDenied(
                "Read-only clients cannot use passwords stored on this computer (\(source)). Pass credentials.password, or credentials.mode \"guest\"."
            )
        }
    }
}

/// Limits host file access to a set of folders.
enum MCPLocalPathGuard {
    /// Returns the path to use for `rawPath`, or throws when it is outside `allowedRoots` or one of
    /// `privatePaths`.
    ///
    /// Without roots and private paths there is no limit. Otherwise symbolic links are followed first and
    /// the resolved path is returned, so a link inside an allowed folder cannot lead out of it.
    static func resolve(_ rawPath: String, allowedRoots: [String]?, privatePaths: [String] = []) throws -> String {
        let expanded = MCPPathNormalizer.expandLocalPath(rawPath)
        guard allowedRoots != nil || !privatePaths.isEmpty else { return expanded }
        let resolvedURL = URL(fileURLWithPath: expanded).resolvingExistingSymlinks
        guard !resolvedURL.isSymbolicLinkItself else {
            throw AfterTalkMCPError.accessDenied("'\(rawPath)' is a symbolic link to a file that does not exist.")
        }
        let resolved = resolvedURL.path
        guard !privatePaths.contains(where: { DaemonPrivateFiles.isPath(resolved, in: $0) }) else {
            throw AfterTalkMCPError.accessDenied("'\(rawPath)' belongs to this host's own configuration and keys.")
        }
        guard let allowedRoots else { return resolved }
        let isAllowed = allowedRoots.contains { root in
            DaemonPrivateFiles.isPath(
                resolved, inAllowedFolder: URL(fileURLWithPath: MCPPathNormalizer.expandLocalPath(root)).resolvingExistingSymlinks.path
            )
        }
        guard isAllowed else {
            throw AfterTalkMCPError.accessDenied(
                "'\(rawPath)' is outside the folders this host allows remote clients to use (allowed_browse_roots)."
            )
        }
        return resolved
    }
}
#endif
