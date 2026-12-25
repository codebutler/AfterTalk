// HTMLRewriter.swift
// RetroProxy
//
// Real DOM-based HTML5, CSS, HTTP header, and Wayback Machine URL rewriting for
// Classic Mac browsers powered by SwiftSoup (WHATWG HTML5 parser) — zero regexes:
// 1. Pass-through TLS Downgrade: walk the parsed DOM to rewrite https:// links,
//    srcset candidates, meta refresh targets, inline styles, Location redirects,
//    and Set-Cookie attributes.
// 2. Retro / Readability Mode: prune <script>, <style>, <svg>, <iframe>, <canvas>,
//    <template>, HTML comments, and modern attributes via DOM manipulation; map
//    HTML5 semantic containers to HTML 3.2/4.0 tags; normalize typography for
//    MacRoman browsers.
// 3. Wayback Machine Date-Pinning: map requests to web.archive.org/web/<date>id_/
//    and structurally unwrap Wayback URLs back to clean http:// URLs.

import Foundation
import SwiftSoup

// MARK: - Wayback Machine URL Rewriter

public enum WaybackURLRewriter {
    /// Validates a Wayback timestamp (`YYYY`, `YYYYMM`, `YYYYMMDD`, or up to `YYYYMMDDhhmmss`).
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

    /// Rewrites an original target URL (e.g. `http://www.apple.com/index.html`) to a
    /// raw Wayback Machine archive URL (`https://web.archive.org/web/19991231id_/http://www.apple.com/index.html`).
    /// Uses the `id_` modifier so Wayback serves the original archived bytes without injecting
    /// its modern JavaScript toolbar.
    public static func archiveEndpoint(
        for original: HTTPTargetEndpoint,
        datePin: String,
        waybackBaseURL: String = "https://web.archive.org"
    ) -> HTTPTargetEndpoint? {
        let cleanDate = datePin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidDatePin(cleanDate) else { return nil }

        if original.host.lowercased() == "web.archive.org" && original.pathAndQuery.hasPrefix("/web/") {
            return original
        }

        let base = waybackBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullURL = "\(base)/web/\(cleanDate)id_/\(original.absoluteURLString)"
        return HTTPTargetEndpoint.parse(absoluteURL: fullURL)
    }

    /// Structurally unwraps a single Wayback Machine URL such as:
    /// - `https://web.archive.org/web/19991231120000id_/https://example.com/foo`
    /// - `//web.archive.org/web/19991231/http://example.com/foo`
    /// - `/web/19991231im_/http://example.com/logo.gif`
    /// back to `http://example.com/...` (returns the original string if not a Wayback URL).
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

        // Expect "/web/<4..14 digits><optional ascii flags>/<inner url>"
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

public enum HTMLRewriter {
    /// Standard HTML attributes that carry a single URL.
    private static let singleURLAttributes: [String] = [
        "href", "src", "action", "poster", "data",
        "codebase", "background", "cite", "formaction", "longdesc",
    ]

    /// Elements completely removed in Retro / Readability mode.
    private static let retroRemovedSelector =
        "script, style, svg, iframe, canvas, template, video, audio, object, embed, link, meta"

    /// HTML5 semantic block containers mapped to `<div>` in Retro / Readability mode.
    private static let semanticDivTags: Set<String> = [
        "main", "article", "section", "header", "footer", "nav", "aside", "figure", "details", "dialog",
    ]

    /// Modern attributes stripped from surviving elements in Retro / Readability mode.
    private static let retroStrippedAttributes: Set<String> = [
        "style", "class", "id", "srcset", "sizes", "loading", "decoding",
        "fetchpriority", "role", "tabindex", "integrity", "crossorigin",
        "referrerpolicy", "nonce", "slot", "part", "exportparts",
    ]

    /// Rewrites response headers so vintage browsers remain on plaintext HTTP through the proxy:
    /// - Rewrites `Location: https://...` (and Wayback archive Locations) -> `http://...`
    /// - Strips `; Secure` and `; SameSite=...` attributes from `Set-Cookie` headers.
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

    /// Rewrites a single URL string from `https://` to `http://` (case-insensitive),
    /// optionally unwrapping Wayback Machine URLs first.
    public static func rewriteURLValue(_ url: String, unwrapWayback: Bool = false) -> String {
        let step1 = unwrapWayback ? WaybackURLRewriter.unwrapWaybackURL(url) : url
        return downgradeHTTPSURLString(step1)
    }

    /// Rewrites a single URL string from `https://` to `http://` (case-insensitive).
    public static func downgradeHTTPSURLString(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("https://") {
            let suffix = trimmed.dropFirst("https://".count)
            return "http://\(suffix)"
        }
        return url
    }

    /// Pass-through TLS Downgrade: parses HTML into a real DOM via SwiftSoup, rewrites
    /// `https://` (and optionally Wayback) URLs in all URL attributes, `srcset`,
    /// `<meta http-equiv="refresh">`, inline `style=""` attributes, and `<style>` blocks,
    /// then serializes clean HTML back out.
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

    /// Rewrites `https://` (and optional Wayback) URLs inside CSS stylesheets
    /// (`url(...)` and `@import`) using a dedicated character scanner (no regexes).
    public static func rewriteCSSForTLSDowngrade(_ css: String, unwrapWayback: Bool = false) -> String {
        var result = rewriteCSSURLFunctions(in: css, unwrapWayback: unwrapWayback)
        result = rewriteCSSAtImports(in: result, unwrapWayback: unwrapWayback)
        return result
    }

    /// Retro / Readability Mode:
    /// Parses HTML into a real DOM via SwiftSoup; removes `<script>`, `<style>`, `<svg>`,
    /// `<iframe>`, `<canvas>`, `<template>`, `<video>`, `<audio>`, `<object>`, `<embed>`,
    /// `<link>`, `<meta>`, and HTML comments; unwraps `<picture>` (preserving `<img>`) and
    /// `<noscript>`; converts HTML5 semantic tags to HTML 3.2/4.0 equivalents; strips modern
    /// attributes (`style`, `class`, `id`, `srcset`, `data-*`, `aria-*`, `on*`); downgrades
    /// all `https://` URLs to `http://`; and normalizes Unicode typography to HTML entities
    /// for 68k and early PowerPC browsers.
    public static func simplifyHTMLForRetroBrowser(_ html: String, pageURL: String? = nil) -> String {
        do {
            let doc = try SwiftSoup.parse(html)
            doc.outputSettings()
                .syntax(syntax: .html)
                .prettyPrint(pretty: false)
                .escapeMode(.base)

            // 1. Extract title text via DOM before pruning <head>
            let rawTitle = (try? doc.title())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = rawTitle.isEmpty ? (pageURL ?? "Retro Page") : rawTitle

            guard let body = doc.body() else {
                return wrapRetroHTMLDocument(title: title, bodyHTML: "")
            }

            // 2. Remove all executable / heavy / non-text modern elements via DOM selectors
            try body.select(retroRemovedSelector).remove()

            // 3. Unwrap <picture> (drop <source>, keep fallback <img>) and <noscript>
            try body.select("picture source").remove()
            for el in try body.select("picture, noscript").array() {
                try el.unwrap()
            }

            // 4. Remove HTML comment nodes recursively across the DOM
            removeCommentNodes(in: body)

            // 5. Transform HTML5 semantic tags and strip modern attributes across all surviving elements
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

                // Strip modern attributes directly from DOM Attribute list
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

            // 6. Downgrade all remaining https:// links in DOM attributes
            try downgradeDOMURLs(in: body, unwrapWayback: false)

            // 7. Normalize Unicode punctuation in text nodes to Classic Mac–safe ASCII/entities
            let bodyHTML = normalizeTypographyForClassicMac(try body.html())
                .trimmingCharacters(in: .whitespacesAndNewlines)

            return wrapRetroHTMLDocument(title: title, bodyHTML: bodyHTML)
        } catch {
            return wrapRetroHTMLDocument(title: pageURL ?? "Retro Page", bodyHTML: escapeHTML(html))
        }
    }

    public static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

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

    private static func downgradeDOMURLs(in root: Element, unwrapWayback: Bool) throws {
        for el in try root.getAllElements().array() {
            // Single-URL attributes (href, src, action, etc.)
            for attrName in singleURLAttributes {
                if el.hasAttr(attrName) {
                    let oldVal = try el.attr(attrName)
                    let newVal = rewriteURLValue(oldVal, unwrapWayback: unwrapWayback)
                    if newVal != oldVal {
                        try el.attr(attrName, newVal)
                    }
                }
            }

            // Responsive image srcset="url1 1x, url2 2x"
            if el.hasAttr("srcset") {
                let oldSrcset = try el.attr("srcset")
                let newSrcset = rewriteSrcset(oldSrcset, unwrapWayback: unwrapWayback)
                if newSrcset != oldSrcset {
                    try el.attr("srcset", newSrcset)
                }
            }

            // <meta http-equiv="refresh" content="5;url=https://...">
            if el.tagName().lowercased() == "meta",
               try el.attr("http-equiv").lowercased() == "refresh",
               el.hasAttr("content") {
                let oldContent = try el.attr("content")
                let newContent = rewriteMetaRefreshContent(oldContent, unwrapWayback: unwrapWayback)
                if newContent != oldContent {
                    try el.attr("content", newContent)
                }
            }

            // Inline style="background: url('https://...')"
            if el.hasAttr("style") {
                let oldStyle = try el.attr("style")
                let newStyle = rewriteCSSForTLSDowngrade(oldStyle, unwrapWayback: unwrapWayback)
                if newStyle != oldStyle {
                    try el.attr("style", newStyle)
                }
            }

            // <style> block contents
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

    private static func wrapRetroHTMLDocument(title: String, bodyHTML: String) -> String {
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

    // MARK: - Attribute Value Parsers (No Regexes)

    /// Rewrites every URL candidate in an HTML `srcset` attribute (`url descriptor, url descriptor`).
    private static func rewriteSrcset(_ srcset: String, unwrapWayback: Bool) -> String {
        let candidates = srcset.split(separator: ",", omittingEmptySubsequences: false)
        let rewritten = candidates.map { rawCandidate -> String in
            let trimmed = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return String(rawCandidate) }
            if let spaceIdx = trimmed.firstIndex(where: { $0.isWhitespace }) {
                let urlPart = String(trimmed[..<spaceIdx])
                let rest = String(trimmed[spaceIdx...])
                return rewriteURLValue(urlPart, unwrapWayback: unwrapWayback) + rest
            } else {
                return rewriteURLValue(trimmed, unwrapWayback: unwrapWayback)
            }
        }
        return rewritten.joined(separator: ", ")
    }

    /// Rewrites `content="5;url=https://example.com/done"` in `<meta http-equiv="refresh">`.
    private static func rewriteMetaRefreshContent(_ content: String, unwrapWayback: Bool) -> String {
        let parts = content.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return content }
        let rhs = String(parts[1])
        let trimmedRHS = rhs.trimmingCharacters(in: .whitespaces)
        let lowerRHS = trimmedRHS.lowercased()
        guard lowerRHS.hasPrefix("url=") else { return content }

        let urlRaw = String(trimmedRHS.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        let quote: Character? = (urlRaw.first == "\"" || urlRaw.first == "'") ? urlRaw.first : nil
        let unwrappedURL: String
        if let q = quote, urlRaw.count >= 2, urlRaw.last == q {
            unwrappedURL = String(urlRaw.dropFirst().dropLast())
        } else {
            unwrappedURL = urlRaw
        }
        let rewrittenURL = rewriteURLValue(unwrappedURL, unwrapWayback: unwrapWayback)
        if let q = quote {
            return "\(parts[0]);url=\(q)\(rewrittenURL)\(q)"
        }
        return "\(parts[0]);url=\(rewrittenURL)"
    }

    // MARK: - CSS Lexer Helpers (No Regexes)

    /// Scans CSS text for `url(...)` functions and rewrites their URL argument.
    private static func rewriteCSSURLFunctions(in css: String, unwrapWayback: Bool) -> String {
        let chars = Array(css)
        let count = chars.count
        var output = ""
        output.reserveCapacity(css.count)
        var i = 0

        while i < count {
            if i + 4 <= count &&
                (chars[i] == "u" || chars[i] == "U") &&
                (chars[i + 1] == "r" || chars[i + 1] == "R") &&
                (chars[i + 2] == "l" || chars[i + 2] == "L") &&
                chars[i + 3] == "(" {
                // Ensure `url(` is not part of a larger identifier like `myurl(`
                let prevIsIdent = i > 0 && (chars[i - 1].isLetter || chars[i - 1].isNumber || chars[i - 1] == "_" || chars[i - 1] == "-")
                if !prevIsIdent {
                    output.append(contentsOf: chars[i..<(i + 4)])
                    i += 4
                    // Skip leading whitespace
                    while i < count && chars[i].isWhitespace {
                        output.append(chars[i])
                        i += 1
                    }
                    if i < count && (chars[i] == "'" || chars[i] == "\"") {
                        let quote = chars[i]
                        output.append(quote)
                        i += 1
                        let start = i
                        while i < count && chars[i] != quote { i += 1 }
                        let rawURL = String(chars[start..<i])
                        output.append(rewriteURLValue(rawURL, unwrapWayback: unwrapWayback))
                        if i < count {
                            output.append(chars[i])
                            i += 1
                        }
                    } else {
                        let start = i
                        while i < count && chars[i] != ")" { i += 1 }
                        let rawURL = String(chars[start..<i]).trimmingCharacters(in: .whitespaces)
                        output.append(rewriteURLValue(rawURL, unwrapWayback: unwrapWayback))
                        if i < count {
                            output.append(chars[i])
                            i += 1
                        }
                    }
                    continue
                }
            }
            output.append(chars[i])
            i += 1
        }
        return output
    }

    /// Scans CSS text for `@import "..."` / `@import '...'` statements and rewrites their URLs.
    private static func rewriteCSSAtImports(in css: String, unwrapWayback: Bool) -> String {
        let chars = Array(css)
        let count = chars.count
        let needle: [Character] = ["@", "i", "m", "p", "o", "r", "t"]
        var output = ""
        output.reserveCapacity(css.count)
        var i = 0

        while i < count {
            if i + needle.count <= count &&
                zip(chars[i..<(i + needle.count)], needle).allSatisfy({ $0.lowercased() == String($1) }) {
                output.append(contentsOf: chars[i..<(i + needle.count)])
                i += needle.count
                while i < count && chars[i].isWhitespace {
                    output.append(chars[i])
                    i += 1
                }
                if i < count && (chars[i] == "'" || chars[i] == "\"") {
                    let quote = chars[i]
                    output.append(quote)
                    i += 1
                    let start = i
                    while i < count && chars[i] != quote { i += 1 }
                    let rawURL = String(chars[start..<i])
                    output.append(rewriteURLValue(rawURL, unwrapWayback: unwrapWayback))
                    if i < count {
                        output.append(chars[i])
                        i += 1
                    }
                }
                continue
            }
            output.append(chars[i])
            i += 1
        }
        return output
    }
}
