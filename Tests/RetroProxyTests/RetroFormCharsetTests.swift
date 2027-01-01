// RetroFormCharsetTests.swift
// RetroProxyTests
//
// Forms on pages that the proxy turned into Latin-1 reach the site in the site's character set.

import Foundation
import Testing
@testable import RetroProxy

@Suite("Forms in Retro mode")
struct RetroFormCharsetTests {
    private func page(_ form: String, charset: String) -> String {
        HTMLRewriter.simplifyHTMLForRetroBrowser("<body>\(form)</body>", formCharset: charset)
    }

    private func search(_ query: String) -> String {
        RetroFormCharset.restoreForm(in: HTTPRequest(method: "GET", target: "http://site.example/s?\(query)")).target
    }

    @Test("In the modes that send UTF-8, forms reach the site in its character set", arguments: [
        ("shift_jis", "%93%FA"), ("iso-8859-1", "%26%2326085%3B"), ("euc-jp", "%C6%FC"),
    ])
    func formsFromUTF8(charset: String, expected: String) {
        let page = HTMLRewriter.rewriteHTMLForTLSDowngrade(
            "<html><body><form action=/s><input name=q></form></body></html>",
            normalizeCharsetToUTF8: true, formCharset: charset
        )
        #expect(page.contains("value=\"\(charset) from-utf8\""))
        #expect(search("aftertalk-charset=\(charset)+from-utf8&q=%E6%97%A5") == "http://site.example/s?q=\(expected)")
        // What the user typed, and what a browser without UTF-8 sent
        #expect(search("aftertalk-charset=\(charset)+from-utf8&q=%26%23233%3B") == "http://site.example/s?q=%26%23233%3B")
        #expect(search("aftertalk-charset=\(charset)+from-utf8&q=%E9") == "http://site.example/s?q=%E9")
    }

    @Test("The query of a page's base address is in the page's character set")
    func baseQuery() {
        let page = "<html><head><base href=\"http://site.example/s?q=日\"></head><body><a href=\"#a\">a</a></body></html>"
        let result = HTMLRewriter.simplifyHTMLForRetroBrowser(page, formCharset: "shift_jis")
        #expect(result.contains("<base href=\"http://site.example/s?q=%93%FA\">"), "\(result)")
    }

    @Test("A link's query goes to the site in the page's character set, its path in UTF-8", arguments: [
        ("/日?q=日本#日", "shift_jis", "/%E6%97%A5?q=%93%FA%96%7B#日"),
        ("http://site.example/é?q=Да&x=%20", "windows-1251", "http://site.example/%C3%A9?q=%C4%E0&x=%20"),
        ("?q=é€日", "iso-8859-1", "?q=%E9%80%26%2326085%3B"),
        ("?q=日", "utf-8", "?q=%E6%97%A5"), ("?q=日", "utf-16", "?q=%E6%97%A5"), ("?q=日", "unknown", "?q=%E6%97%A5"),
        ("mailto:a@b.example?subject=日", "shift_jis", "mailto:a@b.example?subject=%E6%97%A5"),
    ])
    func linkQuery(address: String, charset: String, expected: String) {
        #expect(HTMLRewriter.percentEncodeNonASCII(address, queryCharset: charset) == expected)
    }

    @Test("Links of a Shift_JIS page work in every mode")
    func linksOfPage() {
        let html = "<html><head><meta http-equiv=refresh content='9;url=/r?q=日'></head><body><a href='/日?q=日'>x</a>"
            + "<a href='mailto:a?subject=日'>m</a></body></html>"
        let retro = HTMLRewriter.simplifyHTMLForRetroBrowser(html, formCharset: "shift_jis")
        #expect(retro.contains("href=\"/%E6%97%A5?q=%93%FA\""))
        #expect(retro.contains("/r?q=%93%FA"))
        let utf8 = HTMLRewriter.rewriteHTMLForTLSDowngrade(html, normalizeCharsetToUTF8: true, formCharset: "shift_jis")
        #expect(utf8.contains("/日?q=%93%FA"))
        #expect(utf8.contains("/r?q=%93%FA"))
        #expect(utf8.contains("mailto:a?subject=日"))
        let unchanged = HTMLRewriter.rewriteHTMLForTLSDowngrade(html, normalizeCharsetToUTF8: true)
        #expect(unchanged.contains("/日?q=日"))
    }

    @Test("A UTF-8 page that stays UTF-8 is not marked")
    func unmarkedForm() {
        let page = "<html><body><form action=/s><input name=q></form></body></html>"
        #expect(!HTMLRewriter.rewriteHTMLForTLSDowngrade(page, normalizeCharsetToUTF8: true).contains("aftertalk"))
    }

    @Test("Only forms that the site does not expect in Latin-1 are marked")
    func marking() {
        let form = "<form action=/s><input name=q></form>"
        #expect(page(form, charset: "utf-8").contains("<input type=\"hidden\" name=\"aftertalk-charset\" value=\"utf-8\""))
        for charset in ["iso-8859-1", "windows-1252", "unknown"] {
            #expect(!page(form, charset: charset).contains("aftertalk-charset"))
        }
        // The browser would put its own character set into the site's hidden field, but not into a visible one.
        let named = page("<form><input name=a><input type=hidden name=_charset_></form>", charset: "gb2312")
        #expect(named.contains("<form><input name=\"a\" /><input type=\"hidden\" name=\"aftertalk-charset\" value=\"gbk _charset_\""))
        // The browser does not send a disabled field.
        for disabled in ["<fieldset disabled><input type=hidden name=_charset_></fieldset>", "<input type=hidden disabled name=_charset_>"] {
            let form = page("<form>\(disabled)</form>", charset: "utf-8")
            #expect(form.contains("<form><input type=\"hidden\" name=\"aftertalk-charset\" value=\"utf-8\"") && form.contains("\"_charset_\""))
        }
        #expect(!named.contains("name=\"_charset_\""))
        #expect(page("<form><input name=_charset_></form>", charset: "utf-8").contains("<input name=\"_charset_\""))
        let own = page("<form accept-charset='x-unknown, EUC-JP'><input name=q></form>", charset: "iso-8859-1")
        #expect(own.contains("value=\"euc-jp\""))
        #expect(!own.contains("accept-charset"))
        #expect(!page("<form accept-charset=iso-8859-1></form>", charset: "utf-8").contains("aftertalk-charset"))
        #expect(!page("<form action='mailto:a@b.example'></form>", charset: "utf-8").contains("aftertalk-charset"))
        #expect(!page("<form method=post enctype=text/plain></form>", charset: "utf-8").contains("aftertalk-charset"))
    }

    @Test("The character set of a page's forms", arguments: [
        ("text/html; charset=UTF-8", Array("a".utf8), "utf-8"),
        ("text/html; charset=utf-16le", [0x61, 0x00], "utf-8"),
        ("text/html", Array("<meta charset=KOI8-R>".utf8), "koi8-r"),
        ("text/html", Array("caf\u{E9}".utf8), "utf-8"),
        ("text/html", Array("cafe".utf8), "windows-1252"),
        ("text/html", [0xE9], "windows-1252"),
    ] as [(String, [UInt8], String)])
    func formCharset(type: String, page: [UInt8], name: String) {
        #expect(HTMLTextDecoder.decodeDocument(Data(page), contentType: type).formCharset == name)
    }

    @Test("A search arrives as the site expects it", arguments: [
        ("aftertalk-charset=utf-8&q=caf%E9+au+lait&x=%7E~1", "q=caf%C3%A9+au+lait&x=%7E~1"),
        ("q=%93a%94%80&aftertalk-charset=utf-8", "q=%E2%80%9Ca%E2%80%9D%E2%82%AC"),
        ("utf8=%26%2310003%3B&aftertalk-charset=utf-8&%E9=", "utf8=%E2%9C%93&%C3%A9="),
        // References that no browser makes up were typed by the user.
        ("aftertalk-charset=utf-8&q=%26%23233%3B%26amp%3B", "q=%26%23233%3B%26amp%3B"),
        ("aftertalk-charset=koi8-r&q=%26%231044%3B%26%231072%3B%E9", "q=%E4%C1%26%23233%3B"),
        ("aftertalk-charset=iso-8859-2&q=%E9%9A", "q=%E9%B9"),
        ("aftertalk-charset=macintosh&q=%E9", "q=%8E"),
        ("aftertalk-charset=shift_jis&q=%26%2326085%3B%26%2326412%3B", "q=%93%FA%96%7B"),
        ("aftertalk-charset=euc-jp&q=%26%2326085%3B%26%2326412%3B%26%2365393%3B", "q=%C6%FC%CB%DC%8E%B1"),
        ("aftertalk-charset=iso-2022-jp&q=%26%2326085%3BA%26%2326412%3B", "q=%1B%24BF%7C%1B%28BA%1B%24BK%5C%1B%28B"),
        ("aftertalk-charset=big5&q=%26%2320013%3B", "q=%A4%A4"),
        ("aftertalk-charset=gb2312&q=%26%2320013%3B", "q=%D6%D0"),
        // GBK has no character of four bytes, and a euro sign of its own.
        ("aftertalk-charset=gbk&q=%A0%80", "q=%26%23160%3B%80"),
        ("aftertalk-charset=gb18030&q=%A0%80", "q=%810%842%A2%E3"),
        ("aftertalk-charset=iso-2022-jp&q=%26%2365393%3B", "q=%1B%24B%25%22%1B%28B"),
        // The field that tells the site what the form is written in
        ("a=1&aftertalk-charset=utf-8+_charset_&q=%E9", "a=1&_charset_=utf-8&q=%C3%A9"),
        ("aftertalk-charset=utf-8&_charset_=windows-1252&&a=b=%E9&", "_charset_=windows-1252&&a=b%3D%C3%A9&"),
        ("aftertalk-charset=euc-kr&q=%26%2354620%3B", "q=%C7%D1"),
        ("q=caf%E9", "q=caf%E9"),
        ("aftertalk-charset=nonsense&q=caf%E9", "aftertalk-charset=nonsense&q=caf%E9"),
    ])
    func query(sent: String, expected: String) {
        #expect(search(sent) == "http://site.example/s?\(expected)")
    }

    @Test("Every Japanese character survives the way there and back", arguments: ["shift_jis", "euc-jp", "iso-2022-jp"])
    func japanese(name: String) throws {
        let charset = try #require(HTMLTextDecoder.Charset(name: name))
        // By way of EUC-JP, where the bytes are the row and cell. Rows 9 to 15 are empty in JIS X 0208, and
        // vendors put different characters there.
        for row in Array(UInt8(0xA1)...0xA8) + Array(0xB0...0xF4) {
            let cells = (UInt8(0xA1)...0xFE).map { [row, $0] }
            let texts = cells.map { HTMLTextDecoder.decode(Data($0), contentType: "text/html; charset=euc-jp") }
            let used = texts.indices.filter { !texts[$0].unicodeScalars.contains("\u{FFFD}") }
            let text = used.map { texts[$0] }.joined()
            let encoded = HTMLTextDecoder.encode(text, charset)
            #expect(HTMLTextDecoder.decode(encoded, charset) == text, "row \(row)")
            if name == "euc-jp" { #expect(encoded == used.flatMap { cells[$0] }, "row \(row)") }
        }
    }

    @Test("A posted form and its length are converted, and the address of the page before it")
    func post() {
        let body = "aftertalk-charset=utf-8&name=Ren%E9"
        let request = RetroFormCharset.restoreForm(in: HTTPRequest(
            method: "POST", target: "http://site.example/post?a=%E9",
            headers: [
                ("Content-Type", "application/x-www-form-urlencoded"), ("Content-Length", "\(body.utf8.count)"),
                ("Referer", "http://site.example/s?aftertalk-charset=utf-8&q=%E9#top"),
            ],
            body: Data(body.utf8)
        ))
        #expect(request.target == "http://site.example/post?a=%E9")
        #expect(String(decoding: request.body, as: UTF8.self) == "name=Ren%C3%A9")
        #expect(request.headerValue(named: "Content-Length") == "14")
        #expect(request.headerValue(named: "Referer") == "http://site.example/s?q=%C3%A9#top")
    }

    @Test("A form with a file is converted, but not the file")
    func multipart() {
        func part(_ header: String, _ content: [UInt8]) -> [UInt8] {
            Array("--XyZ\r\nContent-Disposition: form-data; name=\"".utf8) + Array(header.utf8) + Array("\"\r\n\r\n".utf8)
                + content + Array("\r\n".utf8)
        }
        let file: [UInt8] = [0xE9, 0x0D, 0x0A, 0x00, 0xFF] + Array("&#1044;".utf8)
        let end = Array("--XyZ--\r\n".utf8)
        let type = ("Content-Type", "multipart/form-data; boundary=XyZ")
        func send(_ body: [UInt8]) -> [UInt8] {
            [UInt8](RetroFormCharset.restoreForm(in: HTTPRequest(
                method: "POST", target: "http://site.example/", headers: [type], body: Data(body)
            )).body)
        }
        let rest = part("f\"; filename=\"a.bin", file)
        let marker = part("aftertalk-charset", Array("utf-8".utf8))
        #expect(send(marker + part("t", [0x52, 0xE9]) + rest + end) == part("t", [0x52, 0xC3, 0xA9]) + rest + end)
        #expect(send(rest + part("t", Array("&#10003;".utf8)) + marker + end) == rest + part("t", Array("✓".utf8)) + end)
        #expect(send(part("aftertalk-charset", Array("gbk _charset_".utf8)) + end) == part("_charset_", Array("gbk".utf8)) + end)
        // Files with the names of these fields
        let named = part("f\"; filename=\"_charset_", []) + part("f\"; filename=\"aftertalk-charset", Array("utf-8".utf8))
        #expect(send(named + marker + end) == named + end)
        #expect(send(part("t", [0xE9]) + rest + end) == part("t", [0xE9]) + rest + end)
        // Cut off anywhere, it must not crash.
        let whole = marker + part("t", [0xE9]) + rest + end
        for length in 0...whole.count { _ = send(Array(whole.prefix(length))) }
    }
}
