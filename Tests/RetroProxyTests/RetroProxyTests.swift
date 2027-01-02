// RetroProxyTests.swift
// RetroProxyTests
//
// Comprehensive unit & end-to-end loopback tests for RetroProxy (zero external internet required):
// - HTTP/1.0 & HTTP/1.1 proxy request/response parsing, chunked decoding, and Classic serialization
// - Pure-Swift gzip & deflate (zlib + raw DEFLATE) decompression
// - Pass-through TLS downgrade HTML/CSS/header rewriting, Retro/Readability stripping, image transcoding
// - Wayback Machine date-pinning & URL unwrapping
// - STARTTLS state machines (SMTP, IMAP, POP3), rule parsing, presets, and log ring buffer
// - End-to-end local loopback HTTP proxy tests (HTTP/1.0, chunked+gzip, HTTPS TLS termination,
//   Retro mode, Wayback mode) and TLS bridge forwarding tests (implicit TLS + SMTP/POP3 STARTTLS).

import Foundation
import Testing
import RetroProxy
#if !os(WASI)
import NIOCore
import NIOPosix
import NIOSSL
#endif
#if canImport(ImageIO) && canImport(CoreGraphics)
import ImageIO
import CoreGraphics
#endif

// MARK: - 1. HTTP Wire Parsing, Chunked Decoding & Serialization

@Suite("HTTP Proxy Parsing & Serialization")
struct HTTPMessageTests {
    @Test("Parse classic HTTP/1.0 absolute-URI GET request without Host header")
    func parseClassicHTTP10Request() throws {
        let raw = Data("GET http://www.macintoshgarden.org/apps/classilla HTTP/1.0\r\nUser-Agent: Mozilla/4.08 (Macintosh; I; 68K)\r\n\r\n".utf8)
        let parsed = try #require(try HTTPWireParser.parseRequest(from: raw))
        #expect(parsed.bytesConsumed == raw.count)
        #expect(parsed.request.method == "GET")
        #expect(parsed.request.version == "HTTP/1.0")
        #expect(parsed.request.isHTTP10)

        let endpoint = try parsed.request.resolvedEndpoint()
        #expect(endpoint.scheme == "http")
        #expect(endpoint.host == "www.macintoshgarden.org")
        #expect(endpoint.port == 80)
        #expect(endpoint.pathAndQuery == "/apps/classilla")
    }

    @Test("Parse HTTP/1.1 POST request with body and custom port")
    func parseHTTP11PostRequest() throws {
        let body = "name=Quadra800&os=System7.5"
        let raw = Data(
            "POST http://retro.local:8088/submit?ok=1 HTTP/1.1\r\nHost: retro.local:8088\r\nContent-Length: \(body.utf8.count)\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\n\(body)".utf8
        )
        let parsed = try #require(try HTTPWireParser.parseRequest(from: raw))
        #expect(parsed.request.method == "POST")
        #expect(String(data: parsed.request.body, encoding: .utf8) == body)

        let endpoint = try parsed.request.resolvedEndpoint()
        #expect(endpoint.host == "retro.local")
        #expect(endpoint.port == 8088)
        #expect(endpoint.pathAndQuery == "/submit?ok=1")
    }

    @Test("Parse origin-form HTTP/1.1 request using Host header")
    func parseOriginFormWithHostHeader() throws {
        let raw = Data("GET /index.html HTTP/1.1\r\nHost: 68k.news:8000\r\n\r\n".utf8)
        let parsed = try #require(try HTTPWireParser.parseRequest(from: raw))
        let endpoint = try parsed.request.resolvedEndpoint()
        #expect(endpoint.scheme == "http")
        #expect(endpoint.host == "68k.news")
        #expect(endpoint.port == 8000)
        #expect(endpoint.pathAndQuery == "/index.html")
    }

    @Test("Decode RFC 9112 chunked response and serialize cleanly for HTTP/1.0 client")
    func decodeChunkedAndSerializeForClassicClient() throws {
        let chunkedString =
            "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/html\r\n" +
            "Transfer-Encoding: chunked\r\n" +
            "Strict-Transport-Security: max-age=31536000\r\n" +
            "Content-Security-Policy: default-src 'self'\r\n" +
            "\r\n" +
            "5;ext=1\r\n" +
            "Hello\r\n" +
            "7\r\n" +
            " World!\r\n" +
            "0\r\n" +
            "X-Trailer: ignored\r\n" +
            "\r\n"
        let chunkedRaw = Data(chunkedString.utf8)
        let resp = try #require(try HTTPWireParser.parseResponse(from: chunkedRaw, eofReached: false))
        #expect(resp.statusCode == 200)
        #expect(String(data: resp.body, encoding: .utf8) == "Hello World!")

        let serialized = String(decoding: resp.serializeForClassicClient(clientHTTPVersion: "HTTP/1.0"), as: UTF8.self)
        #expect(serialized.hasPrefix("HTTP/1.0 200 OK\r\n"))
        #expect(serialized.contains("Content-Length: 12\r\n"))
        #expect(serialized.contains("Connection: close\r\n"))
        #expect(!serialized.lowercased().contains("transfer-encoding"))
        #expect(!serialized.lowercased().contains("strict-transport-security"))
        #expect(!serialized.lowercased().contains("content-security-policy"))
        #expect(serialized.hasSuffix("\r\n\r\nHello World!"))
    }

    @Test("Overflow-safe chunk bounds, bounded chunk extensions/trailers, and oversized header rejection")
    func securityBoundsAndOverflowSafety() {
        // 1. 64-bit signed Int.max chunk size (`7fffffffffffffff`) must throw .bodyTooLarge without crashing
        let overflowChunk = Data("7fffffffffffffff\r\nhello\r\n".utf8)
        #expect(throws: HTTPParseError.bodyTooLarge) {
            _ = try HTTPChunkedDecoder.decode(from: overflowChunk, maxBytes: 1024)
        }

        // 2. Oversized unfinished chunk extension line (> 8 KiB) rejected immediately
        let hugeChunkExt = Data(("5;" + String(repeating: "a", count: HTTPChunkedDecoder.maxChunkLineBytes + 32)).utf8)
        #expect(throws: HTTPParseError.invalidChunkedEncoding) {
            _ = try HTTPChunkedDecoder.decode(from: hugeChunkExt)
        }

        // 3. Oversized trailer block rejected
        let hugeTrailer = Data(("0\r\nX-Big: " + String(repeating: "t", count: HTTPChunkedDecoder.maxTrailerBytes + 32) + "\r\n\r\n").utf8)
        #expect(throws: HTTPParseError.headerTooLarge) {
            _ = try HTTPChunkedDecoder.decode(from: hugeTrailer)
        }

        // 4. Oversized header rejected even when \r\n\r\n is present in the same buffer
        let hugeReq = Data(("GET http://example.com/ HTTP/1.0\r\nX-Pad: " + String(repeating: "h", count: HTTPWireParser.maxHeaderBytes + 64) + "\r\n\r\n").utf8)
        #expect(throws: HTTPParseError.headerTooLarge) {
            _ = try HTTPWireParser.parseRequest(from: hugeReq)
        }
        let hugeResp = Data(("HTTP/1.1 200 OK\r\nX-Pad: " + String(repeating: "h", count: HTTPWireParser.maxHeaderBytes + 64) + "\r\n\r\n").utf8)
        #expect(throws: HTTPParseError.headerTooLarge) {
            _ = try HTTPWireParser.parseResponse(from: hugeResp, eofReached: false)
        }
    }

    @Test("IPv6 authority brackets, RFC 9110 §8.6 Content-Length rules, 1xx skipping, and ISO-8859-1 error pages")
    func ipv6HeadStatusAndInformationalResponses() throws {
        // IPv6 authority re-bracketing
        let v6 = try #require(HTTPTargetEndpoint.parse(absoluteURL: "http://[::1]:8080/index.html"))
        #expect(v6.host == "::1")
        #expect(v6.port == 8080)
        #expect(v6.hostHeaderValue == "[::1]:8080")
        #expect(v6.absoluteURLString == "http://[::1]:8080/index.html")

        // HEAD preserves original Content-Length; 204 & 304 without Content-Length omit it
        let headResp = HTTPResponse(statusCode: 200, headers: [("Content-Length", "4200")], body: Data())
        let headWire = String(decoding: headResp.serializeForClassicClient(omitBody: true), as: UTF8.self)
        #expect(headWire.contains("Content-Length: 4200\r\n"))

        let noContentWire = String(decoding: HTTPResponse(statusCode: 204).serializeForClassicClient(), as: UTF8.self)
        #expect(!noContentWire.lowercased().contains("content-length"))

        let notModWire = String(decoding: HTTPResponse(statusCode: 304).serializeForClassicClient(), as: UTF8.self)
        #expect(!notModWire.lowercased().contains("content-length"))

        // ISO-8859-1 error page encodes non-ASCII scalars as numeric entities (pure 7-bit ASCII)
        let errPage = HTTPResponse.plainError(statusCode: 502, title: "Bad Gateway", message: "Café — 日本語")
        let errText = String(decoding: errPage.body, as: UTF8.self)
        #expect(errText.unicodeScalars.allSatisfy { $0.value <= 0x7F })
        #expect(errText.contains("&#233;"))

        // Incremental O(n) parser skips 100 Continue + 103 Early Hints and parses final 200 OK (1 byte at a time)
        let stream = Data(
            ("HTTP/1.1 100 Continue\r\n\r\n" +
             "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n" +
             "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nHello").utf8
        )
        var inc = IncrementalHTTPResponseParser()
        var finalResp: HTTPResponse?
        for byte in stream {
            if let done = try inc.feed(Data([byte])) {
                finalResp = done
            }
        }
        let parsed = try #require(finalResp)
        #expect(parsed.statusCode == 200)
        #expect(String(data: parsed.body, encoding: .utf8) == "Hello")

        // Wayback credential stripping
        let credReq = HTTPRequest(
            method: "GET",
            target: "http://example.com/private",
            headers: [
                ("Cookie", "session=secret"),
                ("Authorization", "Bearer topsecret"),
                ("Accept", "text/html"),
            ]
        )
        let wbWire = String(decoding: credReq.serializeUpstreamRequest(endpoint: v6, stripCredentials: true), as: UTF8.self)
        #expect(!wbWire.lowercased().contains("cookie:"))
        #expect(!wbWire.lowercased().contains("authorization:"))
        #expect(wbWire.contains("Accept: text/html"))
    }
}

// MARK: - 2. Gzip & Deflate Decompression

@Suite("HTTP Gzip and Deflate Decompression")
struct HTTPDecompressorTests {
    static let expectedSample = Data(
        ("<html><body><h1>Hello Classic Mac!</h1><p>" +
         String(repeating: "Macintosh Quadra 800 browsing via AfterTalk Retro Proxy. ", count: 20) +
         "</p></body></html>").utf8
    )

    static let gzipBytes: [UInt8] = [
        31, 139, 8, 0, 0, 0, 0, 0, 0, 255, 179, 201, 40, 201, 205, 177, 179, 73, 202, 79, 169, 180,
        179, 201, 48, 180, 243, 72, 205, 201, 201, 87, 112, 206, 73, 44, 46, 206, 76, 86, 240, 77,
        76, 86, 180, 209, 7, 10, 219, 20, 216, 1, 217, 153, 121, 37, 249, 197, 25, 10, 129, 165,
        137, 41, 69, 137, 10, 22, 6, 6, 10, 73, 69, 249, 229, 197, 153, 121, 233, 10, 101, 153, 137,
        10, 142, 105, 37, 169, 69, 33, 137, 57, 217, 10, 65, 169, 37, 69, 249, 10, 1, 69, 249, 21,
        149, 122, 10, 163, 26, 71, 53, 142, 106, 28, 213, 72, 134, 70, 27, 253, 2, 59, 27, 125, 72,
        225, 164, 15, 46, 169, 0, 43, 83, 249, 19, 176, 4, 0, 0,
    ]

    static let zlibBytes: [UInt8] = [
        120, 156, 179, 201, 40, 201, 205, 177, 179, 73, 202, 79, 169, 180, 179, 201, 48, 180, 243,
        72, 205, 201, 201, 87, 112, 206, 73, 44, 46, 206, 76, 86, 240, 77, 76, 86, 180, 209, 7, 10,
        219, 20, 216, 1, 217, 153, 121, 37, 249, 197, 25, 10, 129, 165, 137, 41, 69, 137, 10, 22, 6,
        6, 10, 73, 69, 249, 229, 197, 153, 121, 233, 10, 101, 153, 137, 10, 142, 105, 37, 169, 69,
        33, 137, 57, 217, 10, 65, 169, 37, 69, 249, 10, 1, 69, 249, 21, 149, 122, 10, 163, 26, 71,
        53, 142, 106, 28, 213, 72, 134, 70, 27, 253, 2, 59, 27, 125, 72, 225, 164, 15, 46, 169, 0,
        165, 230, 166, 48,
    ]

    static let rawDeflateBytes: [UInt8] = [
        179, 201, 40, 201, 205, 177, 179, 73, 202, 79, 169, 180, 179, 201, 48, 180, 243, 72, 205,
        201, 201, 87, 112, 206, 73, 44, 46, 206, 76, 86, 240, 77, 76, 86, 180, 209, 7, 10, 219, 20,
        216, 1, 217, 153, 121, 37, 249, 197, 25, 10, 129, 165, 137, 41, 69, 137, 10, 22, 6, 6, 10,
        73, 69, 249, 229, 197, 153, 121, 233, 10, 101, 153, 137, 10, 142, 105, 37, 169, 69, 33, 137,
        57, 217, 10, 65, 169, 37, 69, 249, 10, 1, 69, 249, 21, 149, 122, 10, 163, 26, 71, 53, 142,
        106, 28, 213, 72, 134, 70, 27, 253, 2, 59, 27, 125, 72, 225, 164, 15, 46, 169, 0,
    ]

    @Test("Decompress gzip Content-Encoding including concatenated RFC 1952 multi-member streams")
    func decompressGzip() throws {
        let single = try HTTPDecompressor.decompress(Data(Self.gzipBytes), contentEncoding: "gzip")
        #expect(single == Self.expectedSample)

        // Concatenated two-member gzip stream (RFC 1952 §2.2)
        var twoMembers = Data(Self.gzipBytes)
        twoMembers.append(contentsOf: Self.gzipBytes)
        let doubleOut = try HTTPDecompressor.decompress(twoMembers, contentEncoding: "gzip")
        var expectedDouble = Self.expectedSample
        expectedDouble.append(Self.expectedSample)
        #expect(doubleOut == expectedDouble)

        // Padding after the last member
        for padding in [Data(count: 1), Data(count: 20), Data("garbage that is no member".utf8)] {
            #expect(try HTTPDecompressor.decompress(twoMembers + padding, contentEncoding: "gzip") == expectedDouble)
        }
        #expect(throws: HTTPDecompressionError.self) {
            _ = try HTTPDecompressor.decompress(Data(Self.gzipBytes) + Data(Self.gzipBytes.prefix(30)), contentEncoding: "gzip")
        }

        // Combined output limit enforced across members
        #expect(throws: HTTPDecompressionError.outputLimitExceeded) {
            _ = try HTTPDecompressor.decompress(twoMembers, contentEncoding: "gzip", maxOutputBytes: Self.expectedSample.count + 10)
        }
    }

    @Test("Decompress zlib and raw DEFLATE Content-Encoding")
    func decompressDeflate() throws {
        let fromZlib = try HTTPDecompressor.decompress(Data(Self.zlibBytes), contentEncoding: "deflate")
        #expect(fromZlib == Self.expectedSample)

        let fromRaw = try HTTPDecompressor.decompress(Data(Self.rawDeflateBytes), contentEncoding: "deflate")
        #expect(fromRaw == Self.expectedSample)
    }

    @Test("Enforce decompression output limit")
    func enforceOutputLimit() {
        #expect(throws: HTTPDecompressionError.outputLimitExceeded) {
            _ = try HTTPDecompressor.decompress(Data(Self.gzipBytes), contentEncoding: "gzip", maxOutputBytes: 64)
        }
    }
}

// MARK: - 3. HTML, Header, Retro/Readability, Image Transcoding & Wayback Rewriting

@Suite("HTML Rewriting, Retro Simplification & Wayback Pinning")
struct RewriterTests {
    @Test("Pass-through TLS downgrade rewrites HTML attributes, CSS url(), Location, and Set-Cookie")
    func passthroughTLSDowngrade() {
        let html = """
        <html><head>
        <meta http-equiv="refresh" content="5;url=https://example.com/done">
        <link rel="stylesheet" href="https://cdn.example.com/app.css">
        </head><body style="background:url('https://cdn.example.com/bg.gif')">
        <a href="HTTPS://example.com/about">About</a>
        <img src="https://img.example.com/mac.gif" srcset="https://img.example.com/1x.gif 1x, https://img.example.com/2x.gif 2x">
        <form action="https://example.com/login"></form>
        </body></html>
        """
        let rewritten = HTMLRewriter.rewriteHTMLForTLSDowngrade(html)
        #expect(!rewritten.lowercased().contains("https://"))
        #expect(rewritten.contains("href=\"http://example.com/about\""))
        #expect(rewritten.contains("src=\"http://img.example.com/mac.gif\""))
        #expect(rewritten.contains("http://img.example.com/2x.gif 2x"))
        #expect(rewritten.contains("action=\"http://example.com/login\""))
        #expect(rewritten.contains("url('http://cdn.example.com/bg.gif')"))
        #expect(rewritten.contains("url=http://example.com/done"))

        let headers: [(name: String, value: String)] = [
            ("Location", "https://example.com/redirected"),
            ("Set-Cookie", "sid=1234; Path=/; Secure; HttpOnly; SameSite=Strict"),
        ]
        let outHeaders = HTMLRewriter.rewriteResponseHeaders(headers, mode: .passthrough)
        #expect(outHeaders[0].value == "http://example.com/redirected")
        #expect(outHeaders[1].value == "sid=aftertalk-https.1234; Path=/; HttpOnly")
    }

    @Test("Retro / Readability mode strips scripts, styles, SVGs, modern attributes and simplifies HTML5")
    func retroReadabilityStripping() {
        let modernHTML = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <title>Modern \u{201C}News\u{201D} \u{2014} 2026</title>
          <style>.hero { display: grid; }</style>
          <script>alert("boom");</script>
          <link rel="stylesheet" href="https://cdn.example.com/huge.css">
        </head>
        <body>
          <!-- tracker comment -->
          <header class="top-nav" data-track="1"><nav aria-label="main"><a href="https://example.com/" onclick="track()">Home</a></nav></header>
          <main id="content"><article style="font-family:sans-serif">
            <h1>Hello Quadra</h1>
            <svg viewBox="0 0 100 100"><circle cx="50" cy="50" r="40"/></svg>
            <p class="lead">Welcome\u{2014}browse fast!</p>
            <img src="https://example.com/pic.png" srcset="https://example.com/pic2x.png 2x" loading="lazy" alt="Mac">
          </article></main>
          <script src="https://example.com/bundle.js"></script>
        </body>
        </html>
        """
        let simplified = HTMLRewriter.simplifyHTMLForRetroBrowser(modernHTML)
        #expect(simplified.contains("<!DOCTYPE HTML PUBLIC \"-//W3C//DTD HTML 4.01 Transitional//EN\">"))
        #expect(simplified.contains("<title>Modern &quot;News&quot; -- 2026</title>"))
        #expect(!simplified.contains("<script"))
        #expect(!simplified.contains("<style"))
        #expect(!simplified.contains("<svg"))
        #expect(!simplified.contains("alert(\"boom\")"))
        #expect(!simplified.contains("tracker comment"))
        #expect(!simplified.contains("onclick="))
        #expect(!simplified.contains("srcset="))
        #expect(!simplified.contains("data-track="))
        #expect(!simplified.contains("https://"))
        #expect(simplified.contains("<a href=\"http://example.com/\">Home</a>"))
        #expect(simplified.contains("<h1>Hello Quadra</h1>"))
        #expect(simplified.contains("Welcome--browse fast!"))
        #expect(simplified.contains("<img src=\"http://example.com/pic.png\" alt=\"Mac\""))
    }

    @Test("Hacker News hex and HTML4 named entities decode cleanly with zero mangled fragments")
    func hackerNewsEntitiesAndClassicMacTypography() {
        let hnHTML = """
        <!DOCTYPE html>
        <html lang="en">
        <head><title>Hacker News &ndash; Home &#x2F; Top</title></head>
        <body>
          <table>
            <tr>
              <td>
                <a href="https://github.com/maxgramser/esphome" title="London&#x27;s &#x2F; Guide">
                  Show HN: Touch screens for Home Assistant &ndash; esphome &#x2F; lvgl
                </a>
              </td>
            </tr>
            <tr>
              <td>
                <a href="https://cnn.com/london">
                  London&#x27;s facial recognition cameras &mdash; &ldquo;security&rdquo; &amp; &lsquo;privacy&rsquo; &bull; 1 &lt; 2 &gt; 0 &hellip;
                </a>
              </td>
            </tr>
            <tr>
              <td>
                <a href="javascript:alert(1)">Vote</a>
                <form action="vbscript:msgbox(1)"><input type="submit"></form>
              </td>
            </tr>
          </table>
        </body>
        </html>
        """

        // 1. Retro mode: decodes ALL hex (`&#x2F;`, `&#x27;`) and HTML 4.0 named entities
        //    (`&ndash;`, `&mdash;`, `&ldquo;`, `&rdquo;`, `&lsquo;`, `&rsquo;`, `&bull;`, `&hellip;`)
        //    into Classic Mac OS 8.1 IE 4.01 / Netscape 3–4 safe ASCII & HTML 2.0/3.2 entities.
        let retro = HTMLRewriter.simplifyHTMLForRetroBrowser(hnHTML)
        #expect(retro.contains("<title>Hacker News - Home / Top</title>"))
        #expect(retro.contains("Show HN: Touch screens for Home Assistant - esphome / lvgl"))
        #expect(retro.contains("London's facial recognition cameras -- \"security\" &amp; 'privacy' * 1 &lt; 2 &gt; 0 ..."))
        #expect(retro.contains("title=\"London's / Guide\""))
        #expect(retro.contains("href=\"#\""))
        #expect(!retro.lowercased().contains("javascript:"))
        #expect(!retro.lowercased().contains("vbscript:"))
        #expect(!retro.contains("&#x"))
        #expect(!retro.contains("x2F;"))
        #expect(!retro.contains("x27;"))
        #expect(!retro.contains("&ndash"))
        #expect(!retro.contains("&mdash"))
        #expect(!retro.contains("&ldquo"))
        #expect(!retro.contains("&rdquo"))
        #expect(!retro.contains("&bull"))
        #expect(retro.unicodeScalars.allSatisfy { $0.value <= 0x7F })

        // 2. Passthrough mode: SwiftSoup serialization without source reuse also decodes
        //    hex numeric character references (`&#x2F;`, `&#x27;`) to clean `/` and `'`.
        let passthrough = HTMLRewriter.rewriteHTMLForTLSDowngrade(hnHTML)
        #expect(passthrough.contains("esphome / lvgl"))
        #expect(passthrough.contains("London's facial recognition cameras"))
        #expect(!passthrough.contains("&#x2F;"))
        #expect(!passthrough.contains("&#x27;"))
        #expect(!passthrough.contains("x2F;"))
        #expect(!passthrough.contains("x27;"))
        #expect(passthrough.contains("&amp;"))
    }

    @Test("SVG images including Hacker News y18.svg transcode to valid Classic GIF89a bytes")
    func svgImageTranscodingToGIF() throws {
        // Real Hacker News `y18.svg` icon (compact relative SVG 1.1 path syntax).
        let hnY18SVG = Data("""
        <svg height="18" viewBox="0 0 18 18" width="18" xmlns="http://www.w3.org/2000/svg">
          <path d="m0 0h18v18h-18z" fill="#f60"/>
          <path d="m1 1h16v16h-16z" fill="none" stroke="#fff"/>
          <path d="m8.33 10.22-3.43-6.22h1.68l2.42 4.65 2.42-4.65h1.68l-3.43 6.22v3.78h-1.34z" fill="#fff"/>
        </svg>
        """.utf8)

        #expect(RetroImageTranscoder.shouldTranscode(contentType: "image/svg+xml"))
        #expect(RetroImageTranscoder.shouldTranscode(contentType: "image/png") == RetroImageTranscoder.isPlatformTranscodingAvailable)
        #expect(RetroImageTranscoder.shouldTranscode(contentType: "image/svg+xml; charset=utf-8"))

        let result = RetroImageTranscoder.transcodeIfNeeded(
            data: hnY18SVG,
            contentType: "image/svg+xml; charset=utf-8",
            maxWidth: 640
        )
        #expect(result.wasTranscoded)
        #expect(result.contentType == "image/gif")
        #expect(result.data.count > 20)
        let hnHeader = String(decoding: result.data.prefix(6), as: UTF8.self)
        #expect(hnHeader == "GIF87a" || hnHeader == "GIF89a")
        #expect(result.data.last == 0x3B)

        // Also validate the pure-Swift software rasterizer + GIF89a LZW encoder (Linux/WASI path).
        let swGIF = try #require(SVGRasterizer.rasterizeSoftwareToGIF(data: hnY18SVG, maxWidth: 640))
        #expect(String(decoding: swGIF.prefix(6), as: UTF8.self) == "GIF89a")
        #expect(swGIF.last == 0x3B)

        #if canImport(ImageIO) && canImport(CoreGraphics)
        // Verify Apple ImageIO decodes both the platform GIF and the pure-Swift LZW GIF at 18x18.
        let src = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(img.width == 18)
        #expect(img.height == 18)

        let swSrc = try #require(CGImageSourceCreateWithData(swGIF as CFData, nil))
        let swImg = try #require(CGImageSourceCreateImageAtIndex(swSrc, 0, nil))
        #expect(swImg.width == 18)
        #expect(swImg.height == 18)
        #endif

        // Complex SVG with shapes, transforms, elliptical arc, and downscaling to maxWidth.
        let richSVG = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <svg width="800" height="400" viewBox="0 0 100 50" xmlns="http://www.w3.org/2000/svg">
          <g transform="translate(5, 5)" fill="orange" stroke="#000" stroke-width="1">
            <rect x="0" y="0" width="30" height="20" rx="4" ry="4"/>
            <circle cx="55" cy="15" r="10" fill="rgb(0, 128, 255)"/>
            <ellipse cx="80" cy="15" rx="8" ry="12" style="fill: #0f0; stroke: navy;"/>
            <polygon points="10,30 25,30 18,42" fill="#336699"/>
            <path d="M 40 35 A 10 10 0 0 1 60 35 Z" fill="red"/>
          </g>
        </svg>
        """.utf8)
        let richResult = RetroImageTranscoder.transcodeIfNeeded(data: richSVG, contentType: "image/svg+xml", maxWidth: 160)
        #expect(richResult.wasTranscoded)
        #expect(richResult.contentType == "image/gif")
        let richHeader = String(decoding: richResult.data.prefix(6), as: UTF8.self)
        #expect(richHeader == "GIF87a" || richHeader == "GIF89a")
        #if canImport(ImageIO) && canImport(CoreGraphics)
        let richSrc = try #require(CGImageSourceCreateWithData(richResult.data as CFData, nil))
        let richImg = try #require(CGImageSourceCreateImageAtIndex(richSrc, 0, nil))
        #expect(richImg.width == 160)
        #expect(richImg.height == 80)
        #endif

        // Text-only / shape-less SVG still produces a valid GIF placeholder rather than raw XML.
        let textOnlySVG = Data("<svg width=\"24\" height=\"24\"><text x=\"2\" y=\"16\">Hi</text></svg>".utf8)
        let fallbackResult = RetroImageTranscoder.transcodeIfNeeded(data: textOnlySVG, contentType: "image/svg+xml")
        #expect(fallbackResult.wasTranscoded)
        #expect(fallbackResult.contentType == "image/gif")
        let fbHeader = String(decoding: fallbackResult.data.prefix(6), as: UTF8.self)
        #expect(fbHeader == "GIF87a" || fbHeader == "GIF89a")
    }

    @Test("Local and private-IP HTTP origins (10.0.2.2, 127.0.0.1) run full Retro HTML stripping and image transcoding")
    func localAndPrivateHostRetroTransformPipeline() throws {
        // Verify local/private host classification (used only to skip bogus port-80->443 HTTPS guesses).
        #expect(HTTPTargetEndpoint.isLocalOrPrivateHost("10.0.2.2"))
        #expect(HTTPTargetEndpoint.isLocalOrPrivateHost("127.0.0.1"))
        #expect(HTTPTargetEndpoint.isLocalOrPrivateHost("192.168.1.50"))
        #expect(HTTPTargetEndpoint.isLocalOrPrivateHost("172.16.0.5"))
        #expect(HTTPTargetEndpoint.isLocalOrPrivateHost("localhost"))
        #expect(HTTPTargetEndpoint.isLocalOrPrivateHost("mac9.local"))
        #expect(HTTPTargetEndpoint.isLocalOrPrivateHost("::1"))
        #expect(HTTPTargetEndpoint.isLocalOrPrivateHost("fe80::1"))
        #expect(!HTTPTargetEndpoint.isLocalOrPrivateHost("news.ycombinator.com"))
        #expect(!HTTPTargetEndpoint.isLocalOrPrivateHost("example.com"))
        #expect(!HTTPTargetEndpoint.isLocalOrPrivateHost("8.8.8.8"))

        #if !os(WASI)
        let retroConfig = RetroHTTPProxyConfiguration(
            transformMode: .retro,
            upgradeHTTPToHTTPS: true,
            transcodeModernImages: true
        )
        let localEndpoint = HTTPTargetEndpoint(scheme: "http", host: "10.0.2.2", port: 18080, pathAndQuery: "/")

        // 1. Plain HTTP 10.0.2.2:18080 HTML5 + inline JS (even without explicit Content-Type!)
        let htmlNoCT = HTTPResponse(
            statusCode: 200,
            headers: [],
            body: Data("<!DOCTYPE html><html><head><title>Local</title><script>boom();</script></head><body><main><p>It&#x27;s A &#x2F; B &ndash; OK</p><script>bad();</script></main></body></html>".utf8)
        )
        let outHTML = try RetroHTTPProxyServer.transformResponse(
            htmlNoCT,
            originalEndpoint: localEndpoint,
            clientHTTPVersion: "HTTP/1.0",
            isHeadRequest: false,
            configuration: retroConfig
        )
        let htmlBody = String(decoding: outHTML.body, as: UTF8.self)
        #expect(outHTML.headerValue(named: "Content-Type") == "text/html; charset=iso-8859-1")
        #expect(!htmlBody.contains("<script"))
        #expect(!htmlBody.contains("boom()"))
        #expect(!htmlBody.contains("bad()"))
        #expect(htmlBody.contains("It's A / B - OK"))

        // 2. Plain HTTP 10.0.2.2:18080 SVG served as application/octet-stream still sniffs & transcodes!
        let svgEndpoint = HTTPTargetEndpoint(scheme: "http", host: "10.0.2.2", port: 18080, pathAndQuery: "/y18.svg")
        let svgResp = HTTPResponse(
            statusCode: 200,
            headers: [("Content-Type", "application/octet-stream")],
            body: Data("<svg width=\"18\" height=\"18\" viewBox=\"0 0 18 18\"><rect width=\"18\" height=\"18\" fill=\"#f60\"/></svg>".utf8)
        )
        let outSVG = try RetroHTTPProxyServer.transformResponse(
            svgResp,
            originalEndpoint: svgEndpoint,
            clientHTTPVersion: "HTTP/1.0",
            isHeadRequest: false,
            configuration: retroConfig
        )
        #expect(outSVG.headerValue(named: "Content-Type") == "image/gif")
        let localSVGHeader = String(decoding: outSVG.body.prefix(6), as: UTF8.self)
        #expect(localSVGHeader == "GIF87a" || localSVGHeader == "GIF89a")

        #if canImport(ImageIO) && canImport(CoreGraphics)
        // 3. Plain HTTP 10.0.2.2:18080 PNG (both explicit image/png and sniffed octet-stream) transcodes!
        let pngBytes = try makeTestPNG(width: 64, height: 64, alpha: true)
        let pngEndpoint = HTTPTargetEndpoint(scheme: "http", host: "10.0.2.2", port: 18080, pathAndQuery: "/badge.png")
        for ct in ["image/png", "application/octet-stream"] {
            let pngResp = HTTPResponse(
                statusCode: 200,
                headers: [("Content-Type", ct)],
                body: pngBytes
            )
            let outPNG = try RetroHTTPProxyServer.transformResponse(
                pngResp,
                originalEndpoint: pngEndpoint,
                clientHTTPVersion: "HTTP/1.0",
                isHeadRequest: false,
                configuration: retroConfig
            )
            #expect(outPNG.headerValue(named: "Content-Type") == "image/gif")
            #expect(String(decoding: outPNG.body.prefix(3), as: UTF8.self) == "GIF")
        }
        #endif
        #endif
    }

    @Test("Wayback Machine date validation, archive endpoint mapping, and link unwrapping")
    func waybackPinningAndUnwrapping() {
        #expect(WaybackURLRewriter.isValidDatePin("19991231"))
        #expect(WaybackURLRewriter.isValidDatePin("200105"))
        #expect(!WaybackURLRewriter.isValidDatePin("1990"))
        #expect(!WaybackURLRewriter.isValidDatePin("19991301"))
        #expect(!WaybackURLRewriter.isValidDatePin("abcd"))

        let orig = HTTPTargetEndpoint(scheme: "http", host: "www.apple.com", port: 80, pathAndQuery: "/powermac/")
        let archived = WaybackURLRewriter.archiveEndpoint(for: orig, datePin: "19991231")
        #expect(archived?.absoluteURLString == "https://web.archive.org/web/19991231id_/http://www.apple.com/powermac/")

        let html = """
        <a href="https://web.archive.org/web/19991231153000id_/https://www.apple.com/imac/">iMac</a>
        <img src="/web/19991231im_/http://www.apple.com/logo.gif">
        """
        let unwrapped = HTMLRewriter.rewriteHTMLForTLSDowngrade(html, unwrapWayback: true)
        #expect(unwrapped.contains("href=\"http://www.apple.com/imac/\""))
        #expect(unwrapped.contains("src=\"http://www.apple.com/logo.gif\""))
    }

    @Test("WaybackDateComponents parses YYYYMMDD, clamps leap years & short months, and formats cleanly")
    func waybackDateComponentsParsingAndClamping() {
        let dec31 = WaybackDateComponents.parse("19991231", maxYear: 2026)
        #expect(dec31 == WaybackDateComponents(year: 1999, month: 12, day: 31, maxYear: 2026))
        #expect(dec31.yyyymmdd == "19991231")

        // Leap year 2000 vs non-leap year 1999
        #expect(WaybackDateComponents.daysInMonth(year: 2000, month: 2) == 29)
        #expect(WaybackDateComponents.daysInMonth(year: 1999, month: 2) == 28)
        #expect(WaybackDateComponents.daysInMonth(year: 2000, month: 4) == 30)

        let leapClamp = WaybackDateComponents(year: 1999, month: 2, day: 31, maxYear: 2026)
        #expect(leapClamp.day == 28)
        #expect(leapClamp.yyyymmdd == "19990228")

        let leapValid = WaybackDateComponents(year: 2000, month: 2, day: 29, maxYear: 2026)
        #expect(leapValid.day == 29)
        #expect(leapValid.yyyymmdd == "20000229")

        let aprClamp = WaybackDateComponents(year: 2001, month: 4, day: 31, maxYear: 2026)
        #expect(aprClamp.day == 30)
        #expect(aprClamp.yyyymmdd == "20010430")

        // Partial & invalid fallback handling
        #expect(WaybackDateComponents.parse("200105", maxYear: 2026).yyyymmdd == "20010531")
        #expect(WaybackDateComponents.parse("invalid", maxYear: 2026).yyyymmdd == "19991231")

        // Zero-padded ISO YYYY-MM-DD picker items
        #expect(WaybackDateComponents.paddedMonths.first == "01")
        #expect(WaybackDateComponents.paddedMonths.last == "12")
        #expect(WaybackDateComponents.paddedDays(year: 2000, month: 2).count == 29)
        #expect(WaybackDateComponents.paddedDays(year: 1999, month: 2).count == 28)
        #expect(WaybackDateComponents.paddedDays(year: 1999, month: 2).first == "01")
    }

    @Test("Bare HTML fragments without document shell rewrite cleanly under ASan stack limits")
    func bareHTMLFragmentRewritingNoStackOverflow() {
        let fragment = """
        <p><a href="https://example.com/mac">Classic Mac</a></p>
        <table><tr><td><img src="https://cdn.example.com/icon.gif" alt="Mac"></td></tr></table>
        """
        let downgraded = HTMLRewriter.rewriteHTMLForTLSDowngrade(fragment)
        #expect(downgraded.contains("href=\"http://example.com/mac\""))
        #expect(downgraded.contains("src=\"http://cdn.example.com/icon.gif\""))

        let retro = HTMLRewriter.simplifyHTMLForRetroBrowser(fragment)
        #expect(retro.contains("href=\"http://example.com/mac\""))
        #expect(retro.contains("src=\"http://cdn.example.com/icon.gif\""))
    }

    @Test("Real HTML5 DOM parser handles > inside attributes, <picture> fallback, and tricky <script> blocks")
    func domParserEdgeCases() {
        let trickyHTML = """
        <!DOCTYPE html>
        <html><head>
        <title>Edge &amp; Cases</title>
        <style>body { background: url(https://cdn.example.com/tile.gif); }</style>
        </head><body>
        <a title="1 > 0" href="https://example.com/greater">Compare</a>
        <picture>
          <source srcset="https://cdn.example.com/pic.avif" type="image/avif">
          <img src="https://cdn.example.com/pic.jpg" alt="Fallback">
        </picture>
        <script>const html = '<a href="https://fake.example.com/">fake</a>';</script>
        </body></html>
        """

        // Pass-through mode preserves markup & rewrites URLs in both attributes and <style>
        let downgraded = HTMLRewriter.rewriteHTMLForTLSDowngrade(trickyHTML)
        #expect(downgraded.contains("href=\"http://example.com/greater\""))
        #expect(downgraded.contains("srcset=\"http://cdn.example.com/pic.avif\""))
        #expect(downgraded.contains("url(http://cdn.example.com/tile.gif)"))

        // Retro mode removes <script>/<style>/<source>, unwraps <picture>, and preserves <img>
        let retro = HTMLRewriter.simplifyHTMLForRetroBrowser(trickyHTML)
        #expect(retro.contains("<title>Edge &amp; Cases</title>"))
        #expect(!retro.contains("<script"))
        #expect(!retro.contains("fake.example.com"))
        #expect(!retro.contains("<picture"))
        #expect(!retro.contains("<source"))
        #expect(retro.contains("<img src=\"http://cdn.example.com/pic.jpg\" alt=\"Fallback\""))
        #expect(retro.contains("href=\"http://example.com/greater\""))
    }

    @Test("WHATWG srcset, meta refresh, and CSS Syntax Level 3 lexers handle commas, comments, and strings")
    func whatwgAndCSSLexerEdgeCases() {
        // WHATWG §4.8.4.2.1: commas inside CDN URLs must NOT split the URL
        let srcset = "https://cdn.example.com/w_400,q_80/mac.jpg 1x, https://cdn.example.com/w_800,q_80/mac.jpg 2x"
        let rewrittenSrcset = HTMLRewriter.rewriteSrcset(srcset, unwrapWayback: false)
        #expect(rewrittenSrcset == "http://cdn.example.com/w_400,q_80/mac.jpg 1x, http://cdn.example.com/w_800,q_80/mac.jpg 2x")

        // WHATWG §4.2.5.3: comma delimiter + quoted URL + omitted url= prefix
        #expect(
            HTMLRewriter.rewriteMetaRefreshContent("3, url='https://example.com/next'", unwrapWayback: false)
            == "3,url='http://example.com/next'"
        )
        #expect(
            HTMLRewriter.rewriteMetaRefreshContent("0; https://example.com/go", unwrapWayback: false)
            == "0;http://example.com/go"
        )

        // CSS Syntax Level 3: comments & content strings preserved verbatim; @import and url() rewritten
        let css = """
        /* comment with url(https://ignored.example.com/a.gif) */
        @import "https://cdn.example.com/base.css";
        .note::after { content: "url(https://literal.example.com/keep)"; }
        .hero { background: url(https://cdn.example.com/hero.gif); }
        """
        let rewrittenCSS = HTMLRewriter.rewriteCSSForTLSDowngrade(css)
        #expect(rewrittenCSS.contains("/* comment with url(https://ignored.example.com/a.gif) */"))
        #expect(rewrittenCSS.contains("@import \"http://cdn.example.com/base.css\";"))
        #expect(rewrittenCSS.contains("content: \"url(https://literal.example.com/keep)\""))
        #expect(rewrittenCSS.contains("url(http://cdn.example.com/hero.gif)"))

        // Bracketed IPv6 CLI --forward rule parsing
        let ipv6Rule = TLSBridgeForwardRule.parse(spec: "1587:[::1]:587:smtp")
        #expect(ipv6Rule?.localPort == 1587)
        #expect(ipv6Rule?.remoteHost == "::1")
        #expect(ipv6Rule?.remotePort == 587)
        #expect(ipv6Rule?.startTLS == .smtp)

        // Retro mode preserves `id` anchor targets, preserves downgraded `<base href>`, and emits ASCII-safe ISO-8859-1
        let anchorDoc = """
        <html><head>
        <base href="https://docs.example.com:8443/guide/">
        <title>Guide Café</title>
        </head><body>
        <h2 id="intro" class="big">Introduction — 日本語</h2>
        <a href="#intro">Jump</a>
        </body></html>
        """
        var downgradedAuthorities: [HTTPSAuthorityKey] = []
        let retroDoc = HTMLRewriter.simplifyHTMLForRetroBrowser(anchorDoc) { auth in
            downgradedAuthorities.append(auth)
        }
        #expect(retroDoc.contains("<base href=\"http://docs.example.com:8443/guide/\">"))
        #expect(retroDoc.contains("<h2 id=\"intro\">"))
        #expect(!retroDoc.contains("class=\"big\""))
        #expect(retroDoc.unicodeScalars.allSatisfy { $0.value <= 0x7F })
        #expect(downgradedAuthorities.contains(HTTPSAuthorityKey(host: "docs.example.com", port: 8443, formPath: "")))

        // CSS @charset normalization to UTF-8
        let latinCSS = "@charset \"iso-8859-1\";\nbody { background: url(https://cdn.example.com/bg.gif); }"
        let normCSS = HTMLRewriter.rewriteCSSForTLSDowngrade(latinCSS, normalizeCharsetToUTF8: true)
        #expect(normCSS.contains("@charset \"utf-8\";"))
        #expect(normCSS.contains("url(http://cdn.example.com/bg.gif)"))
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    @Test("Retro image transcoder converts opaque PNG to JPEG and transparent PNG to GIF on macOS")
    func retroImageTranscodingOnMacOS() throws {
        // Generate an opaque 800x400 PNG and verify downscale + JPEG output
        let opaquePNG = try makeTestPNG(width: 800, height: 400, alpha: false)
        let jpegResult = RetroImageTranscoder.transcodeIfNeeded(data: opaquePNG, contentType: "image/png", maxWidth: 320)
        #expect(jpegResult.wasTranscoded)
        #expect(jpegResult.contentType == "image/jpeg")
        #expect(jpegResult.data.count > 4)
        #expect(jpegResult.data[0] == 0xFF && jpegResult.data[1] == 0xD8)

        // Generate a transparent 32x32 PNG and verify GIF output
        let alphaPNG = try makeTestPNG(width: 32, height: 32, alpha: true)
        let gifResult = RetroImageTranscoder.transcodeIfNeeded(data: alphaPNG, contentType: "image/png", maxWidth: 320)
        #expect(gifResult.wasTranscoded)
        #expect(gifResult.contentType == "image/gif")
        #expect(String(decoding: gifResult.data.prefix(3), as: UTF8.self) == "GIF")
    }

    @Test("A photo that notes how the phone was held comes out upright", arguments: ["image/jpeg", "image/heic"])
    func turnedPhoto(contentType: String) throws {
        let png = try makeTestPNG(width: 80, height: 40, alpha: false)
        let original = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let picture = try #require(CGImageSourceCreateImageAtIndex(original, 0, nil))
        func photo(orientation: Int) throws -> Data {
            let out = NSMutableData()
            let destination = try #require(CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(destination, picture, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            #expect(CGImageDestinationFinalize(destination))
            return out as Data
        }

        let result = RetroImageTranscoder.transcodeIfNeeded(data: try photo(orientation: 6), contentType: contentType, maxWidth: 20)
        #expect(result.wasTranscoded && result.contentType == "image/jpeg")
        let turned = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let properties = CGImageSourceCopyPropertiesAtIndex(turned, 0, nil) as? [CFString: Any]
        #expect((properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1 == 1)
        let upright = try #require(CGImageSourceCreateImageAtIndex(turned, 0, nil))
        #expect(upright.width == 20 && upright.height == 40)

        // A JPEG that is upright already stays as it is.
        let plain = RetroImageTranscoder.transcodeIfNeeded(data: try photo(orientation: 1), contentType: "image/jpeg", maxWidth: 20)
        #expect(plain.wasTranscoded == false)
    }

    private func makeTestPNG(width: Int, height: Int, alpha: Bool) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: CGBitmapInfo = alpha
            ? CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            : CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ))
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: alpha ? 0.5 : 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let img = try #require(ctx.makeImage())
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }
    #endif
}

// MARK: - 4. STARTTLS State Machines, Presets, CLI Rule Parsing & Log Ring Buffer

@Suite("STARTTLS State Machines & Configuration")
struct STARTTLSAndConfigTests {
    @Test("SMTP multi-line greeting and EHLO/STARTTLS negotiation")
    func smtpStartTLSFlow() throws {
        var sm = STARTTLSStateMachine(protocol: .smtp, clientHostname: "mac.local")

        let a1 = try sm.receiveUpstreamBytes(Data("220-mail.example.com ESMTP\r\n220 Ready\r\n".utf8))
        #expect(a1 == [.sendToUpstream(Data("EHLO mac.local\r\n".utf8))])

        let a2 = try sm.receiveUpstreamBytes(Data("250-mail.example.com\r\n250-SIZE 10240000\r\n250 STARTTLS\r\n".utf8))
        #expect(a2 == [.sendToUpstream(Data("STARTTLS\r\n".utf8))])

        let a3 = try sm.receiveUpstreamBytes(Data("220 2.0.0 Go ahead\r\n".utf8))
        #expect(a3 == [.upgradeToTLS(initialServerGreeting: Data("220-mail.example.com ESMTP\r\n220 Ready\r\n".utf8))])
        #expect(sm.isUpgraded)
    }

    @Test("SMTP STARTTLS fails cleanly when server does not advertise STARTTLS")
    func smtpStartTLSNotAdvertised() throws {
        var sm = STARTTLSStateMachine(protocol: .smtp)
        _ = try sm.receiveUpstreamBytes(Data("220 mail.example.com ESMTP\r\n".utf8))
        #expect(throws: STARTTLSError.startTLSNotAdvertised(protocol: .smtp)) {
            _ = try sm.receiveUpstreamBytes(Data("250-mail.example.com\r\n250 PIPELINING\r\n".utf8))
        }
    }

    @Test("IMAP CAPABILITY and STARTTLS negotiation")
    func imapStartTLSFlow() throws {
        var sm = STARTTLSStateMachine(protocol: .imap)

        let a1 = try sm.receiveUpstreamBytes(Data("* OK [CAPABILITY IMAP4rev1 STARTTLS] Dovecot ready.\r\n".utf8))
        #expect(a1 == [.sendToUpstream(Data("A000 CAPABILITY\r\n".utf8))])

        let a2 = try sm.receiveUpstreamBytes(Data("* CAPABILITY IMAP4rev1 STARTTLS AUTH=PLAIN\r\nA000 OK Capability completed.\r\n".utf8))
        #expect(a2 == [.sendToUpstream(Data("A001 STARTTLS\r\n".utf8))])

        // What the server could do before the encryption is left out (RFC 9051 section 6.2.1).
        let a3 = try sm.receiveUpstreamBytes(Data("A001 OK Begin TLS negotiation now.\r\n".utf8))
        #expect(a3 == [.upgradeToTLS(initialServerGreeting: Data("* OK Dovecot ready.\r\n".utf8))])
        #expect(sm.isUpgraded)
    }

    @Test("POP3 STLS negotiation")
    func pop3STLSFlow() throws {
        var sm = STARTTLSStateMachine(protocol: .pop3)

        let a1 = try sm.receiveUpstreamBytes(Data("+OK Dovecot ready.\r\n".utf8))
        #expect(a1 == [.sendToUpstream(Data("STLS\r\n".utf8))])

        let a2 = try sm.receiveUpstreamBytes(Data("+OK Begin TLS negotiation now.\r\n".utf8))
        #expect(a2 == [.upgradeToTLS(initialServerGreeting: Data("+OK Dovecot ready.\r\n".utf8))])
        #expect(sm.isUpgraded)
    }

    @Test("Forward rule CLI spec parsing and presets")
    func forwardRuleParsingAndPresets() {
        let irc = TLSBridgeForwardRule.parse(spec: "6667:irc.libera.chat:6697")
        #expect(irc?.localPort == 6667)
        #expect(irc?.remoteHost == "irc.libera.chat")
        #expect(irc?.remotePort == 6697)
        #expect(irc?.startTLS == STARTTLSProtocol.none)

        let smtp = TLSBridgeForwardRule.parse(spec: "1587:smtp.example.com:587:smtp")
        #expect(smtp?.startTLS == .smtp)

        let imap = TLSBridgeForwardRule.parse(spec: "1143:imap.example.com:143:imap")
        #expect(imap?.startTLS == .imap)

        let pop = TLSBridgeForwardRule.parse(spec: "1110:pop.example.com:110:pop3")
        #expect(pop?.startTLS == .pop3)

        #expect(TLSBridgeForwardRule.parse(spec: "bad-spec") == nil)
        #expect(TLSBridgeForwardRule.parse(spec: "1587:host:587:bogus") == nil)
        #expect(TLSBridgePreset.allCases.count == 6)
    }

    @Test("Connection log ring buffer evicts oldest entries at capacity")
    func logRingBufferEviction() {
        let buf = RetroProxyLogBuffer(capacity: 3)
        for i in 1...5 {
            buf.append(kind: .httpProxy, clientAddress: "127.0.0.1", summary: "req-\(i)", status: "200 OK")
        }
        let entries = buf.snapshot()
        #expect(entries.count == 3)
        #expect(entries.map(\.summary) == ["req-3", "req-4", "req-5"])
    }
}

// MARK: - 5. End-to-End Local Loopback Tests (HTTP Proxy & TLS Bridge)

#if !os(WASI)

/// Embedded self-signed EC P-256 test certificate & private key for localhost loopback TLS tests.
enum LoopbackTestCerts {
    static let certificatePEM = """
    -----BEGIN CERTIFICATE-----
    MIIBeTCCASCgAwIBAgIUEsPvFln/1l4PMV1INEvd/3lqOG8wCgYIKoZIzj0EAwIw
    FDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIyNTIwNDYwMVoYDzIwNTQwNTEy
    MjA0NjAxWjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjOPQIBBggqhkjO
    PQMBBwNCAAQbd577ZOcP4RQAuzqblx14Lmqf2+cvp4PViudN1S2t8gSbqJJn1P+6
    qisSGR3FYqgr86tMAgj2ynF6ee4Jv3lJo04wTDAdBgNVHQ4EFgQUXb3EGFiPb0Lj
    lD4qZrjOMdLYBA4wDwYDVR0TAQH/BAUwAwEB/zAaBgNVHREEEzARgglsb2NhbGhv
    c3SHBH8AAAEwCgYIKoZIzj0EAwIDRwAwRAIgev3aoo43D5I7Lz9ShN+NV3GLT+/6
    igdA+QyfWLvSNvwCID6DzEi0tfXK1bu2B+9IAzfatdtdA4e+ht6o4RZwEPBw
    -----END CERTIFICATE-----
    """

    static let privateKeyPEM = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgxWYMBSoCRywJyQxw
    k/vA9/m0XzF5mbloxRp7VG98yBShRANCAAQbd577ZOcP4RQAuzqblx14Lmqf2+cv
    p4PViudN1S2t8gSbqJJn1P+6qisSGR3FYqgr86tMAgj2ynF6ee4Jv3lJ
    -----END PRIVATE KEY-----
    """

    static func makeServerSSLContext() throws -> NIOSSLContext {
        let certs = try NIOSSLCertificate.fromPEMBytes([UInt8](certificatePEM.utf8))
        let key = try NIOSSLPrivateKey(bytes: [UInt8](privateKeyPEM.utf8), format: .pem)
        let config = TLSConfiguration.makeServerConfiguration(
            certificateChain: certs.map { .certificate($0) },
            privateKey: .privateKey(key)
        )
        return try NIOSSLContext(configuration: config)
    }
}

/// Helper to send a raw TCP request and collect all response bytes until EOF.
private func sendRawTCPRequest(
    host: String = "127.0.0.1",
    port: UInt16,
    payload: Data,
    group: any EventLoopGroup
) async throws -> Data {
    let promise = group.next().makePromise(of: Data.self)
    final class Collector: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer
        let payload: Data
        let promise: EventLoopPromise<Data>
        var received = Data()
        var done = false

        init(payload: Data, promise: EventLoopPromise<Data>) {
            self.payload = payload
            self.promise = promise
        }

        func channelActive(context: ChannelHandlerContext) {
            var buf = context.channel.allocator.buffer(capacity: payload.count)
            buf.writeBytes(payload)
            context.writeAndFlush(wrapOutboundOut(buf), promise: nil)
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var buf = unwrapInboundIn(data)
            if let bytes = buf.readBytes(length: buf.readableBytes) {
                received.append(contentsOf: bytes)
            }
        }

        func channelInactive(context: ChannelHandlerContext) {
            if !done {
                done = true
                promise.succeed(received)
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            if !done {
                done = true
                promise.fail(error)
            }
            context.close(promise: nil)
        }
    }

    let channel = try await ClientBootstrap(group: group)
        .channelInitializer { ch in
            ch.pipeline.addHandler(Collector(payload: payload, promise: promise))
        }
        .connect(host: host, port: Int(port))
        .get()

    // Long enough for a busy machine: the proxy and all tests share its few threads.
    let timeout = channel.eventLoop.scheduleTask(in: .seconds(60)) {
        promise.fail(RetroProxyServerError.upstreamTimeout)
        channel.close(promise: nil)
    }
    defer {
        timeout.cancel()
        channel.close(promise: nil)
    }
    return try await promise.futureResult.get()
}

/// Minimal local HTTP/HTTPS mock server on ephemeral port 0.
private final class LocalMockHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private let responder: @Sendable (HTTPRequest) -> Data
    private var buffer = Data()
    private var responded = false

    init(responder: @escaping @Sendable (HTTPRequest) -> Data) {
        self.responder = responder
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !responded else { return }
        var buf = unwrapInboundIn(data)
        if let bytes = buf.readBytes(length: buf.readableBytes) {
            buffer.append(contentsOf: bytes)
        }
        if let parsed = try? HTTPWireParser.parseRequest(from: buffer) {
            responded = true
            let rawResponse = responder(parsed.request)
            let ch = context.channel
            var out = ch.allocator.buffer(capacity: rawResponse.count)
            out.writeBytes(rawResponse)
            context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in
                ch.close(promise: nil)
            }
        }
    }
}

@Suite("End-to-End Loopback HTTP Proxy & TLS Bridge Tests")
struct LoopbackIntegrationTests {
    @Test("HTTP Proxy de-chunks, gunzips, downgrades links, simplifies Retro HTML, and routes Wayback over loopback")
    func loopbackHTTPProxyModes() async throws {
        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 2)

        let gzipPayload = Data(HTTPDecompressorTests.gzipBytes)
        let originServer = try await ServerBootstrap(group: elg)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.pipeline.addHandler(LocalMockHTTPHandler { req in
                    if req.target == "/gzip-chunked" {
                        // Send gzip body split into 2 HTTP/1.1 chunks!
                        let half = gzipPayload.count / 2
                        let c1 = gzipPayload.prefix(half)
                        let c2 = gzipPayload.dropFirst(half)
                        var raw = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
                        raw.append(Data("\(String(c1.count, radix: 16))\r\n".utf8))
                        raw.append(c1)
                        raw.append(Data("\r\n\(String(c2.count, radix: 16))\r\n".utf8))
                        raw.append(c2)
                        raw.append(Data("\r\n0\r\n\r\n".utf8))
                        return raw
                    }
                    if req.target == "/modern" {
                        let html = "<html><head><title>Test</title><script>bad()</script><style>body{}</style></head><body><a href=\"https://secure.example.com/page\">Go</a></body></html>"
                        return Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(html.utf8.count)\r\n\r\n\(html)".utf8)
                    }
                    if req.target.hasPrefix("/web/19991231id_/") {
                        let html = "<html><body>Archived 1999! <a href=\"https://web.archive.org/web/19991231id_/http://classic.test/next\">Next</a></body></html>"
                        return Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(html.utf8.count)\r\n\r\n\(html)".utf8)
                    }
                    return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nNot Found".utf8)
                })
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let originPort = UInt16(try #require(originServer.localAddress?.port))

        // Start RetroHTTPProxyServer on ephemeral port 0
        let proxyConfig = RetroHTTPProxyConfiguration(
            bindHost: "127.0.0.1",
            port: 0,
            transformMode: .passthrough,
            upgradeHTTPToHTTPS: false,
            waybackDate: "19991231",
            waybackBaseURL: "http://127.0.0.1:\(originPort)",
            allowLocalDestinations: true
        )
        let proxy = RetroHTTPProxyServer(configuration: proxyConfig)
        let proxyPort = try await proxy.start()

        do {
            // 1. Gzip + chunked -> uncompressed HTTP/1.0 with Content-Length
            let req1 = Data("GET http://127.0.0.1:\(originPort)/gzip-chunked HTTP/1.0\r\n\r\n".utf8)
            let rawResp1 = try await sendRawTCPRequest(port: proxyPort, payload: req1, group: elg)
            let resp1 = try #require(try HTTPWireParser.parseResponse(from: rawResp1, eofReached: true))
            #expect(resp1.version == "HTTP/1.0")
            #expect(resp1.statusCode == 200)
            #expect(resp1.headerValue(named: "Transfer-Encoding") == nil)
            #expect(resp1.headerValue(named: "Content-Encoding") == nil)
            #expect(resp1.body == HTTPDecompressorTests.expectedSample)

            // 2. Retro / Readability mode strips <script>/<style> and rewrites https:// -> http://
            var retroCfg = proxyConfig
            retroCfg.transformMode = .retro
            try await proxy.updateConfiguration(retroCfg)
            let req2 = Data("GET http://127.0.0.1:\(originPort)/modern HTTP/1.0\r\n\r\n".utf8)
            let rawResp2 = try await sendRawTCPRequest(port: proxyPort, payload: req2, group: elg)
            let resp2 = try #require(try HTTPWireParser.parseResponse(from: rawResp2, eofReached: true))
            let body2 = String(decoding: resp2.body, as: UTF8.self)
            #expect(!body2.contains("<script>"))
            #expect(!body2.contains("<style>"))
            #expect(body2.contains("href=\"http://secure.example.com/page\""))

            // 3. Wayback Machine Date-Pinning routes to /web/19991231id_/ and unwraps archive links
            var wbCfg = proxyConfig
            wbCfg.transformMode = .wayback
            try await proxy.updateConfiguration(wbCfg)
            let req3 = Data("GET http://classic.test/index.html HTTP/1.0\r\n\r\n".utf8)
            let rawResp3 = try await sendRawTCPRequest(port: proxyPort, payload: req3, group: elg)
            let resp3 = try #require(try HTTPWireParser.parseResponse(from: rawResp3, eofReached: true))
            let body3 = String(decoding: resp3.body, as: UTF8.self)
            #expect(body3.contains("Archived 1999!"))
            #expect(body3.contains("href=\"http://classic.test/next\""))

            let stats = await proxy.stats()
            #expect(stats.totalRequests == 3)
            #expect(proxy.logBuffer.snapshot().count == 3)
        } catch {
            await proxy.stop()
            try? await originServer.close().get()
            try? await elg.shutdownGracefully()
            throw error
        }

        await proxy.stop()
        try? await originServer.close().get()
        try? await elg.shutdownGracefully()
    }

    @Test("HTTP Proxy terminates upstream TLS 1.2/1.3 and serves plaintext HTTP/1.0 downstream")
    func loopbackHTTPProxyUpstreamTLS() async throws {
        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 2)

        let sslContext = try LoopbackTestCerts.makeServerSSLContext()
        let tlsOrigin = try await ServerBootstrap(group: elg)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    try ch.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: sslContext))
                    try ch.pipeline.syncOperations.addHandler(LocalMockHTTPHandler { _ in
                        let html = "<html><body><h1>Over Modern TLS!</h1><a href=\"https://127.0.0.1/more\">More</a></body></html>"
                        return Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nLocation: https://127.0.0.1/other\r\nContent-Length: \(html.utf8.count)\r\n\r\n\(html)".utf8)
                    })
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let tlsPort = UInt16(try #require(tlsOrigin.localAddress?.port))

        let proxy = RetroHTTPProxyServer(
            configuration: RetroHTTPProxyConfiguration(
                bindHost: "127.0.0.1",
                port: 0,
                transformMode: .passthrough,
                upgradeHTTPToHTTPS: false,
                allowInsecureUpstreamTLS: true,
                allowLocalDestinations: true
            )
        )
        let proxyPort = try await proxy.start()

        do {
            let req = Data("GET https://127.0.0.1:\(tlsPort)/hello HTTP/1.0\r\n\r\n".utf8)
            let rawResp = try await sendRawTCPRequest(port: proxyPort, payload: req, group: elg)
            let resp = try #require(try HTTPWireParser.parseResponse(from: rawResp, eofReached: true))
            #expect(resp.statusCode == 200)
            #expect(resp.headerValue(named: "Location") == "http://127.0.0.1/other")
            let body = String(decoding: resp.body, as: UTF8.self)
            #expect(body.contains("Over Modern TLS!"))
            #expect(body.contains("href=\"http://127.0.0.1/more\""))

            // Verify explicit non-80 TLS port (`https://127.0.0.1:<tlsPort>`) downgraded via HTML
            // is automatically re-upgraded back to HTTPS on a follow-up plaintext `http://127.0.0.1:<tlsPort>` request!
            await proxy.rememberHTTPSAuthority(HTTPSAuthorityKey(host: "127.0.0.1", port: tlsPort))
            let followupReq = Data("GET http://127.0.0.1:\(tlsPort)/followup HTTP/1.0\r\n\r\n".utf8)
            let followupRaw = try await sendRawTCPRequest(port: proxyPort, payload: followupReq, group: elg)
            let followupResp = try #require(try HTTPWireParser.parseResponse(from: followupRaw, eofReached: true))
            #expect(followupResp.statusCode == 200)
            #expect(String(decoding: followupResp.body, as: UTF8.self).contains("Over Modern TLS!"))

            // Verify corrupt Content-Encoding: gzip throws instead of forwarding corrupt bytes
            let corruptUpstream = HTTPResponse(
                statusCode: 200,
                headers: [("Content-Encoding", "gzip"), ("Content-Type", "text/html")],
                body: Data([0x00, 0x01, 0x02, 0x03])
            )
            #expect(throws: HTTPDecompressionError.invalidHeader) {
                _ = try RetroHTTPProxyServer.transformResponse(
                    corruptUpstream,
                    originalEndpoint: HTTPTargetEndpoint(scheme: "http", host: "example.com", port: 80, pathAndQuery: "/"),
                    clientHTTPVersion: "HTTP/1.0",
                    isHeadRequest: false,
                    configuration: RetroHTTPProxyConfiguration()
                )
            }
        } catch {
            await proxy.stop()
            try? await tlsOrigin.close().get()
            try? await elg.shutdownGracefully()
            throw error
        }

        await proxy.stop()
        try? await tlsOrigin.close().get()
        try? await elg.shutdownGracefully()
    }

    @Test("End-to-end loopback plain HTTP local origin runs Retro HTML5 stripping, entity decoding, SVG->GIF, and PNG->GIF/JPEG")
    func loopbackPlainHTTPLocalOriginRetroTransforms() async throws {
        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 2)

        let hnSVGBytes = Data("""
        <svg height="18" viewBox="0 0 18 18" width="18" xmlns="http://www.w3.org/2000/svg">
          <path d="m0 0h18v18h-18z" fill="#f60"/>
          <path d="m1 1h16v16h-16z" fill="none" stroke="#fff"/>
          <path d="m8.33 10.22-3.43-6.22h1.68l2.42 4.65 2.42-4.65h1.68l-3.43 6.22v3.78h-1.34z" fill="#fff"/>
        </svg>
        """.utf8)

        #if canImport(ImageIO) && canImport(CoreGraphics)
        let badgePNGBytes: Data = try {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
            let ctx = try #require(CGContext(
                data: nil,
                width: 48,
                height: 48,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ))
            ctx.setFillColor(red: 1.0, green: 0.4, blue: 0.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
            let img = try #require(ctx.makeImage())
            let out = NSMutableData()
            let dest = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, img, nil)
            #expect(CGImageDestinationFinalize(dest))
            return out as Data
        }()
        #else
        let badgePNGBytes = Data()
        #endif

        let localOrigin = try await ServerBootstrap(group: elg)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.pipeline.addHandler(LocalMockHTTPHandler { req in
                    if req.target == "/" {
                        let html = """
                        <!DOCTYPE html>
                        <html>
                        <head>
                          <title>AfterTalk Retro Proxy HTML5 Test</title>
                          <script>throw new Error("should be stripped");</script>
                          <style>body { display: grid; }</style>
                        </head>
                        <body>
                          <header><h1>Show HN &ndash; esphome &#x2F; lvgl</h1></header>
                          <main>
                            <p>London&#x27;s &ldquo;quotes&rdquo; &mdash; A &amp; B</p>
                            <img src="/badge.png" alt="Badge">
                            <img src="/y18.svg" alt="HN">
                            <script>const modern = () => fetch('/boom');</script>
                          </main>
                        </body>
                        </html>
                        """
                        return Data("HTTP/1.1 200 OK\r\nContent-type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\n\r\n\(html)".utf8)
                    }
                    if req.target == "/y18.svg" {
                        var raw = Data("HTTP/1.1 200 OK\r\nContent-Type: image/svg+xml; charset=utf-8\r\nContent-Length: \(hnSVGBytes.count)\r\n\r\n".utf8)
                        raw.append(hnSVGBytes)
                        return raw
                    }
                    if req.target == "/badge.png" && !badgePNGBytes.isEmpty {
                        var raw = Data("HTTP/1.1 200 OK\r\nContent-type: image/png\r\nContent-Length: \(badgePNGBytes.count)\r\n\r\n".utf8)
                        raw.append(badgePNGBytes)
                        return raw
                    }
                    return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\nNot Found".utf8)
                })
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let originPort = UInt16(try #require(localOrigin.localAddress?.port))

        let proxy = RetroHTTPProxyServer(
            configuration: RetroHTTPProxyConfiguration(
                bindHost: "127.0.0.1",
                port: 0,
                transformMode: .retro,
                upgradeHTTPToHTTPS: true,
                transcodeModernImages: true,
                allowLocalDestinations: true
            )
        )
        let proxyPort = try await proxy.start()

        do {
            // 1. Plain HTTP local HTML5 origin: strips <script>/<style> and decodes HN entities cleanly.
            let htmlReq = Data("GET http://127.0.0.1:\(originPort)/ HTTP/1.0\r\n\r\n".utf8)
            let htmlRaw = try await sendRawTCPRequest(port: proxyPort, payload: htmlReq, group: elg)
            let htmlResp = try #require(try HTTPWireParser.parseResponse(from: htmlRaw, eofReached: true))
            #expect(htmlResp.statusCode == 200)
            #expect(htmlResp.headerValue(named: "Content-Type") == "text/html; charset=iso-8859-1")
            let body = String(decoding: htmlResp.body, as: UTF8.self)
            #expect(!body.contains("<script"))
            #expect(!body.contains("<style"))
            #expect(!body.contains("should be stripped"))
            #expect(!body.contains("fetch('/boom')"))
            #expect(body.contains("Show HN - esphome / lvgl"))
            #expect(body.contains("London's \"quotes\" -- A &amp; B"))
            #expect(!body.contains("&#x"))
            #expect(!body.contains("x2F;"))
            #expect(!body.contains("x27;"))
            #expect(!body.contains("&ndash"))
            #expect(!body.contains("&mdash"))

            // 2. Plain HTTP local SVG logo (`y18.svg`): transcoded to valid GIF89a!
            let svgReq = Data("GET http://127.0.0.1:\(originPort)/y18.svg HTTP/1.0\r\n\r\n".utf8)
            let svgRaw = try await sendRawTCPRequest(port: proxyPort, payload: svgReq, group: elg)
            let svgResp = try #require(try HTTPWireParser.parseResponse(from: svgRaw, eofReached: true))
            #expect(svgResp.statusCode == 200)
            #expect(svgResp.headerValue(named: "Content-Type") == "image/gif")
            let loopSVGHeader = String(decoding: svgResp.body.prefix(6), as: UTF8.self)
            #expect(loopSVGHeader == "GIF87a" || loopSVGHeader == "GIF89a")
            #expect(svgResp.body.last == 0x3B)

            #if canImport(ImageIO) && canImport(CoreGraphics)
            // 3. Plain HTTP local PNG (`/badge.png`): transcoded to baseline JPEG!
            let pngReq = Data("GET http://127.0.0.1:\(originPort)/badge.png HTTP/1.0\r\n\r\n".utf8)
            let pngRaw = try await sendRawTCPRequest(port: proxyPort, payload: pngReq, group: elg)
            let pngResp = try #require(try HTTPWireParser.parseResponse(from: pngRaw, eofReached: true))
            #expect(pngResp.statusCode == 200)
            #expect(pngResp.headerValue(named: "Content-Type") == "image/jpeg")
            #expect(pngResp.body.count > 4)
            #expect(pngResp.body[0] == 0xFF && pngResp.body[1] == 0xD8)
            #endif
        } catch {
            await proxy.stop()
            try? await localOrigin.close().get()
            try? await elg.shutdownGracefully()
            throw error
        }

        await proxy.stop()
        try? await localOrigin.close().get()
        try? await elg.shutdownGracefully()
    }

    @Test("TLS Bridge forwards plaintext TCP to implicit TLS server over loopback")
    func loopbackImplicitTLSBridge() async throws {
        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 2)

        final class TLSEchoHandler: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            typealias OutboundOut = ByteBuffer
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var buf = unwrapInboundIn(data)
                let text = buf.readString(length: buf.readableBytes) ?? ""
                let reply = "TLS-ECHO:\(text)"
                let ch = context.channel
                var out = ch.allocator.buffer(capacity: reply.utf8.count)
                out.writeString(reply)
                context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in
                    ch.close(promise: nil)
                }
            }
        }

        let sslContext = try LoopbackTestCerts.makeServerSSLContext()
        let tlsServer = try await ServerBootstrap(group: elg)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.eventLoop.makeCompletedFuture {
                    try ch.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: sslContext))
                    try ch.pipeline.syncOperations.addHandler(TLSEchoHandler())
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let remotePort = UInt16(try #require(tlsServer.localAddress?.port))

        let rule = TLSBridgeForwardRule(
            name: "Loopback IRC TLS",
            localHost: "127.0.0.1",
            localPort: 0,
            remoteHost: "127.0.0.1",
            remotePort: remotePort,
            startTLS: .none,
            enabled: true,
            allowInsecureTLS: true
        )
        let bridge = RetroTLSBridgeServer()
        let bound = try await bridge.start(rules: [rule])
        let localPort = try #require(bound[rule.id])

        do {
            let reply = try await sendRawTCPRequest(
                port: localPort,
                payload: Data("NICK ClassicMac\r\n".utf8),
                group: elg
            )
            #expect(String(decoding: reply, as: UTF8.self) == "TLS-ECHO:NICK ClassicMac\r\n")
        } catch {
            await bridge.stop()
            try? await tlsServer.close().get()
            try? await elg.shutdownGracefully()
            throw error
        }

        await bridge.stop()
        try? await tlsServer.close().get()
        try? await elg.shutdownGracefully()
    }

    @Test("TLS Bridge performs SMTP STARTTLS upgrade and replays server greeting to plaintext client")
    func loopbackSMTPStartTLSBridge() async throws {
        let elg = MultiThreadedEventLoopGroup(numberOfThreads: 2)

        let sslContext = try LoopbackTestCerts.makeServerSSLContext()

        final class MockSMTPStartTLSServerHandler: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            typealias OutboundOut = ByteBuffer

            let sslContext: NIOSSLContext
            var buffer = Data()
            var upgradedToTLS = false

            init(sslContext: NIOSSLContext) {
                self.sslContext = sslContext
            }

            func channelActive(context: ChannelHandlerContext) {
                writeString("220 retro-smtp.local ESMTP Ready\r\n", context: context)
            }

            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var buf = unwrapInboundIn(data)
                if let bytes = buf.readBytes(length: buf.readableBytes) {
                    buffer.append(contentsOf: bytes)
                }
                while let lf = buffer.firstIndex(of: 0x0A) {
                    let end = buffer.index(after: lf)
                    let line = String(decoding: buffer[..<end], as: UTF8.self)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                    buffer.removeSubrange(buffer.startIndex..<end)

                    let upper = line.uppercased()
                    if !upgradedToTLS {
                        if upper.hasPrefix("EHLO ") {
                            writeString("250-retro-smtp.local\r\n250 STARTTLS\r\n", context: context)
                        } else if upper == "STARTTLS" {
                            upgradedToTLS = true
                            let ch = context.channel
                            let ctx = sslContext
                            var out = ch.allocator.buffer(capacity: 32)
                            out.writeString("220 Ready to start TLS\r\n")
                            context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in
                                try? ch.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: ctx), position: .first)
                            }
                            return
                        }
                    } else {
                        if upper.hasPrefix("HELO ") || upper.hasPrefix("EHLO ") {
                            writeString("250 Hello over TLS!\r\n", context: context)
                        } else if upper == "QUIT" {
                            let ch = context.channel
                            var out = ch.allocator.buffer(capacity: 32)
                            out.writeString("221 Bye TLS\r\n")
                            context.writeAndFlush(wrapOutboundOut(out)).whenComplete { _ in
                                ch.close(promise: nil)
                            }
                            return
                        }
                    }
                }
            }

            private func writeString(_ s: String, context: ChannelHandlerContext) {
                var out = context.channel.allocator.buffer(capacity: s.utf8.count)
                out.writeString(s)
                context.writeAndFlush(wrapOutboundOut(out), promise: nil)
            }
        }

        let smtpServer = try await ServerBootstrap(group: elg)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { ch in
                ch.pipeline.addHandler(MockSMTPStartTLSServerHandler(sslContext: sslContext))
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let smtpPort = UInt16(try #require(smtpServer.localAddress?.port))

        let rule = TLSBridgeForwardRule(
            name: "Loopback SMTP STARTTLS",
            localHost: "127.0.0.1",
            localPort: 0,
            remoteHost: "127.0.0.1",
            remotePort: smtpPort,
            startTLS: .smtp,
            enabled: true,
            allowInsecureTLS: true
        )
        let bridge = RetroTLSBridgeServer()
        let bound = try await bridge.start(rules: [rule])
        let localPort = try #require(bound[rule.id])

        // Plaintext Classic Mac client (like Eudora): waits for 220 banner, then sends HELO + QUIT!
        let transcriptPromise = elg.next().makePromise(of: String.self)
        final class PlaintextSMTPClient: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            typealias OutboundOut = ByteBuffer

            let promise: EventLoopPromise<String>
            var transcript = ""
            var sentHelo = false
            var sentQuit = false
            var finished = false

            init(promise: EventLoopPromise<String>) {
                self.promise = promise
            }

            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                var buf = unwrapInboundIn(data)
                let chunk = buf.readString(length: buf.readableBytes) ?? ""
                transcript += chunk
                if !sentHelo && transcript.contains("220 retro-smtp.local") {
                    sentHelo = true
                    var out = context.channel.allocator.buffer(capacity: 32)
                    out.writeString("HELO eudora.mac\r\n")
                    context.writeAndFlush(wrapOutboundOut(out), promise: nil)
                } else if sentHelo && !sentQuit && transcript.contains("250 Hello over TLS!") {
                    sentQuit = true
                    var out = context.channel.allocator.buffer(capacity: 16)
                    out.writeString("QUIT\r\n")
                    context.writeAndFlush(wrapOutboundOut(out), promise: nil)
                }
            }

            func channelInactive(context: ChannelHandlerContext) {
                if !finished {
                    finished = true
                    promise.succeed(transcript)
                }
            }

            func errorCaught(context: ChannelHandlerContext, error: any Error) {
                if !finished {
                    finished = true
                    promise.fail(error)
                }
                context.close(promise: nil)
            }
        }

        let clientCh = try await ClientBootstrap(group: elg)
            .channelInitializer { ch in
                ch.pipeline.addHandler(PlaintextSMTPClient(promise: transcriptPromise))
            }
            .connect(host: "127.0.0.1", port: Int(localPort))
            .get()
        let timeout = clientCh.eventLoop.scheduleTask(in: .seconds(60)) {
            transcriptPromise.fail(RetroProxyServerError.upstreamTimeout)
            clientCh.close(promise: nil)
        }

        do {
            let transcript = try await transcriptPromise.futureResult.get()
            timeout.cancel()
            clientCh.close(promise: nil)
            #expect(transcript.contains("220 retro-smtp.local ESMTP Ready"))
            #expect(transcript.contains("250 Hello over TLS!"))
            #expect(transcript.contains("221 Bye TLS"))
        } catch {
            timeout.cancel()
            clientCh.close(promise: nil)
            await bridge.stop()
            try? await smtpServer.close().get()
            try? await elg.shutdownGracefully()
            throw error
        }

        await bridge.stop()
        try? await smtpServer.close().get()
        try? await elg.shutdownGracefully()
    }
}

#endif
