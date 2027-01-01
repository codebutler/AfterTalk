// HTMLRewriter.swift
// RetroProxy
//
// Real DOM-based HTML5, CSS, HTTP header, and Wayback Machine URL rewriting for
// Classic Mac OS browsers — zero regular expressions:
// - HTML parsing & serialization via SwiftSoup (WHATWG HTML Living Standard parser)
// - `srcset` parsing per WHATWG HTML Living Standard §4.8.4.2.1
// - `<meta http-equiv="refresh">` parsing per WHATWG HTML Living Standard §4.2.5.3
// - CSS `url(...)`, `@import`, and `@charset` tokenization per W3C CSS Syntax
//   Module Level 3 §4.3 (properly skipping `/* ... */` comments and string escapes)
// - HTTP `Location` (RFC 9110 §10.2.2) and `Set-Cookie` (RFC 6265 §4.1.2) rewriting
// - Explicit TLS authority tracking (`https://host:8443/...` → `http://host:8443/...`)
//   so non-80 TLS ports are upgraded back to HTTPS upstream on subsequent visits.

#if !os(WASI)
import Foundation
import SwiftSoup
import Utilities

// MARK: - Downgraded HTTPS Authority Key

/// Normalized `(host, port)` key identifying an origin authority whose `https://` URLs
/// were rewritten to `http://` for a vintage browser.
///
/// Tracking explicit non-80 ports (such as `:8443` or `:443`) enables
/// ``RetroHTTPProxyServer`` to upgrade subsequent plaintext `http://host:8443/...`
/// requests back to `https://host:8443/...` upstream rather than sending cleartext HTTP
/// to a TLS-only port.
public struct HTTPSAuthorityKey: Hashable, Sendable {
    /// Lowercased DNS hostname or IP literal (without brackets).
    public let host: String
    /// Effective TCP port carried on the rewritten `http://` URL (e.g. `80`, `443`, `8443`).
    public let port: UInt16
    /// The path that a form is sent to with `https://`, without its query. Empty if any form on this authority may be
    /// meant, such as after `<base href="https://...">`. `nil` for a link, picture or other address that no form uses.
    public let formPath: String?

    /// Creates a normalized authority key.
    public init(host: String, port: UInt16, formPath: String? = nil) {
        self.host = host.lowercased()
        self.port = port
        self.formPath = formPath
    }

    /// The key for a form that is sent to `endpoint`.
    ///
    /// Browsers may write a path with dot segments or with characters that can be escaped in another way than the page
    /// did (RFC 3986 §6.2.2), so only letters, digits, `-`, `_`, `~` and single dots are compared. Any other path stands for
    /// every form on the authority, and so does a very long one, which would take much memory to remember.
    init(formAt endpoint: HTTPTargetEndpoint) {
        // Some browsers escape the `~` of a home page and others don't.
        let path = endpoint.pathAndQuery.prefix { $0 != "?" && $0 != "#" }
            .replacingOccurrences(of: "%7E", with: "~", options: .caseInsensitive)
        let isPlain = path.utf8.count <= 256 && !path.contains("/.") && path.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || "/-_.~".unicodeScalars.contains($0)
        }
        self.init(host: endpoint.host, port: endpoint.port, formPath: isPlain ? path : "")
    }

    /// The same authority without a form.
    var withoutForm: HTTPSAuthorityKey { HTTPSAuthorityKey(host: host, port: port) }

    /// Any form on the same authority.
    var withAnyForm: HTTPSAuthorityKey { HTTPSAuthorityKey(host: host, port: port, formPath: "") }
}

// MARK: - DOM-Based HTML & Header Rewriter

/// Real DOM-based HTML5, CSS, and HTTP header transformer for Classic Mac browsers.
///
/// All HTML mutations operate on the parsed WHATWG HTML5 DOM tree produced by
/// `SwiftSoup` (never regular expressions), while CSS `url()`/`@import`/`@charset`
/// values and HTML attribute microsyntaxes (`srcset`, `meta refresh`) use dedicated
/// spec-compliant character lexers.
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
    /// attributes stripped in ``RetroTransformMode/retro`` mode.
    ///
    /// Note: `id` is intentionally **preserved** so `#fragment` in-page anchor links
    /// (`<a href="#section">`) continue to work in Classic browsers.
    private static let retroStrippedAttributes: Set<String> = [
        "style", "class", "srcset", "sizes", "loading", "decoding",
        "fetchpriority", "role", "tabindex", "integrity", "crossorigin",
        "referrerpolicy", "nonce", "slot", "part", "exportparts",
    ]

    /// Rewrites HTTP response headers so vintage browsers remain on plaintext HTTP
    /// through the proxy:
    /// - Rewrites `Location` redirect targets (RFC 9110 §10.2.2) from `https://` (and
    ///   Wayback archive paths when `mode == .wayback`) to `http://`, recording any
    ///   downgraded HTTPS authorities via `onDowngradedAuthority`.
    /// - Strips the `Secure` (RFC 6265 §4.1.2.5) and `SameSite` attributes from
    ///   `Set-Cookie` headers so session cookies continue working over plaintext HTTP.
    ///   ``SecureCookie`` marks those that were `Secure`, so they still only go out over HTTPS.
    public static func rewriteResponseHeaders(
        _ headers: [(name: String, value: String)],
        mode: RetroTransformMode,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)? = nil
    ) -> [(name: String, value: String)] {
        headers.map { (name, value) in
            let lower = name.lowercased()
            if lower == "location" {
                // After a 307 or 308, the browser sends a form there unchanged (RFC 9110 §15.4.8 and §15.4.9).
                let rewritten = rewriteFormURL(
                    value, unwrapWayback: mode == .wayback, onDowngradedAuthority: onDowngradedAuthority
                )
                return (name, rewritten)
            }
            // Netscape's header with the content of `<meta http-equiv="refresh">` (WHATWG HTML §4.2.5.3).
            if lower == "refresh" {
                return (name, rewriteMetaRefreshContent(
                    value, unwrapWayback: mode == .wayback, onDowngradedAuthority: onDowngradedAuthority
                ))
            }
            if lower == "set-cookie" {
                // RFC 6265 §4.1.1: cookie-pair *( ";" SP cookie-av )
                let all = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                var parts = all.filter { part in
                    let p = part.lowercased()
                    return p != "secure" && !p.hasPrefix("samesite=")
                }
                if let pair = parts.first, all.dropFirst().contains(where: { $0.lowercased() == "secure" }) {
                    parts[0] = SecureCookie.marked(pair)
                }
                return (name, parts.joined(separator: "; "))
            }
            return (name, value)
        }
    }

    /// Rewrites a single URL value, optionally unwrapping Wayback Machine prefixes before
    /// downgrading `https://` to `http://`, and notifies `onDowngradedAuthority` whenever
    /// an `https://` authority is downgraded so explicit TLS ports (e.g. `:8443`, `:443`)
    /// can be upgraded back to HTTPS upstream on follow-up requests.
    public static func rewriteURLValue(
        _ url: String,
        unwrapWayback: Bool = false,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)? = nil
    ) -> String {
        let step1 = unwrapWayback ? WaybackURLRewriter.unwrapWaybackURL(url) : url
        return downgradeHTTPSURLString(step1, onDowngradedAuthority: onDowngradedAuthority)
    }

    /// Like ``rewriteURLValue(_:unwrapWayback:onDowngradedAuthority:)`` for an address that forms are sent to, whose
    /// authority is reported with its ``HTTPSAuthorityKey/formPath``.
    ///
    /// - Parameter isBase: Whether `url` is the base of a page's relative addresses, so that any form may use it.
    private static func rewriteFormURL(
        _ url: String, isBase: Bool = false, unwrapWayback: Bool, onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)?
    ) -> String {
        var downgraded: HTTPSAuthorityKey?
        let rewritten = rewriteURLValue(url, unwrapWayback: unwrapWayback) { downgraded = $0 }
        if let downgraded, let onDowngradedAuthority {
            if !isBase, let endpoint = HTTPTargetEndpoint.parse(absoluteURL: rewritten) {
                onDowngradedAuthority(HTTPSAuthorityKey(formAt: endpoint))
            } else {
                onDowngradedAuthority(HTTPSAuthorityKey(host: downgraded.host, port: downgraded.port, formPath: ""))
            }
        }
        return rewritten
    }

    /// Downgrades a single `https://` URL string (case-insensitive per RFC 3986 §3.1) to `http://`.
    ///
    /// When `onDowngradedAuthority` is supplied, records the `(host, port)` that the vintage
    /// browser will subsequently request over HTTP (explicit `:8443` / `:443` stays as-is on
    /// the rewritten URL; default port `https://host/` becomes `http://host/` on port `80`).
    public static func downgradeHTTPSURLString(
        _ url: String,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)? = nil
    ) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased().hasPrefix("https://") {
            let suffix = trimmed.dropFirst("https://".count)
            let downgraded = "http://\(suffix)"
            if let callback = onDowngradedAuthority,
               let parsedDowngraded = HTTPTargetEndpoint.parse(absoluteURL: downgraded) {
                callback(HTTPSAuthorityKey(host: parsedDowngraded.host, port: parsedDowngraded.port))
            }
            return downgraded
        }
        return url
    }

    /// Parses HTML into a WHATWG HTML5 `Document` via `SwiftSoup`.
    ///
    /// For bare HTML fragments that omit document-shell elements (`<!doctype`,
    /// `<html`, `<head`, `<body`, `<title`, `<meta`, `<link`, `<base`, `<frameset`,
    /// `<?xml`), routes through `SwiftSoup.parseBodyFragment` so `HtmlTreeBuilderState`
    /// starts directly in `InBody` rather than recursing 5 levels deep through
    /// `Initial -> BeforeHtml -> BeforeHead -> InHead -> AfterHead -> InBody`
    /// (which can overflow macOS's 512 KB secondary/cooperative worker thread stack
    /// under AddressSanitizer instrumentation).
    ///
    /// Of a page that would take too much time and memory, this is only the beginning (see ``HTMLParsingCost``).
    private static func parseHTMLDocument(_ html: String) throws -> Document {
        let html = HTMLParsingCost.limited(html)
        if hasDocumentShell(html) {
            return try SwiftSoup.parse(html)
        }
        return try SwiftSoup.parseBodyFragment(html)
    }

    /// What ``parseHTMLDocument(_:)`` looks for, in lower case.
    private static let documentShellTags = [
        "<!doctype", "<html", "<head", "<body", "<title", "<meta", "<link", "<base", "<frameset", "<?xml",
    ].map { Array($0.utf8) }

    /// Whether one of ``documentShellTags`` is anywhere in `html`. A long comment or script can come before them.
    private static func hasDocumentShell(_ html: String) -> Bool {
        var html = html
        return html.withUTF8 { text in
            text.indices.contains { start in
                text[start] == UInt8(ascii: "<") && documentShellTags.contains { tag in
                    start + tag.count <= text.count && tag.indices.allSatisfy { index in
                        let byte = text[start + index]
                        return (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                            ? byte | 0x20 == tag[index] : byte == tag[index]
                    }
                }
            }
        }
    }

    /// Pass-through TLS Downgrade (``RetroTransformMode/passthrough`` and
    /// ``RetroTransformMode/wayback``): parses `html` into a WHATWG HTML5 DOM via
    /// `SwiftSoup`, rewrites `https://` (and optionally Wayback) URLs across all URL
    /// attributes, `srcset` lists, `<meta http-equiv="refresh">`, inline `style`
    /// attributes, and `<style>` blocks, normalizes `<meta charset>` declarations to
    /// `utf-8` when `normalizeCharsetToUTF8` is `true`, and serializes clean HTML
    /// without reusing raw source entity slices (so modern hexadecimal character
    /// references such as `&#x2F;` and `&#x27;` are emitted as decoded characters
    /// compatible with HTML 3.2 browsers like Mac OS 8.1 Internet Explorer 4.01).
    ///
    /// - Parameter formCharset: The character set in which the site expects the page's forms and the queries of its
    ///   links. From a page that was changed to UTF-8 the browser sends UTF-8, so ``RetroFormCharset`` marks the forms
    ///   to be converted back, and the queries are percent-encoded here.
    public static func rewriteHTMLForTLSDowngrade(
        _ html: String,
        unwrapWayback: Bool = false,
        normalizeCharsetToUTF8: Bool = false,
        formCharset: String = "utf-8",
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)? = nil
    ) -> String {
        do {
            let doc = try parseHTMLDocument(html)
            doc.outputSettings()
                .syntax(syntax: .html)
                .prettyPrint(pretty: false)
            try downgradeDOMURLs(
                in: doc,
                unwrapWayback: unwrapWayback,
                onDowngradedAuthority: onDowngradedAuthority
            )
            if normalizeCharsetToUTF8 {
                try normalizeDocumentMetaCharsetToUTF8(doc)
                try RetroFormCharset.markForms(in: doc, pageCharset: formCharset, sentAs: .utf8)
                try encodeQueries(in: doc, pageCharset: formCharset)
            }
            // When the source HTML contains HTML 4.0+ hexadecimal numeric references
            // (`&#x...;` / `&#X...;`), serialize without SwiftSoup's raw source-range
            // reuse optimization so parsed characters (e.g. `&#x2F;` -> `/`, `&#x27;` -> `'`)
            // are emitted cleanly instead of being copied verbatim into Classic browsers
            // (such as Mac OS 8.1 IE 4.01) that mangle `&#x...;` into `x2F;` / `x27;`.
            if html.contains("&#x") || html.contains("&#X") {
                let utf8Bytes = try doc.outerHtmlUTF8WithoutSourceReuse()
                return String(decoding: utf8Bytes, as: UTF8.self)
            }
            return try doc.outerHtml()
        } catch {
            return html
        }
    }

    /// Rewrites `https://` (and optionally Wayback) URLs inside CSS stylesheets
    /// (`url(...)` tokens and `@import` rules) using a W3C CSS Syntax Module Level 3
    /// character lexer that respects CSS `/* ... */` comments and string escapes.
    ///
    /// When `normalizeCharsetToUTF8` is `true`, any leading `@charset "...";` declaration
    /// is normalized to `@charset "utf-8";` so emitted bytes and CSS declarations agree.
    public static func rewriteCSSForTLSDowngrade(
        _ css: String,
        unwrapWayback: Bool = false,
        normalizeCharsetToUTF8: Bool = false,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)? = nil
    ) -> String {
        CSSURLRewriter.rewrite(
            css,
            unwrapWayback: unwrapWayback,
            normalizeCharsetToUTF8: normalizeCharsetToUTF8,
            onDowngradedAuthority: onDowngradedAuthority
        )
    }

    /// Retro / Readability Mode (``RetroTransformMode/retro``):
    /// Parses `html` with `SwiftSoup` and transforms the DOM into compact HTML 4.01
    /// Transitional markup suitable for 68k and early PowerPC browsers:
    /// 1. Extracts `<title>` and any `<base href="...">` (WHATWG HTML §4.2.3) via the DOM
    ///    before discarding `<head>`, preserving the downgraded `<base href>` in the output.
    ///    A `<meta http-equiv="refresh">` stays too, because it can be all that a page has.
    /// 2. Prunes executable/heavy elements (`<script>`, `<style>`, `<svg>`, `<iframe>`,
    ///    `<canvas>`, `<template>`, `<video>`, `<audio>`, `<object>`, `<embed>`, `<link>`, `<meta>`).
    /// 3. Drops `<picture> <source>` (WebP/AVIF candidates) and unwraps `<picture>` and
    ///    `<noscript>` so fallback `<img>` and text remain visible.
    /// 4. Removes all DOM `Comment` nodes recursively.
    /// 5. Maps HTML5 semantic containers to `<div>` / `<p><i>` / `<p><b>` and strips
    ///    modern styling/scripting attributes while preserving `id` for `#fragment` links.
    /// 6. Downgrades remaining `https://` URLs to `http://`, translates smart typography,
    ///    and encodes remaining non-ASCII scalars as HTML numeric character references
    ///    (`&#...;`) so emitted bytes strictly agree with `charset=iso-8859-1`.
    ///
    /// - Parameter formCharset: The character set in which the site expects the page's forms and the queries of
    ///   its links. The browser will send Latin-1, so ``RetroFormCharset`` marks the forms to be converted back.
    public static func simplifyHTMLForRetroBrowser(
        _ html: String,
        pageURL: String? = nil,
        formCharset: String = "iso-8859-1",
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)? = nil
    ) -> String {
        do {
            let doc = try parseHTMLDocument(html)
            doc.outputSettings()
                .syntax(syntax: .html)
                .prettyPrint(pretty: false)
                .escapeMode(.base)

            // 1. Extract decoded document title and optional `<base href>` before discarding <head>.
            let rawTitle = (try? doc.title())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = rawTitle.isEmpty ? (pageURL ?? "Retro Page") : rawTitle

            var preservedBaseHref: String?
            if let baseEl = try doc.head()?.select("base[href]").first() {
                let rawBase = try baseEl.attr("href").trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawBase.isEmpty {
                    preservedBaseHref = percentEncodeNonASCII(rewriteFormURL(
                        rawBase,
                        isBase: true,
                        unwrapWayback: false,
                        onDowngradedAuthority: onDowngradedAuthority
                    ), queryCharset: formCharset)
                }
            }

            let refresh = try retroRefresh(
                of: doc, pageCharset: formCharset, onDowngradedAuthority: onDowngradedAuthority
            )

            if let frameset = try doc.select("frameset").first(), try doc.select("body").first() == nil {
                return try retroFramesetDocument(
                    frameset, title: title, baseHref: preservedBaseHref, refresh: refresh, formCharset: formCharset,
                    onDowngradedAuthority: onDowngradedAuthority
                )
            }

            guard let body = doc.body() else {
                return wrapRetroHTMLDocument(title: title, baseHref: preservedBaseHref, refresh: refresh, bodyHTML: "")
            }

            // 2. to 5.
            try cleanForRetro(body)

            // 6. Rewrite remaining https:// URLs across all surviving DOM elements.
            try downgradeDOMURLs(
                in: body,
                unwrapWayback: false,
                onDowngradedAuthority: onDowngradedAuthority
            )
            try prepareCharactersForRetro(in: body, pageCharset: formCharset)
            try RetroFormCharset.markForms(in: body, pageCharset: formCharset)

            // 7. Serialize WITHOUT SwiftSoup raw source-range reuse so that EVERY parsed
            //    hex/decimal/named HTML entity (`&#x2F;`, `&#x27;`, `&ndash;`, `&mdash;`,
            //    `&ldquo;`, `&rdquo;`, `&apos;`, etc.) is emitted from the decoded DOM tree
            //    with only minimal HTML 2.0/3.2 escaping (`&amp;`, `&lt;`, `&gt;`, `&quot;`,
            //    `&nbsp;`). Then encode non-ASCII scalars as HTML 3.2 entities or decimal
            //    `&#...;` references for strict `charset=iso-8859-1` byte agreement.
            let freshBodyHTML = String(decoding: try body.htmlUTF8WithoutSourceReuse(), as: UTF8.self)
            let asciiSafeBody = encodeForRetroBrowser(freshBodyHTML)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            return wrapRetroHTMLDocument(
                title: title, baseHref: preservedBaseHref, refresh: refresh, bodyHTML: asciiSafeBody
            )
        } catch {
            return wrapRetroHTMLDocument(
                title: pageURL ?? "Retro Page",
                baseHref: nil,
                refresh: nil,
                bodyHTML: encodeNonASCIIAsNumericEntities(escapeHTML(html))
            )
        }
    }

    /// The content of a page's `<meta http-equiv="refresh">`, which browsers know since Netscape 1.1, for the
    /// simplified page. `nil` if there is none that a browser would follow (WHATWG HTML §4.2.5.3).
    private static func retroRefresh(
        of document: Document, pageCharset: String, onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)?
    ) throws -> String? {
        for meta in try document.select("meta[http-equiv][content]").array()
        where try meta.attr("http-equiv").trimmingCharacters(in: .whitespaces).lowercased() == "refresh" {
            let content = try meta.attr("content").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = content.first, ("0"..."9").contains(first) || first == "." else { continue }
            var isScript = false
            let refresh = rewriteRefresh(content) { url in
                isScript = isScriptSchemeURL(url)
                return percentEncodeNonASCII(
                    rewriteURLValue(url, onDowngradedAuthority: onDowngradedAuthority), queryCharset: pageCharset
                )
            }
            if !isScript { return refresh }
        }
        return nil
    }

    /// Steps 2 to 5 of ``simplifyHTMLForRetroBrowser(_:pageURL:onDowngradedAuthority:)``: takes out
    /// or replaces what Classic Mac browsers do not know.
    private static func cleanForRetro(_ body: Element) throws {
        // 2. Remove executable, stylesheet, vector, and media elements via DOM selectors.
        try forEach(in: body, matching: retroRemovedSelector) { try $0.remove() }

        // 3. Unwrap <picture> (preserving fallback <img>) and <noscript> fallback markup,
        //    then re-prune any forbidden tags that were nested inside <noscript>.
        var pictureSources: [Element] = []
        try walk(body, context: false) { element, isInPicture in
            let tag = element.tagName().lowercased()
            if tag == "source", isInPicture { pictureSources.append(element) }
            if tag == "picture" { isInPicture = true }
        }
        for source in pictureSources {
            try WorkLimit.check()
            try source.remove()
        }
        try forEach(in: body, matching: "picture, noscript") { try $0.unwrap() }
        try forEach(in: body, matching: retroRemovedSelector) { try $0.remove() }

        // 4. Strip HTML comment nodes recursively from the DOM tree.
        try removeCommentNodes(in: body)

        // 5. Downgrade HTML5 semantic tags and prune modern attributes (preserving `id`).
        let allElements = try body.getAllElements().array()
        for el in allElements {
            try WorkLimit.check()
            if el === body { continue }
            let tagLower = el.tagName().lowercased()

            if semanticDivTags.contains(tagLower) {
                try el.tagName("div")
            } else if tagLower == "figcaption" {
                try el.tagName("p")
                try wrapChildren(of: el, in: "i")
            } else if tagLower == "summary" {
                try el.tagName("p")
                try wrapChildren(of: el, in: "b")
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

            // Neutralize `javascript:` and `vbscript:` pseudo-protocol URLs (RFC 3986 §3.1)
            // so clicking links or submitting forms in Classic IE 4.01 / Netscape never
            // triggers JScript runtime errors.
            for attrName in singleURLAttributes where el.hasAttr(attrName) {
                let val = try el.attr(attrName)
                if isScriptSchemeURL(val) {
                    if attrName == "href" {
                        try el.attr("href", "#")
                    } else {
                        try el.removeAttr(attrName)
                    }
                }
            }
        }
    }

    /// A frameset page for ``RetroTransformMode/retro``. It has no body to simplify, only frames
    /// (HTML 4.01 section 16.2), which browsers know since Netscape 2. Each frame's page goes through
    /// the proxy by itself.
    private static func retroFramesetDocument(
        _ frameset: Element,
        title: String,
        baseHref: String?,
        refresh: String?,
        formCharset: String,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)?
    ) throws -> String {
        for element in try frameset.getAllElements().array() {
            try WorkLimit.check()
            for attribute in element.getAttributes()?.asList() ?? [] {
                let key = attribute.getKey()
                if key.lowercased().hasPrefix("on") || isScriptSchemeURL(attribute.getValue()) {
                    try element.removeAttr(key)
                }
            }
        }
        try downgradeDOMURLs(in: frameset, unwrapWayback: false, onDowngradedAuthority: onDowngradedAuthority)
        try prepareCharactersForRetro(in: frameset, pageCharset: formCharset)

        // The parser keeps the content of <noframes>, for browsers without frames, as plain text.
        let noFramesElements = try frameset.select("noframes")
        let content = noFramesElements.array().flatMap { $0.getChildNodes() }.map { node in
            (node as? TextNode)?.getWholeText() ?? (node as? DataNode)?.getWholeData() ?? ""
        }.joined()
        try noFramesElements.remove()
        var noFrames = ""
        if !content.isEmpty, let body = try parseHTMLDocument(content).body() {
            try cleanForRetro(body)
            try downgradeDOMURLs(in: body, unwrapWayback: false, onDowngradedAuthority: onDowngradedAuthority)
            try prepareCharactersForRetro(in: body, pageCharset: formCharset)
            try RetroFormCharset.markForms(in: body, pageCharset: formCharset)
            noFrames = String(decoding: try body.htmlUTF8WithoutSourceReuse(), as: UTF8.self)
        }
        if !noFrames.isEmpty { noFrames = "<noframes><body>\(noFrames)</body></noframes>" }

        let holder = Element(try Tag.valueOf("div"), "")
        try holder.appendChild(frameset)
        var frames = String(decoding: try holder.htmlUTF8WithoutSourceReuse(), as: UTF8.self)
        if let end = frames.range(of: "</frameset>", options: .backwards) {
            frames.insert(contentsOf: noFrames, at: end.lowerBound)
        }
        return retroHTMLDocument(
            doctype: "-//W3C//DTD HTML 4.01 Frameset//EN", title: title, baseHref: baseHref,
            refresh: refresh, content: encodeForRetroBrowser(frames)
        )
    }

    /// Escapes the four XML/HTML syntax metacharacters (`&`, `<`, `>`, `"`).
    public static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Replaces modern Unicode punctuation in text that a person reads with 7-bit ASCII.
    ///
    /// Classic Mac OS browsers such as Internet Explorer 4.01 (Mac OS 8.1) and Netscape Navigator 3–4 show
    /// neither the characters nor the HTML 4.0 entities for them (`&ndash;`, `&ldquo;`, `&hellip;`). This changes
    /// the text, so it is only for what is shown, never for an address or a value that goes back to the site.
    static func plainTypography(_ text: String) -> String {
        // Most text has nothing to replace.
        guard text.utf8.contains(where: { $0 > 0x7F }) else { return text }
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x2014, 0x2015: // em dash (—), horizontal bar (―)
                out.append("--")
            case 0x2010, 0x2011, 0x2012, 0x2013, 0x2212: // hyphens, figure dash, en dash (–), minus (−)
                out.append("-")
            case 0x2018, 0x2019, 0x201A, 0x201B, 0x2032: // curly single quotes (‘ ’ ‚ ‛) & prime
                out.append("'")
            case 0x201C, 0x201D, 0x201E, 0x201F, 0x2033: // curly double quotes (“ ” „ ‟) & double prime
                out.append("\"")
            case 0x2026: // horizontal ellipsis (…)
                out.append("...")
            case 0x2022, 0x2023, 0x25AA, 0x25CF: // bullets (• ‣ ▪ ●)
                out.append("*")
            case 0x2122: // trademark sign (™)
                out.append("(TM)")
            case 0x20AC: // euro sign (€)
                out.append("EUR")
            case 0x2190: // leftwards arrow (←)
                out.append("<-")
            case 0x2192: // rightwards arrow (→)
                out.append("->")
            case 0x2194: // left right arrow (↔)
                out.append("<->")
            case 0x2039: // single left-pointing angle quotation mark (‹)
                out.append("<")
            case 0x203A: // single right-pointing angle quotation mark (›)
                out.append(">")
            case 0x2002, 0x2003, 0x2004, 0x2005, 0x2006, 0x2007, 0x2008, 0x2009, 0x200A, 0x202F, 0x205F:
                // Typographic spaces (en/em/thin/narrow NBSP) -> standard ASCII space.
                out.append(" ")
            case 0x200B, 0x200C, 0x200D, 0xFEFF:
                // Zero-width spaces/joiners and BOM -> omit (HTML 3.2 browsers render as `?`).
                break
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Encodes the non-ASCII characters of finished HTML: the named characters of HTML 3.2 (W3C REC-html32) for
    /// the common signs, and numbers for the rest. The meaning stays the same, also in attributes.
    private static func encodeForRetroBrowser(_ html: String) -> String {
        var out = ""
        out.reserveCapacity(html.utf8.count)
        for scalar in html.unicodeScalars {
            switch scalar.value {
            case ...0x7F: out.unicodeScalars.append(scalar)
            case 0x00A0: out.append("&nbsp;")
            case 0x00A9: out.append("&copy;")
            case 0x00AE: out.append("&reg;")
            case 0x00B7: out.append("&middot;")
            case 0x00D7: out.append("&times;")
            default: out.append("&#\(scalar.value);")
            }
        }
        return out
    }

    /// Attributes whose text a browser shows.
    private static let visibleTextAttributes = ["alt", "title", "label", "summary", "standby"]

    /// Makes the characters of a page fit for a browser that knows only Latin-1: plain punctuation in the text it
    /// shows, and percent-encoded addresses. What a form sends back to the site stays as it is.
    private static func prepareCharactersForRetro(in root: Element, pageCharset: String) throws {
        for element in try root.getAllElements().array() {
            try WorkLimit.check()
            for name in singleURLAttributes where element.hasAttr(name) {
                let url = try element.attr(name)
                let encoded = percentEncodeNonASCII(url, queryCharset: pageCharset)
                if encoded != url { try element.attr(name, encoded) }
            }
            for name in visibleTextAttributes where element.hasAttr(name) {
                let text = try element.attr(name)
                let plain = plainTypography(text)
                if plain != text { try element.attr(name, plain) }
            }
            let tag = element.tagName().lowercased()
            // The user edits this text and sends it back.
            if tag == "textarea" { continue }
            if tag == "input", !element.hasAttr("name"), element.hasAttr("value") {
                // The label of a button that sends nothing
                try element.attr("value", plainTypography(try element.attr("value")))
            }
            if tag == "option", !element.hasAttr("value") {
                // Without `value` the text is what the form sends (HTML 4.01 §17.6.1).
                let text = try element.text()
                if plainTypography(text) != text { try element.attr("value", text) }
            }
            for case let node as TextNode in element.getChildNodes() {
                let text = node.getWholeText()
                let plain = plainTypography(text)
                if plain != text { node.text(plain) }
            }
        }
    }

    /// Percent-encodes the non-ASCII characters of an address: as UTF-8 in the path (RFC 3987 §3.1), and in the query
    /// in the page's character set, as browsers do (WHATWG URL §4.4, "query state", and §1.3, "percent-encode after
    /// encoding"). A character that the set lacks becomes a percent-encoded reference such as `&#8364;`.
    ///
    /// An old browser would send them as Latin-1 bytes, or not at all. Left alone are the host, which would need
    /// another encoding (RFC 3492), and the fragment, which has to match a name in the page.
    ///
    /// - Parameter queryCharset: Name of the page's character set. Only web addresses use it, not `mailto:`.
    /// - Parameter onlyQuery: Whether to leave the path alone.
    static func percentEncodeNonASCII(_ url: String, queryCharset: String = "utf-8", onlyQuery: Bool = false) -> String {
        guard url.utf8.contains(where: { $0 > 0x7F }) else { return url }
        let fragmentStart = url.firstIndex(of: "#") ?? url.endIndex
        var pathStart = url.startIndex
        if let slashes = url[..<fragmentStart].range(of: "//"),
           slashes.lowerBound == url.startIndex || url[..<slashes.lowerBound].last == ":",
           !url[..<slashes.lowerBound].contains(where: { "/?".contains($0) }) {
            pathStart = url[slashes.upperBound..<fragmentStart].firstIndex { "/?".contains($0) } ?? fragmentStart
        }
        let queryStart = url[pathStart..<fragmentStart].firstIndex(of: "?") ?? fragmentStart
        // Without a scheme the address is relative to the page's own (RFC 3986 §4.2).
        let scheme = url.firstIndex { ":/?#".contains($0) }.flatMap { url[$0] == ":" ? url[..<$0].lowercased() : nil }
        let isWebAddress = scheme.map { ["http", "https", "ftp", "file"].contains($0.trimmingCharacters(in: .whitespaces)) } ?? true
        if onlyQuery, !isWebAddress { return url }

        func encoded(_ part: Substring, _ charset: HTMLTextDecoder.Charset) -> String {
            var out = String.UnicodeScalarView()
            var rest = part.unicodeScalars[...]
            while let scalar = rest.first {
                if scalar.isASCII {
                    out.append(rest.removeFirst())
                    continue
                }
                let run = rest.prefix { !$0.isASCII }
                rest = rest[run.endIndex...]
                let bytes = HTMLTextDecoder.encode(String(run), charset)
                out.append(contentsOf: RetroFormCharset.percentEncoded(bytes).map { Unicode.Scalar($0) })
            }
            return String(out)
        }
        let path = url[pathStart..<queryStart]
        let charset = isWebAddress ? RetroFormCharset.outputCharset(named: queryCharset) : .utf8
        return url[..<pathStart] + (onlyQuery ? String(path) : encoded(path, .utf8))
            + encoded(url[queryStart..<fragmentStart], charset) + url[fragmentStart...]
    }

    /// Percent-encodes the queries of a page's addresses in its own character set. The browser gets the page in UTF-8 and
    /// would send them in that.
    private static func encodeQueries(in root: Element, pageCharset: String) throws {
        if case .utf8 = RetroFormCharset.outputCharset(named: pageCharset) { return }
        func encoded(_ url: String) -> String { percentEncodeNonASCII(url, queryCharset: pageCharset, onlyQuery: true) }
        for element in try root.getAllElements().array() {
            try WorkLimit.check()
            for name in singleURLAttributes where element.hasAttr(name) {
                let url = try element.attr(name)
                if encoded(url) != url { try element.attr(name, encoded(url)) }
            }
            if element.tagName().lowercased() == "meta", try element.attr("http-equiv").lowercased() == "refresh" {
                let content = try element.attr("content")
                let refresh = rewriteRefresh(content, rewrite: encoded)
                if refresh != content { try element.attr("content", refresh) }
            }
        }
    }

    /// Returns `true` when `rawURL` uses an executable script pseudo-scheme (`javascript:`
    /// or `vbscript:`), ignoring leading ASCII whitespace and control characters per
    /// WHATWG URL Standard §4.3.
    private static func isScriptSchemeURL(_ rawURL: String) -> Bool {
        var scheme = ""
        for scalar in rawURL.unicodeScalars {
            // WHATWG URL §4.3: ignore ASCII tabs, newlines, and leading C0 controls/spaces.
            if scalar.value <= 0x20 {
                if scheme.isEmpty { continue }
                if scalar.value == 0x09 || scalar.value == 0x0A || scalar.value == 0x0D { continue }
                return false
            }
            if scalar == ":" {
                let lower = scheme.lowercased()
                return lower == "javascript" || lower == "vbscript"
            }
            // Limit scan to the longest scheme prefix we care about ("javascript").
            if scheme.count >= 12 { return false }
            scheme.unicodeScalars.append(scalar)
        }
        return false
    }

    /// Encodes every non-ASCII Unicode scalar (`> 0x7F`) as a decimal HTML numeric
    /// character reference (`&#<codepoint>;`, WHATWG HTML §13.5).
    ///
    /// Emitting pure 7-bit ASCII guarantees strict byte-level agreement with declared
    /// `charset=iso-8859-1` headers while remaining universally readable in UTF-8 and
    /// MacRoman Classic browsers.
    public static func encodeNonASCIIAsNumericEntities(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            if scalar.value > 0x7F {
                out.append("&#\(scalar.value);")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    // MARK: - DOM Traversal Helpers

    /// Visits `root` and all elements in it in the order of the page. What `visit` changes in `context` counts for the
    /// elements inside the one it was called with. Not recursive, for the same reason as `removeCommentNodes`.
    static func walk<Context>(
        _ root: Element, context: Context, _ visit: (Element, inout Context) throws -> Void
    ) throws {
        var remaining = [(element: root, context: context)]
        while let (element, inherited) = remaining.popLast() {
            try WorkLimit.check()
            var context = inherited
            try visit(element, &context)
            for case let child as Element in element.getChildNodes().reversed() {
                remaining.append((child, context))
            }
        }
    }

    /// Calls `change` with each element that `selector` finds. Taking one out moves all that follow it, so with many of
    /// them it can take long.
    private static func forEach(in root: Element, matching selector: String, _ change: (Element) throws -> Void) throws {
        for element in try root.select(selector).array() {
            try WorkLimit.check()
            try change(element)
        }
    }

    /// Walks every `Element` in `root` to downgrade `https://` (and optional Wayback)
    /// URLs in standard URL attributes, `srcset`, `<meta http-equiv="refresh">`, inline
    /// `style` attributes, and `<style>` blocks.
    private static func downgradeDOMURLs(
        in root: Element,
        unwrapWayback: Bool,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)?
    ) throws {
        for el in try root.getAllElements().array() {
            try WorkLimit.check()
            for attrName in singleURLAttributes {
                if el.hasAttr(attrName) {
                    let oldVal = try el.attr(attrName)
                    let isBase = attrName == "href" && el.tagName().lowercased() == "base"
                    let newVal = isBase || attrName == "action" || attrName == "formaction"
                        ? rewriteFormURL(
                            oldVal, isBase: isBase, unwrapWayback: unwrapWayback,
                            onDowngradedAuthority: onDowngradedAuthority
                        )
                        : rewriteURLValue(
                            oldVal, unwrapWayback: unwrapWayback, onDowngradedAuthority: onDowngradedAuthority
                        )
                    if newVal != oldVal {
                        try el.attr(attrName, newVal)
                    }
                }
            }

            if el.hasAttr("srcset") {
                let oldSrcset = try el.attr("srcset")
                let newSrcset = rewriteSrcset(
                    oldSrcset,
                    unwrapWayback: unwrapWayback,
                    onDowngradedAuthority: onDowngradedAuthority
                )
                if newSrcset != oldSrcset {
                    try el.attr("srcset", newSrcset)
                }
            }

            // WHATWG HTML §4.2.5.3: <meta http-equiv="refresh" content="5;url=https://...">
            if el.tagName().lowercased() == "meta",
               try el.attr("http-equiv").lowercased() == "refresh",
               el.hasAttr("content") {
                let oldContent = try el.attr("content")
                let newContent = rewriteMetaRefreshContent(
                    oldContent,
                    unwrapWayback: unwrapWayback,
                    onDowngradedAuthority: onDowngradedAuthority
                )
                if newContent != oldContent {
                    try el.attr("content", newContent)
                }
            }

            if el.hasAttr("style") {
                let oldStyle = try el.attr("style")
                let newStyle = rewriteCSSForTLSDowngrade(
                    oldStyle,
                    unwrapWayback: unwrapWayback,
                    normalizeCharsetToUTF8: false,
                    onDowngradedAuthority: onDowngradedAuthority
                )
                if newStyle != oldStyle {
                    try el.attr("style", newStyle)
                }
            }

            // Rewrite CSS inside inline <style> data nodes.
            if el.tagName().lowercased() == "style" {
                let cssData = el.data()
                if !cssData.isEmpty {
                    let rewrittenCSS = rewriteCSSForTLSDowngrade(
                        cssData,
                        unwrapWayback: unwrapWayback,
                        normalizeCharsetToUTF8: false,
                        onDowngradedAuthority: onDowngradedAuthority
                    )
                    if rewrittenCSS != cssData {
                        try el.html(rewrittenCSS)
                    }
                }
            }
        }
    }

    /// Updates `<meta charset="...">` and `<meta http-equiv="Content-Type" content="...">`
    /// declarations in `doc` to `utf-8` so HTML meta declarations match re-encoded UTF-8 bytes.
    private static func normalizeDocumentMetaCharsetToUTF8(_ doc: Document) throws {
        for meta in try doc.select("meta").array() {
            if meta.hasAttr("charset") {
                try meta.attr("charset", "utf-8")
            }
            if try meta.attr("http-equiv").lowercased() == "content-type" && meta.hasAttr("content") {
                try meta.attr("content", "text/html; charset=utf-8")
            }
        }
    }

    /// Puts everything inside `element` into a new `tag` element. The nodes stay the same ones, so
    /// a list of elements made earlier still holds them.
    private static func wrapChildren(of element: Element, in tag: String) throws {
        let children = element.getChildNodes()
        let wrapper = try element.appendElement(tag)
        try wrapper.addChildren(children)
    }

    /// Removes all `SwiftSoup.Comment` nodes beneath `node`. Not recursive: the page chooses
    /// the nesting depth (up to the parser's limit), and the proxy runs this on threads with small
    /// stacks.
    private static func removeCommentNodes(in node: Node) throws {
        var remaining = [node]
        while let current = remaining.popLast() {
            try WorkLimit.check()
            let children = current.getChildNodes()
            let kept = children.filter { !($0 is Comment) }
            // Removing them one by one would move all later children each time.
            if kept.count < children.count, let element = current as? Element {
                element.empty()
                try element.addChildren(kept)
            }
            remaining += kept
        }
    }

    /// Wraps simplified body HTML in an HTML 4.01 Transitional shell with explicit
    /// high-contrast colors (`bgcolor`, `text`, `link`, `vlink`) and optional `<base href>`.
    private static func wrapRetroHTMLDocument(title: String, baseHref: String?, refresh: String?, bodyHTML: String) -> String {
        retroHTMLDocument(
            doctype: "-//W3C//DTD HTML 4.01 Transitional//EN",
            title: title,
            baseHref: baseHref,
            refresh: refresh,
            content: """
            <body bgcolor="#FFFFFF" text="#000000" link="#0000EE" vlink="#551A8B">
            \(bodyHTML)
            </body>
            """
        )
    }

    /// A page with a clean `<head>`, followed by `content`, its body or frameset.
    private static func retroHTMLDocument(
        doctype: String, title: String, baseHref: String?, refresh: String?, content: String
    ) -> String {
        let escapedTitle = encodeForRetroBrowser(escapeHTML(plainTypography(title)))
        let baseTag: String
        if let baseHref, !baseHref.isEmpty {
            let safeBase = encodeNonASCIIAsNumericEntities(escapeHTML(baseHref))
            baseTag = "\n<base href=\"\(safeBase)\">"
        } else {
            baseTag = ""
        }
        let refreshTag = refresh.map {
            "\n<meta http-equiv=\"Refresh\" content=\"\(encodeNonASCIIAsNumericEntities(escapeHTML($0)))\">"
        } ?? ""
        return """
        <!DOCTYPE HTML PUBLIC "\(doctype)">
        <html>
        <head>
        <meta http-equiv="Content-Type" content="text/html; charset=iso-8859-1">\(baseTag)\(refreshTag)
        <title>\(escapedTitle)</title>
        </head>
        \(content)
        </html>
        """
    }

    // MARK: - WHATWG Attribute Microsyntax Parsers (No Regexes)

    /// Parses and rewrites an HTML `srcset` attribute following the WHATWG HTML Living
    /// Standard §4.8.4.2.1 ("Parsing a srcset attribute") state machine.
    public static func rewriteSrcset(
        _ srcset: String,
        unwrapWayback: Bool,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)? = nil
    ) -> String {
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
                    results.append(rewriteURLValue(rawURL, unwrapWayback: unwrapWayback, onDowngradedAuthority: onDowngradedAuthority))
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

            let rewrittenURL = rewriteURLValue(rawURL, unwrapWayback: unwrapWayback, onDowngradedAuthority: onDowngradedAuthority)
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
    public static func rewriteMetaRefreshContent(
        _ content: String,
        unwrapWayback: Bool,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)? = nil
    ) -> String {
        rewriteRefresh(content) {
            rewriteURLValue($0, unwrapWayback: unwrapWayback, onDowngradedAuthority: onDowngradedAuthority)
        }
    }

    /// `content` with its address changed by `rewrite`, or as it is if it has none.
    private static func rewriteRefresh(_ content: String, rewrite: (String) -> String) -> String {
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

        let rewritten = rewrite(urlRaw)
        let urlPart = quote.map { "\($0)\(rewritten)\($0)" } ?? rewritten
        return hasURLPrefix ? "\(prefix)url=\(urlPart)" : "\(prefix)\(urlPart)"
    }
}

// MARK: - CSS Syntax Module Level 3 Lexer (No Regexes)

/// Character-by-character CSS URL rewriter implementing relevant lexical rules from
/// W3C CSS Syntax Module Level 3 §4.3:
/// - Passes `/* ... */` comments verbatim without rewriting commented-out URLs (§4.3.2).
/// - Respects CSS string escapes (`\"`, `\'`, `\\`) inside quoted strings (§4.3.5).
/// - Rewrites `url(...)` functions (§4.3.6), `@import "..."` rules, and optionally
///   normalizes `@charset "...";` rules to `@charset "utf-8";`.
private enum CSSURLRewriter {
    static func rewrite(
        _ css: String,
        unwrapWayback: Bool,
        normalizeCharsetToUTF8: Bool,
        onDowngradedAuthority: ((HTTPSAuthorityKey) -> Void)?
    ) -> String {
        let chars = Array(css)
        let count = chars.count
        var output = ""
        output.reserveCapacity(css.count)
        var i = 0
        var nextCheck = 0

        while i < count {
            if i >= nextCheck {
                if WorkLimit.isOver { return output }
                nextCheck = i + 4096
            }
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

            // 2. `@charset "...";` normalization when re-emitting CSS as UTF-8.
            if normalizeCharsetToUTF8 && chars[i] == "@" && matchesASCII(chars, at: i, literal: "@charset") {
                output.append("@charset")
                i += 8
                while i < count && chars[i].isWhitespace {
                    output.append(chars[i])
                    i += 1
                }
                if i < count && (chars[i] == "'" || chars[i] == "\"") {
                    let (_, nextIdx) = consumeQuotedString(chars, startingAt: i)
                    output.append("\"utf-8\"")
                    i = nextIdx
                    continue
                }
                continue
            }

            // 3. `@import` at-rule followed by a quoted string (CSS Cascading §3).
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
                    let rewritten = HTMLRewriter.rewriteURLValue(
                        rawString,
                        unwrapWayback: unwrapWayback,
                        onDowngradedAuthority: onDowngradedAuthority
                    )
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

            // 4. `url(...)` token (CSS Syntax Level 3 §4.3.6), guarded against matching inside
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
                        let rewritten = HTMLRewriter.rewriteURLValue(
                            rawString,
                            unwrapWayback: unwrapWayback,
                            onDowngradedAuthority: onDowngradedAuthority
                        )
                        output.append(quote)
                        output.append(rewritten)
                        if nextIdx <= count && nextIdx > i + 1 && chars[nextIdx - 1] == quote {
                            output.append(quote)
                        }
                        i = nextIdx
                    } else {
                        let start = i
                        while i < count && chars[i] != ")" {
                            if chars[i] == "\\" && i + 1 < count {
                                i += 2
                            } else {
                                i += 1
                            }
                        }
                        let rawURL = String(chars[start..<i]).trimmingCharacters(in: .whitespaces)
                        output.append(
                            HTMLRewriter.rewriteURLValue(
                                rawURL,
                                unwrapWayback: unwrapWayback,
                                onDowngradedAuthority: onDowngradedAuthority
                            )
                        )
                        if i < count && chars[i] == ")" {
                            output.append(")")
                            i += 1
                        }
                    }
                    continue
                }
            }

            // 5. Standalone CSS string literal (e.g. `content: "url(https://...)"`): copy verbatim.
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
#endif
