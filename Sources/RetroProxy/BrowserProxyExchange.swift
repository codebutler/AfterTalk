// BrowserProxyExchange.swift
// RetroProxy
//
// The decisions of the web demo's Retro Proxy that need no network, so that they can be tested
// outside a browser.

import Foundation

/// Rules for the proxy in the web demo (`WASIRetroHTTPProxy`).
///
/// The demo has two ways to a web server, and each has limits the desktop app does not have:
/// - A TCP stream through the Wisp relay. It reaches any server, but has no TLS, so only `http://`.
/// - The browser's own `fetch()`. It speaks TLS, but shows the page only if the site allows other
///   origins to read it (CORS, WHATWG Fetch §3.2).
public enum BrowserProxyExchange {
    /// Largest page or file the demo passes on. Everything is held in the page's memory.
    public static let maxBodyBytes = 16 * 1024 * 1024

    /// Whether `endpoint` can be put into a request. The host still has its port when that was not
    /// a number up to 65535, and a space or control character would change the request line
    /// (RFC 9112 §3).
    public static func isValid(_ endpoint: HTTPTargetEndpoint) -> Bool {
        let host = endpoint.host
        let isIPv6 = host.filter { $0 == ":" }.count > 1
        guard endpoint.port != 0, isIPv6 || !host.contains(":") else { return false }
        return (host + endpoint.pathAndQuery).unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value != 0x7F }
    }

    /// The `https://` address to load instead when `response` only sends the browser from the `http://`
    /// address to the same one with `https://`.
    ///
    /// The old browser can't follow that. Every `https://` link it gets is changed to `http://`, so it
    /// would ask for the same address for ever.
    public static func secureAddress(
        redirectedToBy response: HTTPResponse, from endpoint: HTTPTargetEndpoint
    ) -> HTTPTargetEndpoint? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode), endpoint.scheme == "http",
              let location = response.headerValue(named: "Location"),
              let target = HTTPTargetEndpoint.parse(absoluteURL: location), target.scheme == "https",
              target.host.lowercased() == endpoint.host.lowercased(),
              target.pathAndQuery == endpoint.pathAndQuery else { return nil }
        // After the change to `http://`, a default port is the default port again.
        let requestedAs = target.port == 443 ? 80 : target.port
        return requestedAs == endpoint.port ? target : nil
    }

    /// Names the server that an `http://` address of the old browser leads to.
    public static func authority(of endpoint: HTTPTargetEndpoint) -> String {
        "\(endpoint.host.lowercased()):\(endpoint.port)"
    }

    /// The ``authority(of:)`` under which the old browser will ask for the `https://` address that
    /// `response` redirects to. The default port is the default port again after the change to `http://`.
    public static func secureRedirectAuthority(of response: HTTPResponse) -> String? {
        guard [301, 302, 303, 307, 308].contains(response.statusCode),
              let location = response.headerValue(named: "Location"),
              let target = HTTPTargetEndpoint.parse(absoluteURL: location), target.scheme == "https" else { return nil }
        return "\(target.host.lowercased()):\(target.port == 443 ? 80 : target.port)"
    }

    /// The `https://` address behind an `http://` one of a server that is known to use HTTPS.
    public static func secureEquivalent(of endpoint: HTTPTargetEndpoint) -> HTTPTargetEndpoint {
        endpoint.withScheme("https", port: endpoint.port == 80 ? 443 : endpoint.port)
    }

    /// `request` in a form that may go unencrypted to a server that is known to use HTTPS: without
    /// cookies, passwords and the address of the page before it. `nil` for a form or an address with
    /// a query, which can hold what the user typed on an `https://` page.
    public static func withoutPrivateData(_ request: HTTPRequest) -> HTTPRequest? {
        guard request.method == "GET" || request.method == "HEAD",
              request.body.isEmpty, !request.target.contains("?") else { return nil }
        let privateNames: Set = ["cookie", "authorization", "referer"]
        return HTTPRequest(
            method: request.method, target: request.target, version: request.version,
            headers: request.headers.filter { !privateNames.contains($0.name.lowercased()) }
        )
    }

    /// Undoes compression and makes a response usable for a browser that has no TLS: links and
    /// redirects lead to `http://`, and cookies are not marked `Secure` (RFC 6265 §4.1.2.5).
    public static func clientResponse(
        _ response: HTTPResponse, mode: RetroTransformMode, method: String = "GET"
    ) throws -> HTTPResponse {
        let isHead = method == "HEAD"
        var response = response.withRedirectForOldBrowsers(isRepeatable: isHead || method == "GET")
        let passesOn = response.headerValue(named: "Content-Encoding").map(HTTPDecompressor.passesOn) ?? false
        if !isHead, !passesOn, !response.body.isEmpty {
            response.body = try HTTPDecompressor.decompress(
                response.body, contentEncoding: response.headerValue(named: "Content-Encoding"),
                maxOutputBytes: maxBodyBytes
            )
        }
        if !passesOn { response.removeHeader("Content-Encoding") }
        response.headers = response.headers.map { name, value in
            switch name.lowercased() {
            case "location":
                return (name, value.lowercased().hasPrefix("https://") ? "http://" + value.dropFirst(8) : value)
            case "set-cookie":
                let kept = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter {
                    let attribute = $0.lowercased()
                    return attribute != "secure" && !attribute.hasPrefix("samesite=")
                }
                return (name, kept.joined(separator: "; "))
            default:
                return (name, value)
            }
        }
        let contentType = response.headerValue(named: "Content-Type")?.lowercased() ?? ""
        if contentType.hasPrefix("text/html") || contentType.hasPrefix("application/xhtml+xml") {
            response.body = RetroPageSimplifier.simplify(
                response.body, stripModernMarkup: mode == .retro,
                isXHTML: contentType.hasPrefix("application/xhtml+xml")
            )
        }
        return response
    }

    /// Makes text safe to put into a page.
    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
