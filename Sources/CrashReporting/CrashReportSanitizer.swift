// CrashReportSanitizer.swift
// CrashReporting
//
// Shared PII & sensitive-data scrubber used by BOTH macOS `sentry-cocoa` (`beforeSend`)
// and Linux Sentry Envelope crash reports.
//
// Implemented as a deterministic, real character-stream scanner/lexer (zero regex chains)
// so nested/grammar-defined structures (URLs, paths, IPv4/IPv6, NBP tuples, AppleTalk
// addresses, CLI flags, key=value pairs) are redacted accurately without catastrophic
// backtracking or mangling legitimate OS/app versions.

import Foundation
import Utilities
#if os(macOS) && canImport(SentryWithoutUIKit)
public import SentryWithoutUIKit
#elseif os(macOS) && canImport(Sentry)
public import Sentry
#endif

// MARK: - Crash Report Sanitizer

/// Removes personal data from crash reports.
///
/// Strips PII, credentials, network addresses, hostnames, AppleTalk names/zones, peer IDs,
/// home directory usernames, and CLI arguments from crash reports before transmission.
///
/// Privacy invariants enforced on every outgoing crash report (macOS & Linux):
/// - `sendDefaultPii = false` (no IP, no user object, no device hostname/serverName).
/// - Home directory prefixes (`/Users/<name>/`, `/home/<name>/`, `C:\Users\<name>\`) → `~/`.
/// - Volume names, and the user name before them (`/Volumes/<volume>/`, `/media/<name>/<volume>/`) → `[REDACTED]`.
/// - Values labelled as a host, server, user, password and so on, as `key=value` or `key: value` → `[REDACTED]`.
///   Internet host names without such a label stay: nothing tells them from type and module names like
///   `Foundation.URLError`. Names under `.local` and `.ts.net` are recognized.
/// - IPv4 and IPv6 addresses → `[REDACTED_IP]`.
/// - AppleTalk `net.node.socket` addresses → `[REDACTED_APPLETALK]`.
/// - AppleTalk NBP names (`Object:Type@Zone`) → `[REDACTED_NBP]`.
/// - AFP / AFT / EPPC / PAP / SMB / Timbuktu / AfterTalk URLs and URL `user:pass@`
///   credentials → `[REDACTED]` / `[REDACTED_CREDENTIALS]@`.
/// - Tailscale (`*.ts.net`) and mDNS/Bonjour (`*.local`) hostnames → `[REDACTED_HOST]`.
/// - Nostr P2P peer keys (`npub1…`, `nsec1…`) and peer IDs → `[REDACTED_PEER]`.
/// - Command-line arguments, environment variables, local frame variables, breadcrumbs,
///   and arbitrary `extra` payloads are completely stripped.
public enum CrashReportSanitizer {
    /// Strict allowlist of non-PII tag keys permitted on outgoing crash events.
    public static let allowedTagKeys: Set<String> = [
        "component",
        "os",
        "arch",
        "signal",
    ]

    /// Known Classic Mac OS AppleTalk NBP entity types used to recognize `Object:Type@Zone`
    /// tuples unambiguously without false positives on C++ / Swift symbols.
    private static let knownNBPTypes = Locked<Set<String>>([
        "afpserver",
        "workstation",
        "timelord",
        "ppctoolbox",
        "ipgateway",
        "netcommander",
        "timbuktu",
        "appletalk",
        "macintosh",
        "sharedfolder",
        "netboot",
        "arap",
        "snmppower",
    ])

    /// Adds the NBP types of printers, so that their names are redacted too. Programs that deal with printers call it
    /// before ``CrashReportingService/startIfAllowed(config:store:environment:isDebugBuild:linuxUploadTransport:)``.
    ///
    /// This module doesn't know the printers itself, because the Finder extension and the helper use it too.
    public static func addNBPTypes(_ types: [String]) {
        knownNBPTypes.withLock { $0.formUnion(types.map { $0.lowercased() }) }
    }

    /// URL schemes whose entire authority/path may contain hostnames, server names,
    /// AppleTalk addresses, share names, or invite tokens.
    private static let sensitiveURLSchemes: Set<String> = [
        "afp",
        "aft",
        "aft+at",
        "eppc",
        "pap",
        "smb",
        "cifs",
        "timbuktu",
        "aftertalk",
        "vnc",
        "ssh",
        "sftp",
    ]

    /// Key-value parameter names whose values must always be redacted.
    private static let sensitiveKeyNames: Set<String> = [
        "password",
        "passwd",
        "pass",
        "pwd",
        "secret",
        "token",
        "auth",
        "apikey",
        "api_key",
        "username",
        "user",
        "login",
        "peer_id",
        "peerid",
        "invite",
        "server",
        "hostname",
        "host",
        "zone",
        "nbp",
        "ip",
        "addr",
        "address",
        "sls",
    ]

    /// CLI flags whose following argument must be redacted if command text appears in a message.
    private static let sensitiveCLIFlags: Set<String> = [
        "--password", "-p",
        "--user", "--username", "-u",
        "--host", "--server", "-h",
        "--zone", "-z",
        "--peer", "--peer-id",
        "--invite",
        "--token", "--secret",
        "--volume",
        "--interface", "-i",
        "--dsn",
    ]

    /// Context keywords immediately preceding a 3-part dotted `net.node.socket` AppleTalk address.
    private static let appleTalkContextKeywords: Set<String> = [
        "appletalk", "at", "ddp", "nbp", "asp", "atp", "adsp", "pap", "zip",
        "sls", "node", "addr", "address", "server", "client", "peer", "dest", "src",
    ]

    // MARK: - String & Path Sanitization

    /// Sanitizes an arbitrary free-text string (exception message, symbol/path line, tag value)
    /// using a deterministic multi-pass scanner (no regexes).
    public static func sanitizeString(_ input: String) -> String {
        guard !input.isEmpty else { return input }

        // The passes below end a name at a quote. The apostrophe in "Jane's Mac" isn't one.
        var text = hideApostrophes(input)
        // Pass 1: Sensitive URLs and embedded user:pass@ URL credentials
        text = redactURLsAndCredentials(text)
        // Pass 2: Home directory prefixes (/Users/<name>/, /home/<name>/, C:\Users\<name>\)
        text = redactHomeDirectories(text)
        // Pass 3: AppleTalk NBP tuples (Object:Type@Zone)
        text = redactNBPTuples(text)
        // Pass 4: CLI flags (--password foo, --host bar, etc.) and key=value secrets/peer IDs
        text = redactCLIFlagsAndKeyValues(text)
        // Pass 5: Token-level redaction (IPv6, IPv4, AppleTalk net.node.socket, Tailscale/mDNS hosts, Nostr npub/nsec)
        text = redactNetworkAndPeerTokens(text)
        return text.replacingOccurrences(of: String(hiddenApostrophe), with: "'")
    }

    /// Stands for an apostrophe inside a word while the passes run. From Unicode's private use area, so that no text
    /// has it.
    private static let hiddenApostrophe: Character = "\u{E027}"

    /// Replaces every `'` that belongs to a word by ``hiddenApostrophe``: one between two letters or digits ("Jane's"),
    /// and one after a word when no quote is open ("James' Mac").
    private static func hideApostrophes(_ input: String) -> String {
        guard input.contains("'") else { return input }
        var chars = Array(input)
        var isQuoteOpen = false
        for i in chars.indices where chars[i] == "'" {
            let followsWord = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber)
            let precedesWord = i + 1 < chars.count && (chars[i + 1].isLetter || chars[i + 1].isNumber)
            if followsWord && (precedesWord || !isQuoteOpen) {
                chars[i] = hiddenApostrophe
            } else {
                isQuoteOpen.toggle()
            }
        }
        return String(chars)
    }

    /// Sanitizes a filesystem path, replacing home directory prefixes with `~/` and redacting
    /// any embedded IPs, hostnames, or AppleTalk identifiers.
    public static func sanitizePath(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        return sanitizeString(redactHomeDirectories(hideApostrophes(path)))
    }

    // MARK: - Pass 1: URLs & Credentials

    private static func redactURLsAndCredentials(_ input: String) -> String {
        let chars = Array(input)
        let n = chars.count
        var out = String()
        out.reserveCapacity(n)
        var i = 0

        while i < n {
            // Check for `scheme://`
            if isSchemeStart(chars[i]) {
                var j = i + 1
                while j < n && isSchemeChar(chars[j]) {
                    j += 1
                }
                if j + 2 < n && chars[j] == ":" && chars[j + 1] == "/" && chars[j + 2] == "/" {
                    let scheme = String(chars[i..<j]).lowercased()
                    // Scan to end of URL token
                    var end = j + 3
                    while end < n && !isURLTerminator(chars[end]) {
                        end += 1
                    }
                    // Trim trailing punctuation like `.`, `,`, `)`, `]`
                    var cleanEnd = end
                    while cleanEnd > j + 3 && isTrailingPunctuation(chars[cleanEnd - 1]) {
                        cleanEnd -= 1
                    }

                    if sensitiveURLSchemes.contains(scheme) {
                        out.append(scheme)
                        out.append("://[REDACTED]")
                        i = cleanEnd
                        continue
                    } else if scheme == "http" || scheme == "https" || scheme == "ws" || scheme == "wss" {
                        // Strip any `user:pass@` inside authority, keep rest for host/IP scrubbing.
                        let authorityStart = j + 3
                        var authorityEnd = authorityStart
                        while authorityEnd < cleanEnd && chars[authorityEnd] != "/" && chars[authorityEnd] != "?" && chars[authorityEnd] != "#" {
                            authorityEnd += 1
                        }
                        if let atIdx = chars[authorityStart..<authorityEnd].lastIndex(of: "@") {
                            out.append(contentsOf: chars[i..<authorityStart])
                            out.append("[REDACTED_CREDENTIALS]@")
                            out.append(contentsOf: chars[(atIdx + 1)..<cleanEnd])
                            i = cleanEnd
                            continue
                        }
                    }
                }
            }

            // Also catch bare `user:pass@host` outside explicit `scheme://`
            if isCredChar(chars[i]) && (i == 0 || isTokenBoundary(chars[i - 1])) {
                if let match = matchBareUserPassAt(chars, from: i) {
                    out.append("[REDACTED_CREDENTIALS]@")
                    i = match.afterAt
                    continue
                }
            }

            out.append(chars[i])
            i += 1
        }
        return out
    }

    private struct BareCredMatch {
        let afterAt: Int
    }

    /// Matches `<user>:<pass>@` where neither user nor pass is empty and `@` is followed by a hostname char.
    private static func matchBareUserPassAt(_ chars: [Character], from start: Int) -> BareCredMatch? {
        let n = chars.count
        var i = start
        var colonIdx: Int? = nil
        while i < n && !isURLTerminator(chars[i]) && chars[i] != "/" {
            if chars[i] == ":" {
                if colonIdx == nil {
                    colonIdx = i
                } else {
                    // Second colon before `@` is more likely IPv6 or NBP (`a:b:c`), not `user:pass@`.
                    return nil
                }
            } else if chars[i] == "@" {
                guard let cIdx = colonIdx, cIdx > start, i > cIdx + 1 else {
                    return nil
                }
                // Ensure the user part is not a known NBP type or protocol keyword, and `@` precedes a host char.
                let passPart = String(chars[(cIdx + 1)..<i]).lowercased()
                if knownNBPTypes.withLock({ $0.contains(passPart) }) {
                    return nil
                }
                if i + 1 < n && (chars[i + 1].isLetter || chars[i + 1].isNumber || chars[i + 1] == "[") {
                    return BareCredMatch(afterAt: i + 1)
                }
                return nil
            }
            i += 1
        }
        return nil
    }

    // MARK: - Pass 2: Home Directory Prefixes

    private static func redactHomeDirectories(_ input: String) -> String {
        let chars = Array(input)
        let n = chars.count
        var out = String()
        out.reserveCapacity(n)
        var i = 0

        while i < n {
            // POSIX `/Users/<username>` or `/home/<username>`
            if chars[i] == "/" {
                if let replaced = matchPOSIXHomePrefix(chars, at: i, prefix: "/Users/")
                    ?? matchPOSIXHomePrefix(chars, at: i, prefix: "/home/") {
                    out.append("~")
                    if replaced.hadTrailingSlash {
                        out.append("/")
                    }
                    i = replaced.nextIndex
                    continue
                }
            }

            // Mounted volumes: `/Volumes/<volume>`, `/media/<username>/<volume>`, `/run/media/<username>/<volume>`
            if chars[i] == "/", i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber),
               let volume = matchMountedVolume(chars, at: i) {
                out.append(volume.replacement)
                i = volume.nextIndex
                continue
            }

            // Windows `<Drive>:\Users\<username>` or `<Drive>:/Users/<username>`
            if i + 9 < n && chars[i].isLetter && chars[i + 1] == ":"
                && (chars[i + 2] == "\\" || chars[i + 2] == "/") {
                let sep = chars[i + 2]
                if let replaced = matchWindowsHomePrefix(chars, at: i, separator: sep) {
                    out.append("~")
                    if replaced.hadTrailingSep {
                        out.append(sep)
                    }
                    i = replaced.nextIndex
                    continue
                }
            }

            out.append(chars[i])
            i += 1
        }
        return out
    }

    /// Matches the start of a path on a mounted volume, whose name (and on Linux the user's) says who owns it.
    private static func matchMountedVolume(_ chars: [Character], at start: Int) -> (nextIndex: Int, replacement: String)? {
        for (prefix, names) in [("/Volumes/", 1), ("/run/media/", 2), ("/media/", 2)] {
            guard chars[start...].starts(with: prefix) else { continue }
            var index = start + prefix.count
            var replacement = String(prefix.dropLast())
            for _ in 0..<names {
                // Volume names often contain spaces. Take one in only when a slash shows where the name ends.
                let limit = min(chars.count, index + 64)
                var end = index
                while end < limit, !"/\"'\n".contains(chars[end]) { end += 1 }
                if end >= limit || chars[end] != "/" {
                    end = index
                    while end < chars.count, !isPathComponentTerminator(chars[end]) { end += 1 }
                }
                guard end > index else { break }
                replacement += "/[REDACTED]"
                index = end
                guard index < chars.count, chars[index] == "/" else { break }
                index += 1
            }
            guard index > start + prefix.count else { return nil }
            if chars[index - 1] == "/" { replacement += "/" }
            return (index, replacement)
        }
        return nil
    }

    private struct HomePrefixMatch {
        let nextIndex: Int
        let hadTrailingSlash: Bool
    }

    private static func matchPOSIXHomePrefix(
        _ chars: [Character],
        at start: Int,
        prefix: String
    ) -> HomePrefixMatch? {
        let pChars = Array(prefix)
        let n = chars.count
        guard start + pChars.count < n else { return nil }
        for k in 0..<pChars.count {
            if chars[start + k] != pChars[k] {
                return nil
            }
        }
        // Scan username component until `/`, whitespace, quote, or path delimiter
        var j = start + pChars.count
        let userStart = j
        while j < n && !isPathComponentTerminator(chars[j]) {
            j += 1
        }
        guard j > userStart else { return nil }
        let username = String(chars[userStart..<j])
        // Do not scrub macOS `/Users/Shared`
        if prefix == "/Users/" && username == "Shared" {
            return nil
        }
        if j < n && chars[j] == "/" {
            return HomePrefixMatch(nextIndex: j + 1, hadTrailingSlash: true)
        }
        return HomePrefixMatch(nextIndex: j, hadTrailingSlash: false)
    }

    private struct WindowsHomeMatch {
        let nextIndex: Int
        let hadTrailingSep: Bool
    }

    private static func matchWindowsHomePrefix(
        _ chars: [Character],
        at start: Int,
        separator: Character
    ) -> WindowsHomeMatch? {
        let n = chars.count
        let literal = Array("users")
        // Expected: <drive>:<sep>Users<sep><username>
        guard start + 3 + literal.count + 1 < n else { return nil }
        for k in 0..<literal.count {
            if chars[start + 3 + k].lowercased() != String(literal[k]) {
                return nil
            }
        }
        guard chars[start + 3 + literal.count] == separator else { return nil }
        var j = start + 3 + literal.count + 1
        let userStart = j
        while j < n && chars[j] != separator && !isPathComponentTerminator(chars[j]) {
            j += 1
        }
        guard j > userStart else { return nil }
        if j < n && chars[j] == separator {
            return WindowsHomeMatch(nextIndex: j + 1, hadTrailingSep: true)
        }
        return WindowsHomeMatch(nextIndex: j, hadTrailingSep: false)
    }

    // MARK: - Pass 3: AppleTalk NBP Tuples (`Object:Type@Zone`)

    private static func redactNBPTuples(_ input: String) -> String {
        // Scan for `@` markers and inspect backwards for `Object:Type@Zone`.
        // Handles both known Classic Mac NBP types (including spaces in object/type/zone
        // when quoted or delimited) and compact `Obj:Type@Zone` tokens.
        let chars = Array(input)
        let n = chars.count
        var rangesToRedact: [Range<Int>] = []
        var lastRedactedEnd = 0

        var i = 0
        while i < n {
            if chars[i] == "@" {
                // Scan zone right of `@`
                var zoneEnd = i + 1
                if zoneEnd < n && chars[zoneEnd] == "*" {
                    zoneEnd += 1
                } else {
                    while zoneEnd < n && isNBPZoneChar(chars[zoneEnd]) {
                        zoneEnd += 1
                    }
                    // Trim trailing punctuation from zone
                    while zoneEnd > i + 1 && isTrailingPunctuation(chars[zoneEnd - 1]) {
                        zoneEnd -= 1
                    }
                }

                if zoneEnd > i + 1 {
                    // Scan backwards from `@` to find `:` separating Object and Type
                    var colonIdx: Int? = nil
                    var k = i - 1
                    while k >= lastRedactedEnd && !isNBPHardStop(chars[k]) && chars[k] != "@" {
                        if chars[k] == ":" {
                            colonIdx = k
                            break
                        }
                        k -= 1
                    }

                    if let cIdx = colonIdx, cIdx > lastRedactedEnd, cIdx + 1 < i {
                        let typeText = String(chars[(cIdx + 1)..<i]).trimmingCharacters(in: .whitespaces)
                        let typeLower = typeText.lowercased()
                        let isKnownType = knownNBPTypes.withLock { $0.contains(typeLower) }
                        let looksLikeCompactNBP = !typeText.contains(" ")
                            && !typeText.isEmpty
                            && typeText.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
                            && typeText.first?.isLetter == true
                            && (chars[i + 1] == "*" || !String(chars[(i + 1)..<zoneEnd]).contains("."))

                        if isKnownType || looksLikeCompactNBP {
                            // Scan backwards from `:` to find start of Object name
                            var objStart = cIdx
                            if isKnownType {
                                // Allow spaces inside classic Mac object names (up to hard delimiter, `@`, or prior redaction)
                                var p = cIdx - 1
                                while p >= lastRedactedEnd && !isNBPHardStop(chars[p]) && chars[p] != "@" {
                                    // Stop before `key=` or `:`
                                    if chars[p] == "=" || chars[p] == ":" {
                                        p += 1
                                        break
                                    }
                                    p -= 1
                                }
                                if p < lastRedactedEnd || isNBPHardStop(chars[p]) || chars[p] == "@" {
                                    p += 1
                                }
                                while p < cIdx && chars[p] == " " {
                                    p += 1
                                }
                                // Keep only the object name (avoid swallowing preceding sentence words like "connected to ")
                                objStart = trimLeadingProseBeforeNBPObject(chars, from: p, to: cIdx)
                            } else {
                                var p = cIdx - 1
                                while p >= lastRedactedEnd && !isTokenBoundary(chars[p]) && chars[p] != "=" && chars[p] != ":" && chars[p] != "@" {
                                    p -= 1
                                }
                                objStart = p + 1
                            }

                            if objStart < cIdx {
                                // Skip file paths or URLs while allowing Classic Mac printer/server names containing `/` (e.g., `LaserWriter 16/600`).
                                let candidateObj = String(chars[objStart..<cIdx])
                                if !candidateObj.isEmpty && !candidateObj.hasPrefix("/") && !candidateObj.contains("://") {
                                    rangesToRedact.append(objStart..<zoneEnd)
                                    lastRedactedEnd = zoneEnd
                                    i = zoneEnd
                                    continue
                                }
                            }
                        }
                    }
                }
            }
            i += 1
        }

        guard !rangesToRedact.isEmpty else { return input }
        var out = String()
        out.reserveCapacity(n)
        var cursor = 0
        for r in rangesToRedact {
            guard r.lowerBound >= cursor else { continue }
            out.append(contentsOf: chars[cursor..<r.lowerBound])
            out.append("[REDACTED_NBP]")
            cursor = r.upperBound
        }
        if cursor < n {
            out.append(contentsOf: chars[cursor..<n])
        }
        return out
    }

    /// Avoids swallowing prose words preceding an unquoted NBP object name (e.g., `"connecting to LaserWriter 16/600:LaserWriter@*"` → keeps `"connecting to "` and redacts `"LaserWriter 16/600:LaserWriter@*"`).
    private static func trimLeadingProseBeforeNBPObject(
        _ chars: [Character],
        from start: Int,
        to colonIdx: Int
    ) -> Int {
        let slice = String(chars[start..<colonIdx])
        // Common lowercase prepositions/verbs/conjunctions that introduce a server/printer name in logs/errors
        let delimiters = [" to ", " for ", " from ", " on ", " at ", " with ", " and ", " or ", " server ", " printer ", " nbp "]
        var best = start
        let lowerSlice = slice.lowercased()
        for delim in delimiters {
            if let range = lowerSlice.range(of: delim, options: .backwards) {
                let offset = lowerSlice.distance(from: lowerSlice.startIndex, to: range.upperBound)
                if start + offset > best && start + offset < colonIdx {
                    best = start + offset
                }
            }
        }
        return best
    }

    // MARK: - Pass 4: CLI Flags & Key=Value Sensitive Pairs

    private static func redactCLIFlagsAndKeyValues(_ input: String) -> String {
        let tokens = splitPreservingWhitespace(input)
        var out = String()
        out.reserveCapacity(input.count)

        var redactNextValueToken = false
        // The value of a `key: value` pair follows, or continues because its closing quote is missing so far.
        var redactLabelledValue = false
        var isInsideQuotedValue = false
        for token in tokens {
            if isInsideQuotedValue {
                if token.text.contains("\"") {
                    out.append(textAfterValue(token.text))
                    isInsideQuotedValue = false
                }
                continue
            }
            if token.isWhitespace {
                out.append(token.text)
                continue
            }
            if redactLabelledValue {
                redactLabelledValue = false
                if token.text.contains("[REDACTED") {
                    out.append(token.text)
                } else {
                    out.append("[REDACTED]")
                    isInsideQuotedValue = hasOpenQuote(token.text)
                    if !isInsideQuotedValue { out.append(textAfterValue(token.text)) }
                }
                continue
            }

            if redactNextValueToken {
                // Redact the argument to a sensitive CLI flag unless it's another flag.
                if !token.text.hasPrefix("-") {
                    out.append("[REDACTED]")
                    redactNextValueToken = false
                    continue
                }
                redactNextValueToken = false
            }

            let lower = token.text.lowercased()

            // Check `--flag=value`
            if token.text.hasPrefix("-"), let eqIdx = token.text.firstIndex(of: "=") {
                let flagPart = String(token.text[..<eqIdx]).lowercased()
                if sensitiveCLIFlags.contains(flagPart) {
                    out.append(String(token.text[...eqIdx]))
                    out.append("[REDACTED]")
                    continue
                }
            }

            // Check standalone sensitive CLI flag (`--password <next>`)
            if sensitiveCLIFlags.contains(lower) {
                out.append(token.text)
                redactNextValueToken = true
                continue
            }

            // Check `key=value` (e.g., `peer_id=abc123`, `password=secret`, `server=MyMac`) and the form Swift
            // prints, `connect(host: "jane-mac.lan")`. A value in quotes may contain spaces.
            if let sepIdx = token.text.firstIndex(where: { $0 == "=" || $0 == ":" }), sepIdx > token.text.startIndex {
                let rawKey = token.text[..<sepIdx]
                let keyStart = rawKey.lastIndex(where: { "([{\"',".contains($0) }).map { rawKey.index(after: $0) }
                let keyLower = rawKey[(keyStart ?? rawKey.startIndex)...].lowercased()
                let valueStart = token.text.index(after: sepIdx)
                if sensitiveKeyNames.contains(keyLower) {
                    let valuePart = String(token.text[valueStart...])
                    if valuePart.isEmpty {
                        redactLabelledValue = token.text[sepIdx] == ":"
                    } else if !valuePart.contains("[REDACTED") {
                        let redactionTag: String = (keyLower == "peer_id" || keyLower == "peerid" || keyLower == "invite")
                            ? "[REDACTED_PEER]"
                            : "[REDACTED]"
                        out.append(String(token.text[...sepIdx]))
                        out.append(redactionTag)
                        isInsideQuotedValue = hasOpenQuote(valuePart)
                        // Preserve any trailing delimiter like `,`, `)`, `]`, `"`
                        if !isInsideQuotedValue { out.append(textAfterValue(valuePart)) }
                        continue
                    }
                }
            }

            out.append(token.text)
        }
        return out
    }

    /// The delimiters after a value, without the quote that closes it.
    private static func textAfterValue(_ text: String) -> String {
        var rest = trailingDelimiters(of: text)
        if text.contains("\""), let quote = rest.firstIndex(of: "\"") { rest.remove(at: quote) }
        return rest
    }

    /// Whether a quoted value starts in `text` and ends in a later token.
    private static func hasOpenQuote(_ text: String) -> Bool {
        text.count(where: { $0 == "\"" }) % 2 == 1
    }

    // MARK: - Pass 5: IPv4, IPv6, AppleTalk `net.node.socket`, Tailscale/mDNS Hosts, Peer IDs

    private static func redactNetworkAndPeerTokens(_ input: String) -> String {
        let tokens = splitPreservingWhitespace(input)
        var out = String()
        out.reserveCapacity(input.count)

        var previousWordLower = ""

        for token in tokens {
            if token.isWhitespace {
                out.append(token.text)
                continue
            }

            let scrubbed = scrubSingleToken(token.text, previousWordLower: previousWordLower)
            out.append(scrubbed)

            let cleanedPrev = token.text
                .trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}<>\"'.,;:="))
                .lowercased()
            if !cleanedPrev.isEmpty {
                previousWordLower = cleanedPrev
            }
        }

        return out
    }

    /// Scrubs a single non-whitespace token (preserving surrounding punctuation/wrappers).
    private static func scrubSingleToken(_ rawToken: String, previousWordLower: String) -> String {
        // Handle tokens that already contain redaction placeholders verbatim.
        if rawToken.contains("[REDACTED") {
            return rawToken
        }

        // Handle `prefix=value` where prefix wasn't a sensitive key name (e.g., `endpoint=192.168.1.5:548`)
        if let eqIdx = rawToken.firstIndex(of: "="), eqIdx > rawToken.startIndex {
            let key = String(rawToken[..<eqIdx])
            let val = String(rawToken[rawToken.index(after: eqIdx)...])
            let keyLower = key.trimmingCharacters(in: CharacterSet(charactersIn: "([{\"'")).lowercased()
            return key + "=" + scrubSingleToken(val, previousWordLower: keyLower)
        }

        // Handle bracketed IPv6 like `[::1]` or `[fe80::1%en0]:548`
        if let bracketed = redactBracketedIPv6(rawToken) {
            return bracketed
        }

        let (lead, core, trail) = peelSurroundingPunctuation(rawToken)
        guard !core.isEmpty else { return rawToken }
        let coreLower = core.lowercased()

        // 1. Nostr P2P peer IDs / keys (`npub1...`, `nsec1...`)
        if (coreLower.hasPrefix("npub1") || coreLower.hasPrefix("nsec1")) && core.count >= 16 {
            return lead + "[REDACTED_PEER]" + trail
        }

        // 2. Tailscale MagicDNS (`*.ts.net`) & Bonjour/mDNS (`*.local`) hostnames (with optional :port)
        let hostWithoutPort = stripOptionalPort(core)
        let hostLower = hostWithoutPort.lowercased()
        if hostLower.hasSuffix(".ts.net") || hostLower.hasSuffix(".local") {
            if hostLower.count > (hostLower.hasSuffix(".ts.net") ? 7 : 6) {
                return lead + "[REDACTED_HOST]" + trail
            }
        }

        // 3. IPv4 address (with optional `:port` or `/cidr`)
        if isIPv4WithOptionalPortOrCIDR(core) {
            return lead + "[REDACTED_IP]" + trail
        }

        // 4. Bare IPv6 address (with optional `%zone` or `/prefix`)
        if isBareIPv6(core) {
            return lead + "[REDACTED_IP]" + trail
        }

        // 5. AppleTalk `net.node.socket` address (e.g., `65280.128.254` or contextual `42.10.252`)
        if isAppleTalkAddress(core, previousWordLower: previousWordLower) {
            return lead + "[REDACTED_APPLETALK]" + trail
        }

        // 6. Path or slash-separated segments containing an IP, Tailscale host, or AppleTalk address
        //    (e.g., `http://192.168.1.50:8080/api` or `en0/65280.128.254/MacintoshHD`)
        if core.contains("/") {
            let parts = core.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            var changed = false
            var newParts: [String] = []
            newParts.reserveCapacity(parts.count)
            for (idx, part) in parts.enumerated() {
                let prevPart = idx > 0 ? parts[idx - 1].lowercased() : previousWordLower
                let scrubbedPart = scrubSingleToken(part, previousWordLower: prevPart)
                if scrubbedPart != part {
                    changed = true
                }
                newParts.append(scrubbedPart)
            }
            if changed {
                return lead + newParts.joined(separator: "/") + trail
            }
        }

        return rawToken
    }

    private static func redactBracketedIPv6(_ token: String) -> String? {
        guard let open = token.firstIndex(of: "["),
              let close = token[token.index(after: open)...].firstIndex(of: "]") else {
            return nil
        }
        let inside = String(token[token.index(after: open)..<close])
        guard isBareIPv6(inside) else { return nil }
        let prefix = String(token[..<open])
        var suffixStart = token.index(after: close)
        // Consume optional `:port` immediately after `]`
        if suffixStart < token.endIndex && token[suffixStart] == ":" {
            var p = token.index(after: suffixStart)
            while p < token.endIndex && token[p].isNumber {
                p = token.index(after: p)
            }
            if p > token.index(after: suffixStart) {
                suffixStart = p
            }
        }
        let suffix = String(token[suffixStart...])
        return prefix + "[REDACTED_IP]" + suffix
    }

    /// Returns `true` for valid 4-octet IPv4 addresses (`0..255` each), optionally followed by `:port` or `/cidr`.
    private static func isIPv4WithOptionalPortOrCIDR(_ text: String) -> Bool {
        var ipPart = text
        if let slashIdx = ipPart.firstIndex(of: "/") {
            let cidrStr = String(ipPart[ipPart.index(after: slashIdx)...])
            guard let cidr = Int(cidrStr), (0...32).contains(cidr) else { return false }
            ipPart = String(ipPart[..<slashIdx])
        } else if let colonIdx = ipPart.firstIndex(of: ":") {
            let portStr = String(ipPart[ipPart.index(after: colonIdx)...])
            guard let port = Int(portStr), (1...65535).contains(port) else { return false }
            ipPart = String(ipPart[..<colonIdx])
        }
        return IPv4Text.parse(ipPart) != nil
    }

    /// Returns `true` for valid IPv6 addresses (full, compressed `::`, IPv4-mapped, optional `%zone` / `/prefix`).
    private static func isBareIPv6(_ text: String) -> Bool {
        var addr = text
        // Strip optional `/prefix`
        if let slashIdx = addr.firstIndex(of: "/") {
            let prefixStr = String(addr[addr.index(after: slashIdx)...])
            guard let prefix = Int(prefixStr), (0...128).contains(prefix) else { return false }
            addr = String(addr[..<slashIdx])
        }
        // Strip optional `%zone` (e.g., `fe80::1%en0`)
        if let pctIdx = addr.firstIndex(of: "%") {
            let zone = addr[addr.index(after: pctIdx)...]
            guard !zone.isEmpty else { return false }
            addr = String(addr[..<pctIdx])
        }

        // Must contain at least two colons (distinguishes from `host:port` or `0x10:20`).
        let colonCount = addr.filter { $0 == ":" }.count
        guard colonCount >= 2 else { return false }

        // Allow at most one `::` compression marker
        let doubleColonParts = addr.components(separatedBy: "::")
        guard doubleColonParts.count <= 2 else { return false }
        let hasCompression = doubleColonParts.count == 2

        var groupCount = 0
        for (partIndex, half) in doubleColonParts.enumerated() {
            if half.isEmpty { continue }
            let groups = half.split(separator: ":", omittingEmptySubsequences: false)
            for (gIdx, group) in groups.enumerated() {
                // Allow IPv4-mapped tail (e.g., `::ffff:192.168.1.1`)
                let isLastGroup = (partIndex == doubleColonParts.count - 1) && (gIdx == groups.count - 1)
                if isLastGroup && group.contains(".") {
                    guard isIPv4WithOptionalPortOrCIDR(String(group)) else { return false }
                    groupCount += 2
                } else {
                    guard !group.isEmpty, group.count <= 4, group.allSatisfy(isHexDigit) else {
                        return false
                    }
                    groupCount += 1
                }
            }
        }

        return hasCompression ? (groupCount < 8) : (groupCount == 8)
    }

    /// Returns `true` for AppleTalk `net.node.socket` addresses while avoiding false positives on semver/OS versions.
    ///
    /// Matches:
    /// - Any 3-part `net.node.socket` where `net` is `256...65535`, `node` is `0...255`, `socket` is `0...255`
    ///   (e.g., `65280.128.254` — startup range or extended Phase 2 network numbers never occur as semver majors).
    /// - Any 3-part `net.node.socket` where `net` is `0...65535`, `node` is `0...255`, `socket` is `1...255`
    ///   when preceded by an AppleTalk/network context keyword (`appletalk`, `server`, `addr`, `sls`, `en0`, etc.).
    private static func isAppleTalkAddress(_ text: String, previousWordLower: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        guard parts.allSatisfy({ !$0.isEmpty && $0.count <= 5 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else {
            return false
        }
        guard let net = Int(parts[0]), (0...65535).contains(net),
              let node = Int(parts[1]), (0...255).contains(node),
              let socket = Int(parts[2]), (0...255).contains(socket) else {
            return false
        }

        // Unambiguous extended AppleTalk network number (e.g., startup range 65280–65534, or net >= 256)
        if net >= 256 {
            return true
        }

        // Contextual AppleTalk `net.node.socket` (e.g., `server=42.10.252`, `AppleTalk 10.20.254`, `en0/42.10.252`)
        if appleTalkContextKeywords.contains(previousWordLower) {
            return true
        }
        if previousWordLower.hasPrefix("en") || previousWordLower.hasPrefix("eth")
            || previousWordLower.hasPrefix("wlan") || previousWordLower.hasPrefix("tap") {
            return true
        }
        return false
    }

    // MARK: - Character & Token Helpers

    private struct TextToken {
        let text: String
        let isWhitespace: Bool
    }

    private static func splitPreservingWhitespace(_ input: String) -> [TextToken] {
        var tokens: [TextToken] = []
        var current = String()
        var currentIsWS: Bool? = nil

        for ch in input {
            let isWS = ch.isWhitespace
            if let cur = currentIsWS, cur != isWS {
                tokens.append(TextToken(text: current, isWhitespace: cur))
                current = String()
            }
            current.append(ch)
            currentIsWS = isWS
        }
        if let cur = currentIsWS, !current.isEmpty {
            tokens.append(TextToken(text: current, isWhitespace: cur))
        }
        return tokens
    }

    private static func peelSurroundingPunctuation(_ token: String) -> (String, String, String) {
        let chars = Array(token)
        var start = 0
        var end = chars.count
        while start < end && isLeadingPunctuation(chars[start]) {
            start += 1
        }
        while end > start && isTrailingPunctuation(chars[end - 1]) {
            end -= 1
        }
        return (
            String(chars[0..<start]),
            String(chars[start..<end]),
            String(chars[end..<chars.count])
        )
    }

    private static func trailingDelimiters(of text: String) -> String {
        let chars = Array(text)
        var end = chars.count
        while end > 0 && isTrailingPunctuation(chars[end - 1]) {
            end -= 1
        }
        return String(chars[end..<chars.count])
    }

    private static func stripOptionalPort(_ hostPort: String) -> String {
        guard let colonIdx = hostPort.lastIndex(of: ":") else { return hostPort }
        let portStr = hostPort[hostPort.index(after: colonIdx)...]
        if !portStr.isEmpty && portStr.allSatisfy(\.isNumber) {
            return String(hostPort[..<colonIdx])
        }
        return hostPort
    }

    private static func isSchemeStart(_ c: Character) -> Bool {
        c.isASCII && c.isLetter
    }

    private static func isSchemeChar(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "+" || c == "-" || c == ".")
    }

    private static func isURLTerminator(_ c: Character) -> Bool {
        c.isWhitespace || c == "\"" || c == "'" || c == "<" || c == ">" || c == ")" || c == "]" || c == "}"
    }

    private static func isCredChar(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-" || c == ".")
    }

    private static func isTokenBoundary(_ c: Character) -> Bool {
        c.isWhitespace || c == "(" || c == "[" || c == "{" || c == "\"" || c == "'" || c == "," || c == ";" || c == "<"
    }

    private static func isPathComponentTerminator(_ c: Character) -> Bool {
        c.isWhitespace || c == "/" || c == "\\" || c == "\"" || c == "'" || c == ")" || c == "]" || c == "}" || c == "," || c == ";" || c == ":"
    }

    private static func isNBPHardStop(_ c: Character) -> Bool {
        c == "\n" || c == "\r" || c == "\"" || c == "'" || c == "(" || c == ")" || c == "[" || c == "]" || c == "<" || c == ">" || c == "," || c == ";"
    }

    private static func isNBPZoneChar(_ c: Character) -> Bool {
        !c.isWhitespace && !isNBPHardStop(c) && c != "/" && c != "@"
    }

    private static func isLeadingPunctuation(_ c: Character) -> Bool {
        c == "(" || c == "[" || c == "{" || c == "<" || c == "\"" || c == "'" || c == "`"
    }

    private static func isTrailingPunctuation(_ c: Character) -> Bool {
        c == ")" || c == "]" || c == "}" || c == ">" || c == "\"" || c == "'" || c == "`" || c == "," || c == ";" || c == "." || c == ":" || c == "!" || c == "?"
    }

    private static func isHexDigit(_ c: Character) -> Bool {
        guard c.isASCII, let scalar = c.unicodeScalars.first else { return false }
        switch scalar {
        case "0"..."9", "a"..."f", "A"..."F":
            return true
        default:
            return false
        }
    }

    // MARK: - Structured Event Sanitization (Cross-Platform)

    /// Sanitizes a single stack frame, scrubbing user paths and any embedded sensitive tokens
    /// while preserving symbolication addresses, offsets, and binary/symbol names.
    public static func sanitizeFrame(_ frame: CrashStackFrame) -> CrashStackFrame {
        CrashStackFrame(
            filename: frame.filename.map(sanitizePath),
            absPath: frame.absPath.map(sanitizePath),
            module: frame.module.map(sanitizeString),
            package: frame.package.map(sanitizePath),
            function: frame.function.map(sanitizeString),
            instructionAddr: frame.instructionAddr,
            symbolAddr: frame.symbolAddr,
            imageAddr: frame.imageAddr,
            lineno: frame.lineno,
            inApp: frame.inApp
        )
    }

    /// Sanitizes a Linux/cross-platform ``SentryCrashEvent`` before Sentry Envelope encoding.
    ///
    /// Enforces the strict privacy contract:
    /// - Only allowlisted non-PII tags (`component`, `os`, `arch`, `signal`) are kept.
    /// - Exception types/values, stack frames, release, environment, and OS/app/device contexts
    ///   are scrubbed through ``sanitizeString(_:)`` / ``sanitizePath(_:)``.
    /// - No user, hostname, request, breadcrumbs, environment variables, or CLI args exist.
    public static func sanitizeEvent(_ event: SentryCrashEvent) -> SentryCrashEvent {
        var cleanTags: [String: String] = [:]
        for (key, value) in event.tags where allowedTagKeys.contains(key) {
            cleanTags[key] = sanitizeString(value)
        }

        let cleanExceptions = event.exception.values.map { ex in
            SentryCrashEvent.ExceptionValue(
                type: sanitizeString(ex.type),
                value: sanitizeString(ex.value),
                mechanism: ex.mechanism,
                stacktrace: ex.stacktrace.map { st in
                    SentryCrashEvent.Stacktrace(frames: st.frames.map(sanitizeFrame))
                }
            )
        }

        let cleanContexts = SentryCrashEvent.Contexts(
            os: SentryCrashEvent.OSContext(
                name: sanitizeString(event.contexts.os.name),
                version: sanitizeString(event.contexts.os.version)
            ),
            app: SentryCrashEvent.AppContext(
                appVersion: sanitizeString(event.contexts.app.appVersion),
                appBuild: event.contexts.app.appBuild.map(sanitizeString)
            ),
            device: SentryCrashEvent.DeviceContext(
                arch: sanitizeString(event.contexts.device.arch)
            )
        )

        return SentryCrashEvent(
            eventID: event.eventID,
            timestamp: event.timestamp,
            platform: event.platform,
            level: event.level,
            release: sanitizeString(event.release),
            environment: sanitizeString(event.environment),
            tags: cleanTags,
            contexts: cleanContexts,
            exception: SentryCrashEvent.ExceptionContainer(values: cleanExceptions),
            sdk: event.sdk
        )
    }

    // MARK: - macOS Sentry Cocoa `beforeSend` Sanitizer

    #if os(macOS) && (canImport(SentryWithoutUIKit) || canImport(Sentry))
    /// Sanitizes a `sentry-cocoa` `Event` inside `options.beforeSend` using the exact same
    /// PII scrubbing rules as the Linux crash uploader.
    public static func sanitize(sentryEvent event: Event) -> Event {
        // Strip all user, hostname, HTTP request, breadcrumb, extra, and module payloads.
        event.user = nil
        event.serverName = nil
        event.request = nil
        event.breadcrumbs = nil
        event.extra = nil
        event.modules = nil

        if let message = event.message {
            let cleaned = sanitizeString(message.formatted)
            event.message = SentryMessage(formatted: cleaned)
        }

        if let releaseName = event.releaseName {
            event.releaseName = sanitizeString(releaseName)
        }
        if let environment = event.environment {
            event.environment = sanitizeString(environment)
        }
        if let transaction = event.transaction {
            event.transaction = sanitizeString(transaction)
        }

        // Keep only strictly allowlisted non-PII tags with scrubbed values.
        if let tags = event.tags {
            var cleanTags: [String: String] = [:]
            for (key, value) in tags where allowedTagKeys.contains(key) {
                cleanTags[key] = sanitizeString(value)
            }
            event.tags = cleanTags.isEmpty ? nil : cleanTags
        }

        // Keep ONLY coarse OS version, app version/build, and CPU architecture in `context`.
        // Explicitly strip device name, model, locale, timezone, boot_time, memory, and runtime args.
        if let existingContext = event.context {
            var minimalContext: [String: [String: Any]] = [:]

            if let osCtx = existingContext["os"] {
                var cleanOS: [String: Any] = [:]
                if let name = osCtx["name"] as? String {
                    cleanOS["name"] = sanitizeString(name)
                }
                if let version = osCtx["version"] as? String {
                    cleanOS["version"] = sanitizeString(version)
                }
                if !cleanOS.isEmpty {
                    minimalContext["os"] = cleanOS
                }
            }

            if let appCtx = existingContext["app"] {
                var cleanApp: [String: Any] = [:]
                if let version = appCtx["app_version"] as? String {
                    cleanApp["app_version"] = sanitizeString(version)
                }
                if let build = appCtx["app_build"] as? String {
                    cleanApp["app_build"] = sanitizeString(build)
                }
                if !cleanApp.isEmpty {
                    minimalContext["app"] = cleanApp
                }
            }

            if let deviceCtx = existingContext["device"] {
                var cleanDevice: [String: Any] = [:]
                if let arch = deviceCtx["arch"] as? String {
                    cleanDevice["arch"] = sanitizeString(arch)
                }
                if !cleanDevice.isEmpty {
                    minimalContext["device"] = cleanDevice
                }
            }

            event.context = minimalContext.isEmpty ? nil : minimalContext
        }

        // Scrub exception messages and stack frames.
        if let exceptions = event.exceptions {
            for ex in exceptions {
                if let type = ex.type {
                    ex.type = sanitizeString(type)
                }
                if let value = ex.value {
                    ex.value = sanitizeString(value)
                }
                if let module = ex.module {
                    ex.module = sanitizeString(module)
                }
                if let st = ex.stacktrace {
                    sanitizeSentryStacktrace(st)
                }
            }
        }

        // Scrub thread names and stack frames.
        if let threads = event.threads {
            for thread in threads {
                if let name = thread.name {
                    thread.name = sanitizeString(name)
                }
                if let st = thread.stacktrace {
                    sanitizeSentryStacktrace(st)
                }
            }
        }

        if let st = event.stacktrace {
            sanitizeSentryStacktrace(st)
        }

        // Scrub home directory paths from debug image metadata while preserving UUIDs & addresses
        // required for dSYM symbolication.
        if let debugImages = event.debugMeta {
            for image in debugImages {
                if let codeFile = image.codeFile {
                    image.codeFile = sanitizePath(codeFile)
                }
            }
        }

        return event
    }

    private static func sanitizeSentryStacktrace(_ stacktrace: SentryStacktrace) {
        for frame in stacktrace.frames {
            if let fileName = frame.fileName {
                frame.fileName = sanitizePath(fileName)
            }
            if let function = frame.function {
                frame.function = sanitizeString(function)
            }
            if let module = frame.module {
                frame.module = sanitizeString(module)
            }
            if let package = frame.package {
                frame.package = sanitizePath(package)
            }
            if let contextLine = frame.contextLine {
                frame.contextLine = sanitizeString(contextLine)
            }
            // Never transmit local stack variables or surrounding source lines.
            frame.vars = nil
            frame.preContext = nil
            frame.postContext = nil
        }
    }
    #endif
}
