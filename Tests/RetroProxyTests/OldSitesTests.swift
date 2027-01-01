// OldSitesTests.swift
// RetroProxyTests
//
// Regression tests for what old web sites are made of: character sets, framesets, and markup that
// has to be replaced.

import Foundation
import Testing
@testable import RetroProxy

@Suite("Character sets of web pages")
struct HTMLTextDecoderTests {
    @Test("The declared character set is used", arguments: [
        ("Shift_JIS", [0x93, 0xFA, 0x96, 0x7B], "日本"),
        ("x-sjis", [0xB1, 0x83, 0x5C], "ｱソ"),
        ("EUC-JP", [0xC6, 0xFC, 0xCB, 0xDC, 0x8E, 0xB1], "日本ｱ"),
        ("iso-2022-jp", [0x1B, 0x24, 0x42, 0x46, 0x7C, 0x4B, 0x5C, 0x1B, 0x28, 0x42, 0x41], "日本A"),
        ("iso-2022-jp", [0x1B, 0x28, 0x4A, 0x5C, 0x35, 0x7E, 0x1B, 0x28, 0x42, 0x5C, 0x7E], "\u{FFE5}5\u{FFE3}\\~"),
        ("Big5", [0xA4, 0xA4, 0xA4, 0xE5], "中文"),
        ("gb2312", [0xD6, 0xD0, 0xCE, 0xC4], "中文"),
        ("euc-kr", [0xC7, 0xD1, 0xB1, 0xDB], "한글"),
        ("windows-1251", [0xC4, 0xE0], "Да"),
        ("KOI8-R", [0xE4, 0xC1], "Да"),
        ("ISO-8859-2", [0xB9, 0xE8], "šč"),
        ("windows-1250", [0x9A, 0xE8], "šč"),
        ("ISO-8859-1", [0x93, 0xE9, 0x94], "“é”"),
        ("macintosh", [0xD2, 0x8E, 0xD3], "“é”"),
        ("ISO-8859-7", [0xE1, 0xE2], "αβ"),
        ("utf-16be", [0x65, 0xE5], "日"),
    ] as [(String, [UInt8], String)])
    func declared(name: String, bytes: [UInt8], text: String) {
        #expect(HTMLTextDecoder.decode(Data(bytes), contentType: "text/html; charset=\(name)") == text)
        #expect(HTMLTextDecoder.decode(Data(bytes), contentType: "text/html; Charset = \"\(name)\"") == text)
        guard !name.hasPrefix("utf-16") else { return }
        let page = Data("<html><!-- <meta charset=utf-8> --><head><title>a</title><META content='text/html;charset=\(name)' HTTP-EQUIV=Content-Type><p>".utf8)
        #expect(HTMLTextDecoder.decode(page + Data(bytes), contentType: "text/html").hasSuffix("<p>" + text))
    }

    @Test("A bad byte spoils only itself", arguments: [
        ("utf-8", Array("café ".utf8) + [0xFF] + Array(" é<b>".utf8), "café \u{FFFD} é<b>"),
        ("shift_jis", [0x93, 0xFA, 0xFF, 0x96, 0x7B, 0x81, 0x3C, 0x62], "日\u{FFFD}本\u{FFFD}<b"),
        ("euc-jp", [0xC6, 0xFC, 0xFF, 0xCB, 0xDC, 0xC6, 0x3C], "日\u{FFFD}本\u{FFFD}<"),
        ("iso-8859-7", [0xE1, 0xFF, 0xE2], "α\u{FFFD}β"),
    ] as [(String, [UInt8], String)])
    func badBytes(name: String, bytes: [UInt8], text: String) {
        #expect(HTMLTextDecoder.decode(Data(bytes), contentType: "text/html; charset=\(name)") == text)
    }

    @Test("Without a usable declaration it is UTF-8 or windows-1252", arguments: [
        (Array("caf\u{E9}".utf8), "café"),
        ([0x63, 0x61, 0x66, 0xE9, 0x96], "café–"),
        ([0xEF, 0xBB, 0xBF, 0x41], "A"),
        ([0xFF, 0xFE, 0x41, 0x00], "A"),
        ([], ""),
    ] as [([UInt8], String)])
    func undeclared(bytes: [UInt8], text: String) {
        #expect(HTMLTextDecoder.decode(Data(bytes), contentType: "text/html") == text)
        #expect(HTMLTextDecoder.decode(Data(bytes), contentType: "text/html; charset=x-unknown") == text)
    }

    @Test("A declaration cut off anywhere does no harm")
    func truncatedDeclaration() {
        let page = Array("<!-- a --><?xml?></p><meta charset = 'windows-1251' x><meta http-equiv=content-type content=\"a; charset='koi8-r'\">".utf8)
        for length in 0...page.count { _ = HTMLTextDecoder.metaCharset(in: Array(page.prefix(length))) }
        #expect(HTMLTextDecoder.metaCharset(in: page) == "windows-1251")
        #expect(HTMLTextDecoder.metaCharset(in: Array("<metadata charset=x><a title='<meta charset=y>'><meta content='charset=z'>".utf8)) == nil)
    }

    @Test("A stylesheet names its own character set")
    func stylesheet() {
        let css = Data("@charset \"windows-1251\"; a:before{content:'".utf8) + Data([0xC4]) + Data("'}".utf8)
        #expect(HTMLTextDecoder.decode(css, contentType: "text/css").contains("Д"))
    }

    @Test("Every mode shows the right letters", arguments: RetroTransformMode.allCases)
    func throughTheProxy(mode: RetroTransformMode) throws {
        let page = Data("<html><head><meta http-equiv=Content-Type content='text/html; charset=windows-1251'></head><body><p>".utf8) + Data([0xC4]) + Data("</p></body></html>".utf8)
        var configuration = RetroHTTPProxyConfiguration()
        configuration.transformMode = mode
        let response = try RetroHTTPProxyServer.transformResponse(
            HTTPResponse(statusCode: 200, headers: [("Content-Type", "text/html")], body: page),
            originalEndpoint: try #require(HTTPTargetEndpoint.parse(absoluteURL: "http://site.example/")),
            clientHTTPVersion: "HTTP/1.0", isHeadRequest: false, configuration: configuration
        )
        let text = String(decoding: response.body, as: UTF8.self)
        #expect(text.contains(mode == .retro ? "&#1044;" : "Д"))
        #expect(!text.contains("windows-1251"))
    }
}

@Suite("Old markup in Retro mode")
struct RetroMarkupTests {
    @Test("A frameset stays a frameset")
    func frameset() {
        let page = """
        <html><head><title>T</title><script>x()</script></head><frameset cols="20%,80%" onload="x()">
        <frame src="nav.html" name=nav><frameset rows="*,50"><frame src="https://site.example/main.html"><frame src="javascript:x()"></frameset>
        <noframes><body>No frames \u{2014} <a href="https://site.example/main.html" onclick="x()">caf\u{E9}</a></body></noframes></frameset></html>
        """
        let result = HTMLRewriter.simplifyHTMLForRetroBrowser(page, pageURL: "http://site.example/")
        #expect(result.contains("<frameset cols=\"20%,80%\">"))
        #expect(result.contains("<frame src=\"nav.html\" name=\"nav\" />"), "\(result)")
        #expect(result.contains("<frame src=\"http://site.example/main.html\" />"))
        #expect(result.contains("<noframes><body>No frames -- \n<a href=\"http://site.example/main.html\">caf&#233;</a></body></noframes>"))
        #expect(!result.contains("x()"))
        #expect(!result.contains("<body bgcolor"))
        #expect(result.contains("<title>T</title>"))
    }

    @Test("The content of captions and summaries is cleaned like the rest", arguments: ["figcaption", "summary"])
    func wrappedContent(tag: String) {
        let page = "<html><body><\(tag)><span onclick=\"a()\" style=\"color:red\">cap</span> <a href=\"javascript:foo()\">go</a><section>s</section></\(tag)></body></html>"
        let result = HTMLRewriter.simplifyHTMLForRetroBrowser(page)
        let wrapper = tag == "summary" ? "b" : "i"
        #expect(result.contains("<p><\(wrapper)><span>cap</span> <a href=\"#\">go</a><div>s</div></\(wrapper)></p>"))
    }

    @Test("Addresses and form values keep their meaning, and only visible text is simplified")
    func charactersInAttributes() {
        let page = """
        <html><body><a href="/wiki/A\u{2013}B?q=\u{E9}#n\u{E9}" title="it\u{2019}s">A\u{2013}B \u{A9}</a>
        <img src="/caf\u{E9}.gif" alt="\u{201C}x\u{201D}">
        <form><input type="hidden" name="t" value="a\u{2014}b"><textarea name="u">c\u{2014}d</textarea>
        <select name="s"><option>e\u{2014}f</option></select></form></body></html>
        """
        let result = HTMLRewriter.simplifyHTMLForRetroBrowser(page, pageURL: "http://site.example/")
        #expect(result.contains("/wiki/A%E2%80%93B?q=%C3%A9#n&#233;\""), "\(result)")
        #expect(result.contains("title=\"it's\""))
        #expect(result.contains(">A-B &copy;</a>"))
        #expect(result.contains("/caf%C3%A9.gif"))
        #expect(result.contains("alt=\"&quot;x&quot;\""))
        #expect(result.contains("value=\"a&#8212;b\""))
        #expect(result.contains(">c&#8212;d</textarea>"))
        #expect(result.contains("value=\"e&#8212;f\"") && result.contains("e--f"))
    }
}
