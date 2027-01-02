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
        #expect(result.contains("/wiki/A%E2%80%93B?q=%E9#n&#233;\""), "\(result)")
        #expect(result.contains("title=\"it's\""))
        #expect(result.contains(">A-B &copy;</a>"))
        #expect(result.contains("/caf%C3%A9.gif"))
        #expect(result.contains("alt=\"&quot;x&quot;\""))
        #expect(result.contains("value=\"a&#8212;b\""))
        #expect(result.contains(">c&#8212;d</textarea>"))
        #expect(result.contains("value=\"e&#8212;f\"") && result.contains("e--f"))
    }
}

@Suite("Odd pages and answers of old sites")
struct OddOldSitesTests {
    private func retro(_ page: String) -> String { HTMLRewriter.simplifyHTMLForRetroBrowser(page) }

    @Test("Retro mode keeps a page that only forwards")
    func metaRefresh() {
        func page(_ content: String, body: String = "<body></body>") -> String {
            "<html><head><title>Moved</title><meta http-equiv=\"REFRESH\" content=\"\(content)\"></head>\(body)</html>"
        }
        #expect(retro(page("0; URL=https://new.example/a?b=1&amp;c=é"))
            .contains("<meta http-equiv=\"Refresh\" content=\"0;url=http://new.example/a?b=1&amp;c=%E9\">"))
        #expect(retro(page("5; url=/new.html", body: "<frameset><frame src=a.html></frameset>")).contains("5;url=/new.html"))
        #expect(retro(page("30")).contains("content=\"30\""))
        #expect(!retro(page("0; url=javascript:alert(1)")).lowercased().contains("refresh"))
    }

    @Test("Another site learns only from which site a request comes", arguments: [
        ("http://a.example/x?q=1", "http://b.example/", "http://a.example/"),
        ("http://a.example:8080/x", "http://a.example/", "http://a.example:8080/"),
        ("http://a.example/x?q=1", "http://A.example/y", "http://a.example/x?q=1"),
        ("http://a.example/x?q=1", "https://a.example/y", "http://a.example/x?q=1"),
    ])
    func referer(page: String, address: String, expected: String) throws {
        let request = HTTPRequest(method: "GET", target: address, headers: [("Referer", page)])
        let endpoint = try #require(HTTPTargetEndpoint.parse(absoluteURL: address))
        #expect(String(decoding: request.serializeUpstreamRequest(endpoint: endpoint), as: UTF8.self).contains("Referer: \(expected)\r\n"))
        #expect(!String(decoding: request.serializeUpstreamRequest(endpoint: endpoint, stripCredentials: true), as: UTF8.self).contains("Referer"))
    }

    @Test("The Refresh header is rewritten like the tag")
    func refreshHeader() {
        var authorities: [HTTPSAuthorityKey] = []
        let headers = HTMLRewriter.rewriteResponseHeaders(
            [("Refresh", "0; url=https://a.example/x")], mode: .passthrough, onDowngradedAuthority: { authorities.append($0) }
        )
        #expect(headers.first?.value == "0;url=http://a.example/x")
        #expect(authorities == [HTTPSAuthorityKey(host: "a.example", port: 80)])
    }

    @Test("The proxy remembers where forms go with https://, apart from links", arguments: [
        (#"<a href="https://a.example/x">x</a>"#, nil),
        (#"<form action="https://a.example/login?next=1"><input name=q></form>"#, "/login"),
        (#"<form action="/y"><input type=submit formaction="https://a.example/z"></form>"#, "/z"),
        (#"<form action="https://a.example/a/../b"><input name=q></form>"#, ""),
        (#"<form action="https://a.example/~joe/in"><input name=q></form>"#, "/~joe/in"),
        (#"<form action="https://a.example/%7ejoe/in"><input name=q></form>"#, "/~joe/in"),
        (#"<form action="https://a.example/{x}"><input name=q></form>"#, ""),
        (#"<form action="https://a.example/"# + String(repeating: "x", count: 300) + #""><input name=q></form>"#, ""),
        (#"<base href="https://a.example/dir/"><form action="y"><input name=q></form>"#, ""),
    ] as [(String, String?)])
    func httpsForms(body: String, path: String?) throws {
        for mode in [RetroTransformMode.passthrough, .retro] {
            var found: [HTTPSAuthorityKey] = []
            _ = try RetroHTTPProxyServer.transformResponse(
                HTTPResponse(
                    statusCode: 200, headers: [("Content-Type", "text/html")], body: Data("<html><body>\(body)</body></html>".utf8)
                ),
                originalEndpoint: #require(HTTPTargetEndpoint.parse(absoluteURL: "http://a.example/")),
                clientHTTPVersion: "HTTP/1.0", isHeadRequest: false,
                configuration: RetroHTTPProxyConfiguration(transformMode: mode), onDowngradedAuthority: { found.append($0) }
            )
            #expect(found.contains(HTTPSAuthorityKey(host: "a.example", port: 80, formPath: path)), "\(mode)")
            if path == nil { #expect(found.allSatisfy { $0.formPath == nil }) }
        }
    }

    @Test("A long comment before the page changes nothing")
    func longComment() {
        let comment = "<!-- " + String(repeating: "licence ", count: 1000) + "-->\n"
        let frames = comment + "<HTML><frameset cols=\"20%,80%\"><frame src=\"https://a.example/b.html\"></frameset></HTML>"
        #expect(retro(frames).contains("http://a.example/b.html"))
        #expect(HTMLRewriter.rewriteHTMLForTLSDowngrade(frames).contains("http://a.example/b.html"))
        let body = comment + "<BODY bgcolor=\"#000000\"><p>x</p></BODY>"
        #expect(HTMLRewriter.rewriteHTMLForTLSDowngrade(body).contains("bgcolor=\"#000000\""))
    }

    @Test("Header bytes that are not UTF-8 pass unchanged, and so do those that are", arguments: [
        [0x63, 0xE9], [0x93, 0xFA, 0x96, 0x7B], [0xC3, 0xA9], [0xEF, 0x9F, 0xA9], [0xE6, 0x97], [0xFF, 0x41, 0xC3],
    ] as [[UInt8]])
    func headerBytes(bytes: [UInt8]) throws {
        #expect(HTTPHeaderText.bytes(of: HTTPHeaderText.text(of: bytes)) == bytes)
        var reader = HTTPRequestReader()
        let request = try #require(try reader.feed(
            Data("GET http://a.example/".utf8) + Data(bytes) + Data(".html HTTP/1.0\r\nCookie: n=".utf8) + Data(bytes)
                + Data("\r\n\r\n".utf8)
        ))
        let sent = request.serializeUpstreamRequest(endpoint: try request.resolvedEndpoint())
        #expect(sent.range(of: Data("GET /".utf8) + Data(bytes) + Data(".html ".utf8)) != nil)
        #expect(sent.range(of: Data("Cookie: n=".utf8) + Data(bytes) + Data("\r\n".utf8)) != nil)
        let answer = try #require(try HTTPWireParser.parseResponse(
            from: Data("HTTP/1.0 302 Found\r\nLocation: /".utf8) + Data(bytes) + Data("\r\nContent-Length: 0\r\n\r\n".utf8),
            eofReached: true
        ))
        #expect(answer.serializeForClassicClient().range(of: Data("Location: /".utf8) + Data(bytes) + Data("\r\n".utf8)) != nil)
    }

    @Test("Odd header lines and status numbers don't hide a page")
    func oddHeaders() throws {
        let odd = try #require(try HTTPWireParser.parseResponse(
            from: Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nbogus line\r\n more of it\r\n: x\r\nX-A: b\r\n\r\nhi".utf8),
            eofReached: true
        ))
        #expect(odd.body == Data("hi".utf8))
        #expect(odd.headers.map(\.name) == ["Content-Type", "X-A"])
        #expect(odd.headerValue(named: "Content-Type") == "text/html")
        let refused = try HTTPWireParser.parseResponse(from: Data("HTTP/1.1 999 Denied\r\n\r\nhi".utf8), eofReached: true)
        #expect(refused?.statusCode == 999)
        // In a request such a line is an error.
        #expect(throws: HTTPParseError.self) {
            try HTTPWireParser.parseRequest(from: Data("GET / HTTP/1.0\r\nbogus line\r\n\r\n".utf8))
        }
    }

    @Test("Impossible Wayback dates are refused", arguments: ["19991331", "abc", "1980", "١٩٩٩"])
    func waybackDate(date: String) async throws {
        #expect(throws: RetroProxyConfigError.self) {
            try RetroHTTPProxyConfiguration.build(transformMode: .wayback, waybackDate: date)
        }
        let proxy = RetroHTTPProxyServer()
        var changed = RetroHTTPProxyConfiguration()
        changed.transformMode = .wayback
        changed.waybackDate = date
        await #expect(throws: RetroProxyServerError.self) { try await proxy.updateConfiguration(changed) }
        #expect(await proxy.configuration.transformMode == .passthrough)
    }

    @Test("SVG colors", arguments: [
        ("rgb(100%, 50%, 0%)", [255, 128, 0, 255]), ("rgb(100% 0% 0% / 50%)", [255, 0, 0, 128]),
        ("rgba(1, 2, 3, 1)", [1, 2, 3, 255]), ("rebeccapurple", [0x66, 0x33, 0x99, 255]),
        ("DarkSlateGray", [0x2F, 0x4F, 0x4F, 255]), ("lightgoldenrodyellow", [0xFA, 0xFA, 0xD2, 255]),
    ] as [(String, [Int])])
    func svgColors(color: String, expected: [Int]) throws {
        let svg = "<svg width=\"8\" height=\"8\"><rect width=\"8\" height=\"8\" fill=\"\(color)\"/></svg>"
        let scene = try #require(SVGRasterizer.parseSVGDocument(data: Data(svg.utf8), maxWidth: 640))
        let pixel = SVGRasterizer.rasterizeSoftwareRGBA(scene: scene)[(4 * 8 + 4) * 4..<(4 * 8 + 5) * 4].map(Int.init)
        for (got, wanted) in zip(pixel, expected) { #expect(abs(got - wanted) <= 1, "\(pixel)") }
    }

    @Test("What is in a hidden SVG group stays hidden, unless it says otherwise")
    func svgVisibility() throws {
        func count(_ content: String) throws -> Int {
            let svg = "<svg width=\"8\" height=\"8\">\(content)</svg>"
            return try #require(SVGRasterizer.parseSVGDocument(data: Data(svg.utf8), maxWidth: 640)).shapes.count
        }
        let rect = "<rect width=\"8\" height=\"8\"/>"
        #expect(try count("<g visibility=\"hidden\">\(rect)<g>\(rect)</g></g>") == 0)
        #expect(try count("<g style=\"visibility: hidden\"><rect width=\"8\" height=\"8\" visibility=\"visible\"/></g>\(rect)") == 2)
    }

    @Test("An address may have a colon without a port")
    func emptyPort() throws {
        for address in ["http://host.example:/a", "http://[::1]:/a"] {
            let endpoint = try #require(HTTPTargetEndpoint.parse(absoluteURL: address))
            #expect(endpoint.port == 80)
            #expect(endpoint.pathAndQuery == "/a")
            #expect(endpoint.host.hasSuffix(":") == false)
        }
    }

    @Test("Encodings that are none don't count, and ones that the proxy can't undo are refused")
    func contentEncodings() throws {
        for name in ["none", "utf-8", "identity", ""] {
            #expect(HTTPDecompressor.encodings(in: name).isEmpty)
        }
        #expect(HTTPDecompressor.encodings(in: "none, GZIP") == ["gzip"])
        #expect(HTTPDecompressor.passesOn("x-compress") && !HTTPDecompressor.passesOn("br"))
    }

    @Test("SVG sizes in percent refer to the picture, and symbols are not drawn")
    func svgPercent() throws {
        func scene(_ content: String) throws -> SVGRasterizer.ParsedScene {
            let svg = "<svg viewBox=\"0 0 40 30\" width=\"40\" height=\"30\">\(content)</svg>"
            return try #require(SVGRasterizer.parseSVGDocument(data: Data(svg.utf8), maxWidth: 640))
        }
        let filled = try scene("<rect width=\"100%\" height=\"50%\" fill=\"#ff0000\"/>")
        let pixels = SVGRasterizer.rasterizeSoftwareRGBA(scene: filled)
        // Opaque in the upper half, up to the right edge, and empty below
        #expect(pixels[(14 * 40 + 39) * 4 + 3] == 255)
        #expect(pixels[(16 * 40 + 39) * 4 + 3] == 0)
        #expect(try scene("<circle cx=\"50%\" cy=\"50%\" r=\"10%\"/>").shapes.count == 1)
        #expect(try scene("<symbol id=\"a\"><path d=\"M0 0h24v24H0z\"/></symbol>").shapes.isEmpty)
    }
}
