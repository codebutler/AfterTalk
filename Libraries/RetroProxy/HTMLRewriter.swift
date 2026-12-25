// HTMLRewriter.swift
// RetroProxy
//
// Real DOM-based HTML5, CSS, HTTP header, and Wayback Machine URL rewriting for
// Classic Mac OS browsers — zero regular expressions:
// - HTML parsing & serialization via SwiftSoup (WHATWG HTML Living Standard parser)
// - `srcset` parsing per WHATWG HTML Living Standard §4.8.4.2.1
// - `<meta http-equiv="refresh">` parsing per WHATWG HTML Living Standard §4.2.5.3
// - CSS `url(...)` / `@import` tokenization per W3C CSS Syntax Module Level 3 §4.3
//   (properly skipping `/* ... */` comments and escaped string characters)
// - HTTP `Location` (RFC 9110 §10.2.2) and `Set-Cookie` (RFC 6265 §4.1.2) rewriting.

import Foundation
import SwiftSoup

// MARK: - Wayback Machine URL Rewriter

/// Date-pinning URL mapper and structural URL unwrapper for the Internet Archive
/// Wayback Machine (`/web/<timestamp><modifier>/<original-url>`).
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
    /// so clicking links in a Vintage browser remains transparently date-pinned through
    /// the proxy.
    ///
    /// Recognizes absolute (`https://web.archive.org/web/...`), protocol-relative
    /// (`//web.archive.org/web/...`), and root-relative (`/web/...`) archive URLs
    /// carrying a 4–14 digit timestamp plus optional ASCII modifier flags (`id_`, `im_`,
    /// `cs_`, `js_`, etc.). Non-Wayback URLs are returned verbatim.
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

// MARK: - DOM-Based HTML & Header Rewriter

/// Real DOM-based HTML5, CSS, and HTTP header transformer for Classic Mac browsers.
///
/// All HTML mutations operate on the parsed WHATWG HTML5 DOM tree produced by
/// `SwiftSoup` (never regular expressions), while CSS `url()`/`@import` values and
/// HTML attribute microsyntaxes (`srcset`, `meta refresh`) use dedicated spec-compliant
/// character lexers.
public enum HTMLRewriter {
    /// HTML attributes whose value is a single URL (WHATWG HTML Living Standard).
    private static let singleURLAttributes: [String] = [
        "href", "src", "action", "poster", "data",
        "codebase", "background", "cite", "formaction", "longdesc",
    ]

    /// CSS selector for non-text, executable, or heavy modern elements pruned in
    /// ``RetroTransformMode/retro`` mode.
    private static let retroRemovedSelector =
        "script, style, svg, iframe, canvas, template, video, audio, object, embed, link, meta"

    /// HTML5 semantic block containers (WHATWG HTML §4.3–§4.4) rewritten to `<div>`
    /// so HTML 3.2/4.0 browsers render proper block breaks.
    private static let semanticDivTags: Set<String> = [
        "main", "article", "section", "header", "footer", "nav", "aside", "figure", "details", "dialog",
    ]

    /// Modern presentation, responsive-image, accessibility, and subresource-integrity
    /// attributes stripped in ``RetroTransformMode/retro`` mode to cut wire bytes for
    /// 68k/early-PPC browsers.
    private static let retroStrippedAttributes: Set<String> = [
        "style", "class", "id", "srcset", "sizes", "loading", "decoding",
        "fetchpriority", "role", "tabindex", "integrity", "crossorigin",
        "referrerpolicy", "nonce", "slot", "part", "exportparts",
    ]

    /// Rewrites HTTP response headers so vintage browsers remain on plaintext HTTP
    /// through the proxy:
    /// - Rewrites `Location` redirect targets (RFC 9110 §10.2.2) from `https://` (and
    ///   Wayback archive paths when `mode == .wayback`) to `http://`.
    /// - Strips the `Secure` (RFC 6265 §4.1.2.5) and `SameSite` attributes from
    ///   `Set-Cookie` headers so session cookies continue working over plaintext HTTP.
    public static func rewriteResponseHeaders(
        _ headers: [(name: String, value: String)],
        mode: RetroTransformMode
    ) -> [(name: String, value: String)] {
        headers.map { (name, value) in
            let lower = name.lowercased()
            if lower == "location" {
                let rewritten = rewriteURLValue(value, unwrapWayback: mode == .wayback)
                return (name, rewritten)
            }
            if lower == "set-cookie" {
                // RFC 6265 §4.1.1: cookie-pair *( ";" SP cookie-av )
                let parts = value
                    .split(separator: ";")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { part in
                        let p = part.lowercased()
                        return p != "secure" && !p.hasPrefix("samesite=")
                    }
                return (name, parts.joined(separator: "; "))
            }
            return (name, value)
        }
    }

    /// Rewrites a single URL value, optionally unwrapping Wayback Machine prefixes before
    /// downgrading `https://` to `http://`.
    public static func rewriteURLValue(_ url: String, unwrapWayback: Bool = false) -> String {
        let step1 = unwrapWayback ? WaybackURLRewriter.unwrapWaybackURL(url) : url
        return downgradeHTTPSURLString(step1)
    }

    /// Downgrades a single `https://` URL string (case-insensitive per RFC 3986 §3.1) to `http://`.
    public static func downgradeHTTPSURLString(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("https://") {
            let suffix = trimmed.dropFirst("https://".count)
            return "http://\(suffix)"
        }
        return url
    }

    /// Pass-through TLS Downgrade (``RetroTransformMode/passthrough`` and
    /// ``RetroTransformMode/wayback``): parses `html` into a WHATWG HTML5 DOM via
    /// `SwiftSoup`, rewrites `https://` (and optionally Wayback) URLs across all URL
    /// attributes, `srcset` lists, `<meta http-equiv="refresh">`, inline `style`
    /// attributes, and `<style>` blocks, then serializes HTML without altering layout.
    public static func rewriteHTMLForTLSDowngrade(_ html: String, unwrapWayback: Bool = false) -> String {
        do {
            let doc = try SwiftSoup.parse(html)
            doc.outputSettings()
                .syntax(syntax: .html)
                .prettyPrint(pretty: false)
            try downgradeDOMURLs(in: doc, unwrapWayback: unwrapWayback)
            return try doc.outerHtml()
        } catch {
            return html
        }
    }

    /// Rewrites `https://` (and optionally Wayback) URLs inside CSS stylesheets
    /// (`url(...)` tokens and `@import` rules) using a W3C CSS Syntax Module Level 3
    /// character lexer that respects CSS `/* ... */` comments and string escapes.
    public static func rewriteCSSForTLSDowngrade(_ css: String, unwrapWayback: Bool = false) -> String {
        CSSURLRewriter.rewrite(css, unwrapWayback: unwrapWayback)
    }

    /// Retro / Readability Mode (``RetroTransformMode/retro``):
    /// Parses `html` with `SwiftSoup` and transforms the DOM into compact HTML 4.01
    /// Transitional markup suitable for 68k and early PowerPC browsers:
    /// 1. Extracts `<title>` via the DOM before stripping `<head>`.
    /// 2. Prunes executable/heavy elements (`<script>`, `<style>`, `<svg>`, `<iframe>`,
    ///    `<canvas>`, `<template>`, `<video>`, `<audio>`, `<object>`, `<embed>`, `<link>`, `<meta>`).
    /// 3. Drops `<picture> <source>` (WebP/AVIF candidates) and unwraps `<picture>` and
    ///    `<noscript>` so fallback `<img>` and text remain visible.
    /// 4. Removes all DOM `Comment` nodes recursively.
    /// 5. Maps HTML5 semantic containers to `<div>` / `<p><i>` / `<p><b>` and strips
    ///    modern `style`/`class`/`id`/`srcset`/`data-*`/`aria-*`/`on*` attributes.
    /// 6. Downgrades remaining `https://` URLs to `http://` and translates UTF-8 smart
    ///    punctuation into HTML entities/ASCII so MacRoman browsers avoid mojibake.
    public static func simplifyHTMLForRetroBrowser(_ html: String, pageURL: String? = nil) -> String {
        do {
            let doc = try SwiftSoup.parse(html)
            doc.outputSettings()
                .syntax(syntax: .html)
                .prettyPrint(pretty: false)
                .escapeMode(.base)

            // 1. Extract decoded document title before discarding <head> clutter.
            let rawTitle = (try? doc.title())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = rawTitle.isEmpty ? (pageURL ?? "Retro Page") : rawTitle

            guard let body = doc.body() else {
                return wrapRetroHTMLDocument(title: title, bodyHTML: "")
            }

            // 2. Remove executable, stylesheet, vector, and media elements via DOM selectors.
            try body.select(retroRemovedSelector).remove()

            // 3. Unwrap <picture> (preserving fallback <img>) and <noscript> fallback markup.
            try body.select("picture source").remove()
            for el in try body.select("picture, noscript").array() {
                try el.unwrap()
            }

            // 4. Strip HTML comment nodes recursively from the DOM tree.
            removeCommentNodes(in: body)

            // 5. Downgrade HTML5 semantic tags and prune modern attributes on surviving elements.
            let allElements = try body.getAllElements().array()
            for el in allElements {
                if el === body { continue }
                let tagLower = el.tagName().lowercased()

                if semanticDivTags.contains(tagLower) {
                    try el.tagName("div")
                } else if tagLower == "figcaption" {
                    try el.tagName("p")
                    let inner = try el.html()
                    try el.html("<i>\(inner)</i>")
                } else if tagLower == "summary" {
                    try el.tagName("p")
                    let inner = try el.html()
                    try el.html("<b>\(inner)</b>")
                }

                // Collect attribute keys first to avoid mutating the attribute map during iteration.
                if let attrs = el.getAttributes() {
                    var keysToRemove: [String] = []
                    for attr in attrs {
                        let key = attr.getKey()
                        let keyLower = key.lowercased()
                        if retroStrippedAttributes.contains(keyLower) ||
                            keyLower.hasPrefix("data-") ||
                            keyLower.hasPrefix("aria-") ||
                            (keyLower.hasPrefix("on") && keyLower.count > 2) {
                            keysToRemove.append(key)
                        }
                    }
                    for key in keysToRemove {
                        try el.removeAttr(key)
                    }
                }
            }

            // 6. Rewrite remaining https:// URLs across all surviving DOM elements.
            try downgradeDOMURLs(in: body, unwrapWayback: false)

            // 7. Convert smart typography into Classic Mac–safe entities/ASCII.
            let bodyHTML = normalizeTypographyForClassicMac(try body.html())
                .trimmingCharacters(in: .whitespacesAndNewlines)

            return wrapRetroHTMLDocument(title: title, bodyHTML: bodyHTML)
        } catch {
            return wrapRetroHTMLDocument(title: pageURL ?? "Retro Page", bodyHTML: escapeHTML(html))
        }
    }

    /// Escapes the four XML/HTML syntax metacharacters (`&`, `<`, `>`, `"`).
    public static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Converts common UTF-8 typographic punctuation (em/en dashes, curly quotes,
    /// ellipsis, bullet, NBSP, copyright/trademark) into ASCII or ISO-8859-1 HTML
    /// character entity references so Classic MacRoman browsers render them cleanly.
    public static func normalizeTypographyForClassicMac(_ text: String) -> String {
        let replacements: [(String, String)] = [
            ("\u{2014}", "&mdash;"),
            ("\u{2013}", "&ndash;"),
            ("\u{2018}", "'"),
            ("\u{2019}", "'"),
            ("\u{201C}", "&quot;"),
            ("\u{201D}", "&quot;"),
            ("\u{2026}", "..."),
            ("\u{2022}", "&bull;"),
            ("\u{00A0}", "&nbsp;"),
            ("\u{00A9}", "&copy;"),
            ("\u{00AE}", "&reg;"),
            ("\u{2122}", "(TM)"),
        ]
        var out = text
        for (src, dst) in replacements {
            if out.contains(src) {
                out = out.replacingOccurrences(of: src, with: dst)
            }
        }
        return out
    }

    // MARK: - DOM Traversal Helpers

    /// Walks every `Element` in `root` to downgrade `https://` (and optional Wayback)
    /// URLs in standard URL attributes, `srcset`, `<meta http-equiv="refresh">`, inline
    /// `style` attributes, and `<style>` blocks.
    private static func downgradeDOMURLs(in root: Element, unwrapWayback: Bool) throws {
        for el in try root.getAllElements().array() {
            for attrName in singleURLAttributes {
                if el.hasAttr(attrName) {
                    let oldVal = try el.attr(attrName)
                    let newVal = rewriteURLValue(oldVal, unwrapWayback: unwrapWayback)
                    if newVal != oldVal {
                        try el.attr(attrName, newVal)
                    }
                }
            }

            if el.hasAttr("srcset") {
                let oldSrcset = try el.attr("srcset")
                let newSrcset = rewriteSrcset(oldSrcset, unwrapWayback: unwrapWayback)
                if newSrcset != oldSrcset {
                    try el.attr("srcset", newSrcset)
                }
            }

            // WHATWG HTML §4.2.5.3: <meta http-equiv="refresh" content="5;url=https://...">
            if el.tagName().lowercased() == "meta",
               try el.attr("http-equiv").lowercased() == "refresh",
               el.hasAttr("content") {
                let oldContent = try el.attr("content")
                let newContent = rewriteMetaRefreshContent(oldContent, unwrapWayback: unwrapWayback)
                if newContent != oldContent {
                    try el.attr("content", newContent)
                }
            }

            if el.hasAttr("style") {
                let oldStyle = try el.attr("style")
                let newStyle = rewriteCSSForTLSDowngrade(oldStyle, unwrapWayback: unwrapWayback)
                if newStyle != oldStyle {
                    try el.attr("style", newStyle)
                }
            }

            // Rewrite CSS inside inline <style> data nodes.
            if el.tagName().lowercased() == "style" {
                let cssData = el.data()
                if !cssData.isEmpty {
                    let rewrittenCSS = rewriteCSSForTLSDowngrade(cssData, unwrapWayback: unwrapWayback)
                    if rewrittenCSS != cssData {
                        try el.html(rewrittenCSS)
                    }
                }
            }
        }
    }

    /// Recursively removes all `SwiftSoup.Comment` nodes beneath `node`.
    private static func removeCommentNodes(in node: Node) {
        let children = node.getChildNodes()
        for child in children {
            if child is Comment {
                try? child.remove()
            } else {
                removeCommentNodes(in: child)
            }
        }
    }

    /// Wraps simplified body HTML in an HTML 4.01 Transitional shell with explicit
    /// high-contrast colors (`bgcolor`, `text`, `link`, `vlink`) for browsers without CSS.
    private static func wrapRetroHTMLDocument(title: String, bodyHTML: String) -> String {
        // Escape HTML metacharacters FIRST, then convert Unicode punctuation to entities
        // so generated entities like `&mdash;` are never double-escaped to `&amp;mdash;`.
        let escapedTitle = normalizeTypographyForClassicMac(escapeHTML(title))
        return """
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01 Transitional//EN">
        <html>
        <head>
        <meta http-equiv="Content-Type" content="text/html; charset=iso-8859-1">
        <title>\(escapedTitle)</title>
        </head>
        <body bgcolor="#FFFFFF" text="#000000" link="#0000EE" vlink="#551A8B">
        \(bodyHTML)
        </body>
        </html>
        """
    }

    // MARK: - WHATWG Attribute Microsyntax Parsers (No Regexes)

    /// Parses and rewrites an HTML `srcset` attribute following the WHATWG HTML Living
    /// Standard §4.8.4.2.1 ("Parsing a srcset attribute") state machine.
    ///
    /// Properly preserves commas embedded inside CDN transformation URLs (e.g.
    /// `https://cdn.example.com/w_400,q_80/pic.jpg 1x, https://cdn.example.com/w_800,q_80/pic.jpg 2x`)
    /// by only treating a comma as a candidate separator when it terminates a URL (at the
    /// end of the URL token) or follows a descriptor list.
    public static func rewriteSrcset(_ srcset: String, unwrapWayback: Bool) -> String {
        let chars = Array(srcset)
        let count = chars.count
        var i = 0
        var results: [String] = []

        func isASCIIWhitespace(_ c: Character) -> Bool {
            c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{000C}"
        }

        while i < count {
            // Step 5: skip leading ASCII whitespace and empty commas.
            while i < count && (isASCIIWhitespace(chars[i]) || chars[i] == ",") {
                i += 1
            }
            guard i < count else { break }

            // Step 7: collect URL token up to the next ASCII whitespace.
            let urlStart = i
            while i < count && !isASCIIWhitespace(chars[i]) {
                i += 1
            }
            var rawURL = String(chars[urlStart..<i])

            // Step 8: if the URL ends with ",", trailing commas delimit the candidate (no descriptors).
            if rawURL.hasSuffix(",") {
                while rawURL.hasSuffix(",") { rawURL.removeLast() }
                if !rawURL.isEmpty {
                    results.append(rewriteURLValue(rawURL, unwrapWayback: unwrapWayback))
                }
                continue
            }

            // Step 9: collect descriptors until an unparenthesized comma or end of string.
            let descStart = i
            var parenDepth = 0
            while i < count {
                let c = chars[i]
                if c == "(" {
                    parenDepth += 1
                } else if c == ")" && parenDepth > 0 {
                    parenDepth -= 1
                } else if c == "," && parenDepth == 0 {
                    break
                }
                i += 1
            }
            let descriptors = String(chars[descStart..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
            if i < count && chars[i] == "," {
                i += 1
            }

            let rewrittenURL = rewriteURLValue(rawURL, unwrapWayback: unwrapWayback)
            if descriptors.isEmpty {
                results.append(rewrittenURL)
            } else {
                results.append("\(rewrittenURL) \(descriptors)")
            }
        }

        return results.joined(separator: ", ")
    }

    /// Parses and rewrites `<meta http-equiv="refresh" content="...">` following the
    /// WHATWG HTML Living Standard §4.2.5.3 ("Shared declarative refresh steps").
    ///
    /// Supports both `;` and `,` delimiters after the numeric delay, optional `url=`
    /// keyword (case-insensitive), and single-, double-, or unquoted target URLs.
    public static func rewriteMetaRefreshContent(_ content: String, unwrapWayback: Bool) -> String {
        let chars = Array(content)
        let count = chars.count
        var i = 0

        // Skip leading whitespace and integer/fractional delay prefix.
        while i < count && chars[i].isWhitespace { i += 1 }
        while i < count && (chars[i].isNumber || chars[i] == ".") { i += 1 }
        while i < count && chars[i].isWhitespace { i += 1 }

        // Require `;` or `,` delimiter per WHATWG §4.2.5.3 step 11.
        guard i < count && (chars[i] == ";" || chars[i] == ",") else { return content }
        let prefix = String(chars[...i])
        i += 1

        while i < count && chars[i].isWhitespace { i += 1 }

        // Optional case-insensitive `url=` prefix.
        var hasURLPrefix = false
        if i + 3 < count &&
            (chars[i] == "u" || chars[i] == "U") &&
            (chars[i + 1] == "r" || chars[i + 1] == "R") &&
            (chars[i + 2] == "l" || chars[i + 2] == "L") {
            var j = i + 3
            while j < count && chars[j].isWhitespace { j += 1 }
            if j < count && chars[j] == "=" {
                hasURLPrefix = true
                i = j + 1
                while i < count && chars[i].isWhitespace { i += 1 }
            }
        }

        guard i < count else { return content }
        let quote: Character? = (chars[i] == "'" || chars[i] == "\"") ? chars[i] : nil
        let urlRaw: String
        if let q = quote {
            i += 1
            let start = i
            while i < count && chars[i] != q { i += 1 }
            urlRaw = String(chars[start..<i])
        } else {
            urlRaw = String(chars[i...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let rewritten = rewriteURLValue(urlRaw, unwrapWayback: unwrapWayback)
        let urlPart = quote.map { "\($0)\(rewritten)\($0)" } ?? rewritten
        return hasURLPrefix ? "\(prefix)url=\(urlPart)" : "\(prefix)\(urlPart)"
    }
}

// MARK: - CSS Syntax Module Level 3 Lexer (No Regexes)

/// Character-by-character CSS URL rewriter implementing relevant lexical rules from
/// W3C CSS Syntax Module Level 3 §4.3:
/// - Passes `/* ... */` comments verbatim without rewriting commented-out URLs (§4.3.2).
/// - Respects CSS string escapes (`\"`, `\'`, `\\`) inside quoted strings (§4.3.5).
/// - Rewrites both `url(...)` functions (§4.3.6) and `@import "..."` / `@import url(...)` rules.
private enum CSSURLRewriter {
    /// Rewrites `https://` (and optional Wayback) URLs inside `css` while preserving all
    /// comments, whitespace, and unrelated string literals verbatim.
    static func rewrite(_ css: String, unwrapWayback: Bool) -> String {
        let chars = Array(css)
        let count = chars.count
        var output = ""
        output.reserveCapacity(css.count)
        var i = 0

        while i < count {
            // 1. CSS Comment (`/* ... */`, CSS Syntax Level 3 §4.3.2): copy verbatim.
            if i + 1 < count && chars[i] == "/" && chars[i + 1] == "*" {
                output.append("/*")
                i += 2
                while i < count {
                    if i + 1 < count && chars[i] == "*" && chars[i + 1] == "/" {
                        output.append("*/")
                        i += 2
                        break
                    }
                    output.append(chars[i])
                    i += 1
                }
                continue
            }

            // 2. `@import` at-rule followed by a quoted string (CSS Cascading §3).
            //    (`@import url(...)` is handled automatically by the `url(` rule below.)
            if chars[i] == "@" && matchesASCII(chars, at: i, literal: "@import") {
                output.append(contentsOf: chars[i..<(i + 7)])
                i += 7
                while i < count && chars[i].isWhitespace {
                    output.append(chars[i])
                    i += 1
                }
                if i < count && (chars[i] == "'" || chars[i] == "\"") {
                    let quote = chars[i]
                    let (rawString, nextIdx) = consumeQuotedString(chars, startingAt: i)
                    let rewritten = HTMLRewriter.rewriteURLValue(rawString, unwrapWayback: unwrapWayback)
                    output.append(quote)
                    output.append(rewritten)
                    if nextIdx <= count && nextIdx > i + 1 && chars[nextIdx - 1] == quote {
                        output.append(quote)
                    }
                    i = nextIdx
                    continue
                }
                continue
            }

            // 3. `url(...)` token (CSS Syntax Level 3 §4.3.6), guarded against matching inside
            //    a longer identifier such as `data-url(` or `myurl(`.
            if (chars[i] == "u" || chars[i] == "U") && matchesASCII(chars, at: i, literal: "url(") {
                let prevIsIdent = i > 0 && isCSSIdentChar(chars[i - 1])
                if !prevIsIdent {
                    output.append(contentsOf: chars[i..<(i + 4)])
                    i += 4
                    while i < count && chars[i].isWhitespace {
                        output.append(chars[i])
                        i += 1
                    }
                    if i < count && (chars[i] == "'" || chars[i] == "\"") {
                        let quote = chars[i]
                        let (rawString, nextIdx) = consumeQuotedString(chars, startingAt: i)
                        let rewritten = HTMLRewriter.rewriteURLValue(rawString, unwrapWayback: unwrapWayback)
                        output.append(quote)
                        output.append(rewritten)
                        if nextIdx <= count && nextIdx > i + 1 && chars[nextIdx - 1] == quote {
                            output.append(quote)
                        }
                        i = nextIdx
                    } else {
                        // Unquoted URL token extends until `)` or EOF (preserving escaped chars).
                        let start = i
                        while i < count && chars[i] != ")" {
                            if chars[i] == "\\" && i + 1 < count {
                                i += 2
                            } else {
                                i += 1
                            }
                        }
                        let rawURL = String(chars[start..<i]).trimmingCharacters(in: .whitespaces)
                        output.append(HTMLRewriter.rewriteURLValue(rawURL, unwrapWayback: unwrapWayback))
                        if i < count && chars[i] == ")" {
                            output.append(")")
                            i += 1
                        }
                    }
                    continue
                }
            }

            // 4. Standalone CSS string literal (e.g. `content: "url(https://...)"`): copy verbatim
            //    so strings inside CSS `content:` properties are not erroneously rewritten.
            if chars[i] == "'" || chars[i] == "\"" {
                let quote = chars[i]
                let (rawString, nextIdx) = consumeQuotedString(chars, startingAt: i)
                output.append(quote)
                output.append(rawString)
                if nextIdx <= count && nextIdx > i + 1 && chars[nextIdx - 1] == quote {
                    output.append(quote)
                }
                i = nextIdx
                continue
            }

            output.append(chars[i])
            i += 1
        }
        return output
    }

    /// Consumes a CSS quoted string token starting at its opening quote (`'` or `"`),
    /// honoring backslash escapes per CSS Syntax Level 3 §4.3.5.
    private static func consumeQuotedString(_ chars: [Character], startingAt startQuote: Int) -> (content: String, nextIndex: Int) {
        let quote = chars[startQuote]
        let count = chars.count
        var i = startQuote + 1
        var buf = ""
        while i < count {
            let c = chars[i]
            if c == "\\" && i + 1 < count {
                buf.append(c)
                buf.append(chars[i + 1])
                i += 2
                continue
            }
            if c == quote {
                return (buf, i + 1)
            }
            buf.append(c)
            i += 1
        }
        return (buf, count)
    }

    private static func matchesASCII(_ chars: [Character], at index: Int, literal: String) -> Bool {
        let target = Array(literal)
        guard index + target.count <= chars.count else { return false }
        for offset in 0..<target.count {
            if chars[index + offset].lowercased() != target[offset].lowercased() {
                return false
            }
        }
        return true
    }

    private static func isCSSIdentChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "-"
    }
}
