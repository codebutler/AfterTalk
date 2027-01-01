// BrowserProxyTests.swift
// RetroProxyTests
//
// The parts of the web demo's Retro Proxy that need no browser.

import Foundation
import TestSupport
import Testing
@testable import RetroProxy

@Suite("Web demo page clean-up")
struct RetroPageSimplifierTests {
    private let doctype = "<!DOCTYPE HTML PUBLIC \"-//W3C//DTD HTML 4.01 Transitional//EN\">\r\n"

    private func clean(_ html: String) -> String {
        String(decoding: RetroPageSimplifier.simplify(Data(html.utf8), stripModernMarkup: true), as: UTF8.self)
            .replacingOccurrences(of: doctype, with: "")
    }

    @Test("A script that contains < does not swallow the rest of the page")
    func scriptWithLessThan() {
        #expect(clean("Before<script>for (i=0;i<n;i++) {}</script><p>After</p>") == "Before<p>After</p>")
        #expect(clean("a<script>x = '</scripty>' + 1</SCRIPT >b") == "ab")
        #expect(clean("a<style>p > b { }</style>b<noscript><img src=x></noscript>c") == "abc")
    }

    @Test("Elements that are nested in themselves are removed as a whole")
    func nestedElements() {
        #expect(clean("a<svg><svg><path/></svg><style>x</svg></style></svg>b<svg/>c") == "abc")
        #expect(clean("a<svg><p>kept, since it never ends</p>") == "a<p>kept, since it never ends</p>")
    }

    @Test("A self-closing script ends at once in XHTML, and only there")
    func selfClosingScript() {
        let page = Data(#"<script src="one.js" /><p>Install notes</p><script>init()</script>"#.utf8)
        func clean(isXHTML: Bool) -> String {
            String(decoding: RetroPageSimplifier.simplify(page, stripModernMarkup: true, isXHTML: isXHTML), as: UTF8.self)
        }
        #expect(clean(isXHTML: true) == doctype + "<p>Install notes</p>")
        #expect(clean(isXHTML: false) == doctype)
    }

    @Test("Comments, declarations and old doctypes are removed, plain text is kept")
    func commentsAndText() {
        #expect(clean("<!doctype html><?xml version='1.0'?>a<!-- <b>x</b> > -->b<!-->c<!--->d") == "abcd")
        #expect(clean("1 < 2 && 3 > 2 <3") == "1 < 2 && 3 > 2 <3")
        #expect(clean("a<!-- never ends <b>") == "a")
    }

    @Test("A > inside a quoted attribute does not end the tag")
    func quotedAttributes() {
        #expect(clean(#"<a title="a > <script>" href='x'>link</a>"#) == #"<a title="a > <script>" href='x'>link</a>"#)
        #expect(clean(#"<script src="a>b.js"></script>c"#) == "c")
        #expect(clean(#"<a href="x>rest of the page"#) == #"<a href="x>rest of the page"#)
    }

    @Test("Links lead to http in every mode")
    func links() {
        let page = Data("<a href=\"HTTPS://a.example/\">https</a>".utf8)
        let result = RetroPageSimplifier.simplify(page, stripModernMarkup: false)
        #expect(String(decoding: result, as: UTF8.self) == "<a href=\"http://a.example/\">https</a>")
    }

    @Test("Text in other character sets is not changed")
    func characterSets() {
        // "é" in ISO-8859-1, "日本" in Shift_JIS, and in ISO-2022-JP a character with the byte of "<".
        let text: [UInt8] = [0xE9, 0x93, 0xFA, 0x96, 0x7B, 0x1B, 0x24, 0x42, 0x3C, 0x21, 0x1B, 0x28, 0x42]
        let page = Data(Array("<p>".utf8) + text + Array("</p>".utf8))
        #expect(RetroPageSimplifier.simplify(page, stripModernMarkup: true) == Data(doctype.utf8) + page)
        let utf16 = Data([0xFF, 0xFE, 0x3C, 0x00])
        #expect(RetroPageSimplifier.simplify(utf16, stripModernMarkup: true) == utf16)
    }

    // About 2 s alone. The limit counts waiting time too, and these threads have a low priority: on a busy Mac with
    // three cores one minute was too short. Quadratic time would take far longer than this.
    @Test("Pages made of unfinished tags take linear time", .timeLimit(.minutes(5)))
    func hostilePages() async {
        await onOwnThreads {
            for part in ["<svg>", "<script/>", "<!--", "<a x=\"", "<a x='\">", "<", "</script", "<template><script>"] {
                _ = clean(String(repeating: part, count: 200_000))
            }
        }
    }
}

@Suite("Web demo proxy rules")
struct BrowserProxyExchangeTests {
    private func endpoint(_ url: String) throws -> HTTPTargetEndpoint {
        try #require(HTTPTargetEndpoint.parse(absoluteURL: url))
    }

    @Test("Addresses that cannot be requested are refused")
    func invalidAddresses() throws {
        #expect(BrowserProxyExchange.isValid(try endpoint("http://example.com:99999/")) == false)
        #expect(BrowserProxyExchange.isValid(try endpoint("http://example.com:0/")) == false)
        #expect(BrowserProxyExchange.isValid(try endpoint("http://example.com/a\rX: y")) == false)
        #expect(BrowserProxyExchange.isValid(try endpoint("http://example.com:65535/a%20b?c")))
        #expect(BrowserProxyExchange.isValid(try endpoint("http://[2001:db8::1]:80/")))
    }

    @Test("Only a redirect to the same address with https is followed for the browser")
    func secureRedirect() throws {
        let page = try endpoint("http://example.com/a?b")
        func target(_ location: String, status: Int = 301) -> String? {
            let response = HTTPResponse(statusCode: status, headers: [("location", location)])
            return BrowserProxyExchange.secureAddress(redirectedToBy: response, from: page)?.absoluteURLString
        }
        #expect(target("https://Example.com/a?b") == "https://Example.com/a?b")
        #expect(target("https://www.example.com/a?b") == nil)
        #expect(target("https://example.com/other") == nil)
        #expect(target("https://example.com:8443/a?b") == nil)
        #expect(target("http://example.com/a?b") == nil)
        #expect(target("https://example.com/a?b", status: 200) == nil)
    }

    @Test("A response is unpacked and made usable without TLS")
    func clientResponse() throws {
        let response = HTTPResponse(statusCode: 302, headers: [
            ("Location", "https://example.com/x"),
            ("Set-Cookie", "a=b; Secure; Path=/; SameSite=None"),
            ("Content-Type", "text/html; charset=shift_jis"),
        ], body: Data("<script>a<b</script><a href=\"https://b/\">".utf8))
        let result = try BrowserProxyExchange.clientResponse(response, mode: .retro)
        #expect(result.headerValue(named: "Location") == "http://example.com/x")
        #expect(result.headerValue(named: "Set-Cookie") == "a=b; Path=/")
        #expect(result.headerValue(named: "Content-Type") == "text/html; charset=shift_jis")
        #expect(String(decoding: result.body, as: UTF8.self).hasSuffix("EN\">\r\n<a href=\"http://b/\">"))

        let compressed = HTTPResponse(statusCode: 200, headers: [
            ("Content-Type", "text/html"), ("Content-Encoding", "gzip"),
        ], body: try #require(Data(base64Encoded: "H4sIAAAAAAAC/7MpsMsoKSkottLXT9RLrUjMLchJ1bfRL7ADADthJWkZAAAA")))
        let unpacked = try BrowserProxyExchange.clientResponse(compressed, mode: .passthrough)
        #expect(unpacked.headerValue(named: "Content-Encoding") == nil)
        #expect(String(decoding: unpacked.body, as: UTF8.self) == "<p>http://a.example/</p>")
    }

    @Test("A server that redirects to HTTPS is recognized when the old browser asks for it again")
    func secureAuthorities() throws {
        func parse(_ url: String) throws -> HTTPTargetEndpoint { try #require(HTTPTargetEndpoint.parse(absoluteURL: url)) }
        let redirect = HTTPResponse(statusCode: 302, headers: [("Location", "https://Login.example/a")], body: Data())
        #expect(BrowserProxyExchange.secureRedirectAuthority(of: redirect)
            == BrowserProxyExchange.authority(of: try parse("http://login.example/b")))
        let otherPort = HTTPResponse(statusCode: 302, headers: [("Location", "https://a.example:8443/")], body: Data())
        #expect(BrowserProxyExchange.secureRedirectAuthority(of: otherPort) == "a.example:8443")
        let plain = HTTPResponse(statusCode: 302, headers: [("Location", "http://a.example/")], body: Data())
        #expect(BrowserProxyExchange.secureRedirectAuthority(of: plain) == nil)
        #expect(BrowserProxyExchange.secureEquivalent(of: try parse("http://a.example/x")).absoluteURLString == "https://a.example/x")
        #expect(BrowserProxyExchange.secureEquivalent(of: try parse("http://a.example:8443/x")).absoluteURLString
            == "https://a.example:8443/x")
    }

    @Test("A page of an HTTPS server is asked for unencrypted only without private data")
    func withoutPrivateData() throws {
        let page = HTTPRequest(method: "GET", target: "http://a.example/x", headers: [
            ("Host", "a.example"), ("COOKIE", "a=b"), ("Authorization", "Basic eA=="), ("Referer", "http://a.example/?token=1"),
        ])
        #expect(BrowserProxyExchange.withoutPrivateData(page)
            == HTTPRequest(method: "GET", target: "http://a.example/x", headers: [("Host", "a.example")]))
        #expect(BrowserProxyExchange.withoutPrivateData(HTTPRequest(method: "GET", target: "http://a.example/?q=1")) == nil)
        #expect(BrowserProxyExchange.withoutPrivateData(
            HTTPRequest(method: "POST", target: "http://a.example/x", body: Data("pw=1".utf8))
        ) == nil)
    }
}
