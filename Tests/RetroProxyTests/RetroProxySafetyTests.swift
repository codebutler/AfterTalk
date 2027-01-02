// RetroProxySafetyTests.swift
// RetroProxyTests
//
// Regression tests for hostile pages and clients: SVG numbers and nesting that used to stop the
// process, requests for the proxy itself or for this computer, CONNECT, and request framing.

import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Synchronization
import TestSupport
import Utilities
import SwiftSoup
import Testing
@testable import RetroProxy
#if !os(WASI)
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSL
#endif

@Suite("Retro Proxy: Hostile Documents")
struct RetroProxyHostileDocumentTests {
    @Test("Extreme and non-finite SVG numbers do not trap", arguments: [
        "<svg width='10' height='10'><rect width='5' height='5' fill='rgb(1e300,-1e300,1e999)'/></svg>",
        "<svg width='1e999' height='1e999'><rect width='5' height='5'/></svg>",
        "<svg width='1e-300' height='1e300'><rect width='5' height='5'/></svg>",
        "<svg viewBox='0 0 1e-300 1e300'><rect width='5' height='5'/></svg>",
        "<svg width='10' height='10'><path d='M-1e300 0 L1e300 5 L1e999 9 Z' stroke='red' stroke-width='1e300'/></svg>",
        "<svg width='10' height='10'><g transform='scale(1e200)'><g transform='scale(1e200)'><rect width='5' height='5' stroke='red'/></g></g></svg>",
        "<svg width='10' height='10'><path d='M0 0 A1e200 1e-200 1e300 1 1 5 5 Z'/></svg>",
        "<svg width='10' height='10' opacity='nan'><rect width='5' height='5' fill-opacity='inf'/></svg>",
    ])
    func extremeSVGNumbers(svg: String) {
        #expect(SVGRasterizer.rasterizeSoftwareToGIF(data: Data(svg.utf8))?.starts(with: Data("GIF89a".utf8)) == true)
    }

    @Test("Drawing work is bounded", .timeLimit(.minutes(5)))
    func boundedDrawing() async throws {
        try await onOwnThreads {
            let shape = "<path d='M0 0 L1024 1024' stroke='red' stroke-width='2000'/>"
            let svg = "<svg width='1024' height='1024'>" + String(repeating: shape, count: 2000) + "</svg>"
            let scene = try #require(SVGRasterizer.parseSVGDocument(data: Data(svg.utf8), maxWidth: 0))
            // Without a limit this is 2 billion pixel visits.
            #expect(SVGRasterizer.rasterizeSoftwareRGBA(scene: scene, maxRasterWork: 3_000_000).count == 1024 * 1024 * 4)
        }
    }

    @Test("Deeply nested SVG and HTML do not exhaust the stack", arguments: [500, 20_000])
    func deepNesting(depth: Int) async {
        // Beyond 512 open elements the parser gives up, which must also end well.
        let isParsed = depth <= 500
        let svg = "<svg width='10' height='10'>" + String(repeating: "<g>", count: depth) + "<rect width='5' height='5'/>"
            + String(repeating: "</g>", count: depth) + "</svg>"
        #expect(await onSmallStack { SVGRasterizer.rasterizeSoftwareToGIF(data: Data(svg.utf8)) != nil } == isParsed)
        let html = "<html><body>" + String(repeating: "<div>", count: depth) + "<!-- hidden -->text</body></html>"
        let retro = await onSmallStack { HTMLRewriter.simplifyHTMLForRetroBrowser(html, pageURL: "http://a/") }
        #expect(retro.contains("text"))
        #expect(retro.contains("hidden") == !isParsed)
        #expect(!retro.contains("<!--"))
    }

    @Test("An image keeps its shape in a box of another shape", arguments: [
        // A wide drawing in a square: 50 pixels of it are visible, in the middle, at the top or stretched.
        ("", 25, 75), ("preserveAspectRatio='xMidYMin'", 0, 50), ("preserveAspectRatio='xMaxYMax meet'", 50, 100),
        ("preserveAspectRatio='none'", 0, 100), ("preserveAspectRatio='xMidYMid slice'", 0, 100),
    ])
    func aspectRatio(attribute: String, top: Int, bottom: Int) throws {
        let svg = "<svg width='100' height='100' viewBox='0 0 200 100' \(attribute)><rect width='200' height='100' fill='red'/></svg>"
        let scene = try #require(SVGRasterizer.parseSVGDocument(data: Data(svg.utf8), maxWidth: 0))
        let pixels = SVGRasterizer.rasterizeSoftwareRGBA(scene: scene)
        let redRows = (0..<100).filter { row in
            let pixel = (row * 100 + 50) * 4
            return pixels[pixel] > 200 && pixels[pixel + 1] < 50 && pixels[pixel + 3] > 200
        }
        #expect(redRows == Array(top..<bottom))
    }

    @Test("Shapes keep their paint order")
    func paintOrder() throws {
        let svg = "<svg width='4' height='4'><g><rect width='4' height='4' fill='red'/></g><rect width='4' height='4' fill='blue'/></svg>"
        let scene = try #require(SVGRasterizer.parseSVGDocument(data: Data(svg.utf8), maxWidth: 0))
        #expect(scene.shapes.map { $0.fill?.b } == [0, 255])
    }
}

@Suite("Retro Proxy: Request Reader")
struct HTTPRequestReaderTests {
    @Test("Any segmentation gives the same request as parsing it whole", arguments: [1, 3, 7, 4096])
    func segmentation(size: Int) throws {
        for text in [
            "GET http://a/ HTTP/1.0\r\n\r\n",
            "GET http://a/ HTTP/1.0\n\n",
            "POST http://a/ HTTP/1.1\r\nContent-Length: 11\r\n\r\nhello world",
            "POST http://a/ HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
        ] {
            let wire = Data(text.utf8)
            var reader = HTTPRequestReader()
            var result: HTTPRequest?
            for start in stride(from: 0, to: wire.count, by: size) {
                #expect(result == nil)
                result = try reader.feed(wire[start..<min(wire.count, start + size)])
            }
            #expect(try result == HTTPWireParser.parseRequest(from: wire)?.request)
        }
    }

    @Test("A large body in small pieces takes time in proportion to its size", .timeLimit(.minutes(5)))
    func slowUpload() throws {
        var reader = HTTPRequestReader()
        _ = try reader.feed(Data("POST http://a/ HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        let piece = Data("c8\r\n".utf8) + Data(repeating: 0x41, count: 200) + Data("\r\n".utf8)
        // 8 MB; copying the whole body for each piece would move 160 GB.
        let start = ContinuousClock.now
        for _ in 0..<40_000 { #expect(try reader.feed(piece) == nil) }
        #expect(try reader.feed(Data("0\r\n\r\n".utf8))?.body.count == 8_000_000)
        #expect(ContinuousClock.now - start < .seconds(20))
    }

    @Test("An address without bytes belongs to no network")
    func emptyAddress() {
        #expect(!ProxyAddressRules.isPrivate([]) && !ProxyAddressRules.isNonRoutable([]))
    }

    @Test("The first empty line ends the headers, whichever line ending it uses")
    func mixedLineEndings() throws {
        let body = "a=1\r\n\r\nb"
        let wire = Data("POST http://a/ HTTP/1.0\nContent-Length: \(body.utf8.count)\n\n\(body)".utf8)
        let request = try #require(try HTTPWireParser.parseRequest(from: wire)?.request)
        #expect(request.body == Data(body.utf8))
        let mixed = Data("GET http://a/ HTTP/1.0\r\nX: 1\n\r\nrest".utf8)
        #expect(try HTTPWireParser.parseRequest(from: mixed)?.request.headerValue(named: "X") == "1")
    }

    /// Every page here took minutes to hours, or many gigabytes, before. Without optimization the limit is a few seconds away.
    @Test("No page keeps the proxy busy for long", .timeLimit(.minutes(15)), arguments: [
        "<title>", "<textarea>", "<noscript><a></noscript>", "<picture><source><img></picture>", "x<!---->", "<p><b>", "<noframes>x</noframes>",
    ])
    func repeatedTags(tags: String) async {
        await onOwnThreads {
            let page = String(repeating: tags, count: 2_000_000 / tags.utf8.count)
            #expect(!HTMLRewriter.rewriteHTMLForTLSDowngrade(HTMLParsingCost.limited(page, maxElements: 20_000)).isEmpty)
            #expect(!HTMLRewriter.simplifyHTMLForRetroBrowser(HTMLParsingCost.limited(page, maxElements: 20_000)).isEmpty)
        }
    }

    @Test("A small page that the parser makes huge is cut off, with a notice")
    func formattingBomb() async {
        await onOwnThreads {
            let bold = (0..<400).map { "<b id=\($0)>" }.joined()
            let page = "<body><p>\(bold)" + String(repeating: "<p>x", count: 2_000)
            // Each of the 2,000 paragraphs gets its own copy of the 400 elements.
            for result in [HTMLRewriter.rewriteHTMLForTLSDowngrade(page), HTMLRewriter.simplifyHTMLForRetroBrowser(page)] {
                #expect(result.contains("AfterTalk left out the rest of this page"))
                #expect(result.utf8.count < 6_000_000)
            }
            #expect(HTMLParsingCost.limited("<p>\(bold)</p>") == "<p>\(bold)</p>")
        }
    }

    @Test("Ordinary pages are far from the limit", arguments: [
        "<p>Some <b>bold</b> and <i>slanted</i> text with a <a href=/\u{FFFC}>link</a>.</p>",
        "<table><tr><td><font size=2 color=red>Cell</td><td><a name=n\u{FFFC}><b>Other</td></tr></table>",
        "<a href=/\u{FFFC}><svg viewBox='0 0 1 1'><title>Icon</title><path d='M0 0'/></svg> Name</a><script>if (a<b) c('<i id=\u{FFFC}>')</script>",
        "<noscript><style><!-- p { } --></style><img src=\u{FFFC}></noscript><i class=icon\u{FFFC}></i>",
        "<strong id=s\u{FFFC}><select><option>A<option>B</select></strong>",
        "<font id=f\u{FFFC}><table><tr><td><b id=b\u{FFFC}>Cell</b></td></tr></table></font>",
    ])
    func ordinaryPages(part: String) async {
        await onOwnThreads {
            let page = "<html><head><title>T</title></head><body>"
                + (0..<2_000).map { part.replacingOccurrences(of: "\u{FFFC}", with: "\($0)") }.joined() + "</body></html>"
            #expect(HTMLParsingCost.limited(page) == page)
        }
    }

    /// The parser repairs pages by rules that the estimate follows only roughly. So this compares the two on pages made of random tags.
    @Test("The estimate is not below what the parser makes")
    func parsingCost() async {
        let parts = [
            "<b id=%>", "<b>", "</b>", "<i x='</b>' id=%>", "</i>", "<a href=%>", "</a>", "<font size=%>", "</font>", "<p>", "</p>", "x",
            "<table>", "</table>", "<tr>", "<td>", "</td>", "<caption>", "</caption>", "<select>", "</select>", "<option>", "<svg>",
            "</svg>", "<svg/>", "<desc>", "<foreignObject>", "</foreignObject>", "<title>", "</title>", "<textarea>", "</textarea>", "<script>",
            "</script>", "</scriptx>", "<style>", "</style>", "<!--", "-->", "--!>", "<!-->", "<!x", "<!>", ">", "\"", "'", "<b x=\"", "<b x=a\"b>",
            "</b x='>'>", "<![CDATA[", "]]>", "<noscript>", "</noscript>", "<iframe>", "</iframe>", "<noframes>", "<object>", "</object>", "<div>",
            "</div>", "<h1>", "</h1>", "<nobr id=%>", "</nobr>", "<br>", "</br>", "<li>", "<form>", "</form>", "<body>", "<head>", "</head>",
            "<frameset>", "<math>", "</math>", "<mi>", "<template>", "</template>", "<", "<image>", "<button>",
        ]
        // On a thread of its own: the parser hands the first tag through several nested calls, which the address sanitizer makes
        // too large for Swift's shared threads.
        let tooLow = await onSmallStack {
            var random = SplitMix(state: 5)
            return (0..<1_500).compactMap { _ -> String? in
                let chosen = (0..<Int.random(in: 2...12, using: &random)).map { _ in parts.randomElement(using: &random)! }
                let start = (0..<Int.random(in: 1...40, using: &random)).map { _ in (Bool.random(using: &random) ? chosen : parts).randomElement(using: &random)! }
                let loop = (0..<Int.random(in: 1...4, using: &random)).map { _ in chosen.randomElement(using: &random)! }
                let page = (start + Array(repeating: loop, count: 40).joined()).enumerated()
                    .map { $1.replacingOccurrences(of: "%", with: "\($0)") }.joined()
                // Too deep for the parser
                guard let elements = try? SwiftSoup.parse(page).getAllElements().size() else { return nil }
                // The parser adds `<html>` and so on, and a row or body to some tables.
                return HTMLParsingCost.limited(page, maxElements: (elements - 20) / 2 - 1) != page || elements <= 22 ? nil : page
            }
        }
        #expect(tooLow == [])
    }

    private struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test("A drawing with very many curves or parts is not drawn whole")
    func manyCurves() async throws {
        try await onOwnThreads {
            let arcs = "<svg width='9' height='9'><path d='M0 0a" + String(repeating: "9 9 0 111 1 ", count: 50_000) + "'/></svg>"
            let scene = try #require(SVGRasterizer.parseSVGDocument(data: Data(arcs.utf8), maxWidth: 0))
            #expect(scene.shapes.map(\.segments.count).reduce(0, +) <= SVGRasterizer.maxPathSegments)
            let lines = "<svg width='9' height='9'>" + String(repeating: "<path d='M0 0\(String(repeating: "h1", count: 1_000))'/>", count: 300) + "</svg>"
            let many = try #require(SVGRasterizer.parseSVGDocument(data: Data(lines.utf8), maxWidth: 0))
            #expect(many.shapes.map(\.segments.count).reduce(0, +) == SVGRasterizer.maxPathSegments)
            let parts = "<svg>" + String(repeating: "<g/>", count: HTMLParsingCost.maxElements) + "</svg>"
            #expect(SVGRasterizer.parseSVGDocument(data: Data(parts.utf8), maxWidth: 0) == nil)
        }
    }

    @Test("An SVG file that is too large is passed on unchanged")
    func largeSVG() {
        let svg = Data("<svg width='1' height='1'><!--".utf8) + Data(repeating: 0x20, count: RetroImageTranscoder.maxSVGBytes) + Data("--></svg>".utf8)
        let result = RetroImageTranscoder.transcodeIfNeeded(data: svg, contentType: "image/svg+xml", maxWidth: 0)
        #expect(!result.wasTranscoded && result.data == svg)
    }

    @Test("Bytes behind the request are kept, and limits apply")
    func trailingAndLimits() throws {
        var reader = HTTPRequestReader()
        #expect(try reader.feed(Data("CONNECT a:443 HTTP/1.1\r\n\r\nEARLY".utf8))?.method == "CONNECT")
        #expect(reader.buffer == Data("EARLY".utf8))
        #expect(throws: HTTPParseError.self) {
            var reader = HTTPRequestReader()
            _ = try reader.feed(Data(repeating: 0x41, count: HTTPWireParser.maxHeaderBytes + 1))
        }
        #expect(throws: HTTPParseError.self) {
            var reader = HTTPRequestReader(maxBodyBytes: 10)
            _ = try reader.feed(Data("POST / HTTP/1.1\r\nContent-Length: 11\r\n\r\n".utf8))
        }
    }
}

#if !os(WASI)
@Suite("Retro Proxy: Access Control", .serialized)
struct RetroProxyAccessControlTests {
    /// Accepts connections, sends `greeting`, and records what arrives. Answers HTTP requests,
    /// or echoes `EARLY`, and closes.
    private final class Origin: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        final class Log: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func append(_ bytes: Data) { lock.withLock { data.append(bytes) } }
            var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
        }

        let greeting: String
        let page: String
        let log: Log
        init(greeting: String, page: String, log: Log) {
            self.greeting = greeting
            self.page = page
            self.log = log
        }

        func channelActive(context: ChannelHandlerContext) {
            if !greeting.isEmpty {
                context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: greeting)), promise: nil)
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = Data(unwrapInboundIn(data).readableBytesView)
            log.append(bytes)
            let request = String(decoding: bytes, as: UTF8.self).lowercased()
            let type = request.hasPrefix("get /file.zip") ? "application/zip"
                : request.hasPrefix("get /photo.jpg") ? "image/jpeg" : "text/html"
            // Any other range asks for the end of the page.
            let isStart = request.contains("range: bytes=0-")
            // Nobody recognizes the start of a compressed page.
            let part = isStart ? (request.contains("gzip") ? "compressed" : page[...]) : page.suffix(6)
            let typeLine = request.hasPrefix("get /untyped") || request.hasPrefix("get /pastuntyped") ? "" : request.hasPrefix("get /several") && !isStart
                ? "Content-Type: multipart/byteranges; boundary=x\r\n" : "Content-Type: \(type)\r\n"
            let isPastEnd = request.hasPrefix("get /past") && request.contains("\r\nrange:") && !isStart
            let reply = isPastEnd ? "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\n\r\n"
                : greeting.isEmpty && request.contains("\r\nrange:")
                ? "HTTP/1.1 206 Partial Content\r\n\(typeLine)Accept-Ranges: bytes\r\nContent-Range: bytes \(page.unicodeScalars.count - part.unicodeScalars.count)-\(page.unicodeScalars.count - 1)/\(page.unicodeScalars.count)\r\nContent-Length: \(part.unicodeScalars.count)\r\n\r\n\(part)"
                : greeting.isEmpty ? "HTTP/1.1 200 OK\r\n\(typeLine)Content-Length: \(page.unicodeScalars.count)\r\n\r\n\(page)" : "echo:" + String(decoding: bytes, as: UTF8.self)
            let channel = context.channel
            // One byte per character, so that a page can also be a picture.
            let replyBytes = ByteBuffer(bytes: reply.unicodeScalars.map { UInt8(exactly: $0.value) ?? 0x3F })
            context.writeAndFlush(wrapOutboundOut(replyBytes)).whenComplete { _ in channel.close(promise: nil) }
        }
    }

    private final class Collector: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let promise: EventLoopPromise<String>
        var received = ""
        init(promise: EventLoopPromise<String>) { self.promise = promise }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) { received += String(buffer: unwrapInboundIn(data)) }
        func channelInactive(context: ChannelHandlerContext) { promise.succeed(received) }
        func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
    }

    /// Starts an origin and a proxy, and passes a function that sends raw bytes to the proxy and
    /// returns everything it answers until it closes the connection.
    private func withProxy(
        greeting: String = "",
        page: String = "origin",
        allowLocal: Bool = false,
        limits: (UInt16) -> RetroHTTPProxyServer.Limits = { _ in .init() },
        connectPorts: (UInt16) -> Set<UInt16> = { _ in [443] },
        allowInsecureTLS: Bool = false,
        mode: RetroTransformMode = .passthrough,
        _ body: (_ proxy: RetroHTTPProxyServer, _ proxyPort: UInt16, _ originPort: UInt16, _ log: Origin.Log, _ send: (String) async throws -> String) async throws -> Void
    ) async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let log = Origin.Log()
        let origin = try await ServerBootstrap(group: group)
            .childChannelInitializer { $0.pipeline.addHandler(Origin(greeting: greeting, page: page, log: log)) }
            .bind(host: "127.0.0.1", port: 0).get()
        let originPort = UInt16(origin.localAddress!.port!)
        let proxy = RetroHTTPProxyServer(configuration: RetroHTTPProxyConfiguration(
            bindHost: "127.0.0.1", port: 0, transformMode: mode, allowInsecureUpstreamTLS: allowInsecureTLS,
            allowLocalDestinations: allowLocal, allowedConnectPorts: connectPorts(originPort)
        ), limits: limits(originPort))
        let proxyPort = try await proxy.start()
        do {
            try await body(proxy, proxyPort, originPort, log) { text in
                let promise = group.next().makePromise(of: String.self)
                let channel = try await ClientBootstrap(group: group)
                    .channelInitializer { $0.pipeline.addHandler(Collector(promise: promise)) }
                    .connect(host: "127.0.0.1", port: Int(proxyPort)).get()
                let timeout = channel.eventLoop.scheduleTask(in: .seconds(300)) { channel.close(promise: nil) }
                defer { timeout.cancel() }
                // Fails when the proxy has already answered; the answer is what counts.
                try? await channel.writeAndFlush(ByteBuffer(string: text)).get()
                return try await promise.futureResult.get()
            }
        } catch {
            await proxy.stop()
            try? await origin.close().get()
            throw error
        }
        await proxy.stop()
        try? await origin.close().get()
    }

    @Test("A browser that resumes a page gets the whole page, and one that resumes a file the rest of it")
    func resumedDownloads() async throws {
        try await withProxy(page: "<html><body><p>start of the page</p></body></html>", allowLocal: true) { _, _, originPort, _, send in
            func resume(_ path: String) async throws -> String {
                try await send("GET http://127.0.0.1:\(originPort)/\(path) HTTP/1.0\r\nRange: bytes=44-\r\n\r\n")
            }
            // Without a type the proxy has to look at the start of the file.
            for path in ["page.html", "untyped", "several", "past", "pastuntyped"] {
                let page = try await resume(path)
                #expect(page.contains(" 200 ") && page.contains("start of the page"), "\(path)")
                #expect(!page.lowercased().contains("content-range") && !page.lowercased().contains("accept-ranges: bytes"))
            }
            let file = try await resume("file.zip")
            #expect(file.contains(" 206 ") && file.hasSuffix("\r\n\r\n/html>"))
        }
    }

    /// Answers one connection per request, as `answer` says.
    private func withScripted(
        _ answer: @escaping @Sendable (String) -> String, _ body: (_ site: String, _ proxyPort: UInt16) async throws -> Void
    ) async throws {
        let site = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(Scripted(answer)) }
            .bind(host: "127.0.0.1", port: 0).get()
        let proxy = RetroHTTPProxyServer(configuration: RetroHTTPProxyConfiguration(
            bindHost: "127.0.0.1", port: 0, transformMode: .retro, allowLocalDestinations: true
        ))
        let port = try await proxy.start()
        try await body("http://127.0.0.1:\(site.localAddress!.port!)", port)
        await proxy.stop()
        try await site.close()
    }

    @Test("A download resumes uncompressed, and starts again when the server compresses it anyway")
    func resumedCompressedDownload() async throws {
        try await withScripted { request in
            let request = request.lowercased()
            let isPart = request.contains("\r\nrange:")
            #expect(request.contains("accept-encoding: \(isPart ? "identity" : "gzip, deflate")\r\n"))
            return isPart
                ? "HTTP/1.1 206 Partial Content\r\nContent-Type: application/zip\r\nContent-Encoding: gzip\r\nContent-Range: bytes 5-8/9\r\nContent-Length: 4\r\n\r\npart"
                : "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Length: 9\r\n\r\nwhole zip"
        } _: { site, port in
            let answer = try await get("\(site)/file.zip", headers: "Range: bytes=5-\r\n", through: port)
            #expect(answer.contains(" 200 ") && answer.hasSuffix("\r\n\r\nwhole zip"), "\(answer)")
        }
    }

    @Test("Files with an encoding that the proxy does not know arrive", arguments: ["x-compress", "compress", "none", "utf-8"])
    func unknownEncoding(name: String) async throws {
        try await withScripted { _ in
            "HTTP/1.0 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Encoding: \(name)\r\nContent-Length: 8\r\n\r\nthe file"
        } _: { site, port in
            let answer = try await get("\(site)/file.tar.Z", through: port)
            #expect(answer.contains(" 200 ") && answer.hasSuffix("\r\n\r\nthe file"), "\(answer)")
            // The browser has to know that it is packed.
            if name.hasSuffix("compress") { #expect(answer.lowercased().contains("content-encoding: \(name)\r\n")) }
        }
    }

    @Test("Cookies of a followed redirect go to the site as a browser would send them")
    func cookiesForNextRequest() throws {
        let plain = try #require(HTTPTargetEndpoint.parse(absoluteURL: "http://www.site.example/app/login?x=1"))
        var request = HTTPRequest(method: "GET", target: "/", version: "HTTP/1.0", headers: [("Cookie", "k=1; sid=old; gone=1")])
        let yesterday = Date().addingTimeInterval(-86_400).formatted(
            .verbatim("\(day: .twoDigits)-\(month: .abbreviated)-\(year: .defaultDigits)", locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt, calendar: .init(identifier: .gregorian))
        )
        request.takeCookies([
            "sid=site; Path=/; Domain=.site.example", "sid=app; Path=/app", "gone=; Expires=Fri, \(yesterday) 00:00:00 GMT",
            "later=1; Expires=Fri, 01 Jan 2100 00:00:00 GMT", "other=1; Domain=elsewhere.example", "side=1; Path=/ap",
        ], from: plain)
        #expect(request.headerValue(named: "Cookie") == "k=1; sid=app; later=1; sid=site")
        let root = try #require(HTTPTargetEndpoint.parse(absoluteURL: "http://site.example/login"))
        request.headers = []
        request.takeCookies([
            "a=1", "a=; Path=/; Max-Age=0", "b=1; Domain=.site.example", "b=2; Domain=site.example",
        ], from: root)
        #expect(request.headerValue(named: "Cookie") == "b=2")
        #expect(HTTPRequest.cookieDate("Sun, 06-Nov-94 08:49:37 GMT") == Date(timeIntervalSince1970: 784_111_777))

        #expect(plain.maySetCookie("a=secure") && !plain.maySetCookie("a=1; Secure") && !plain.maySetCookie("__Host-a=1"))
    }

    @Test("Cookies of a redirect that the proxy follows reach the browser")
    func cookiesOfFollowedRedirect() async throws {
        let sslContext = try LoopbackTestCerts.makeServerSSLContext()
        let secure = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: sslContext),
                        Scripted { request in
                            // The site wants its new cookie right away, and no old one of that name.
                            #expect(request.contains("\r\nCookie: c=3; a=1\r\n"), "\(request)")
                            return "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nSet-Cookie: b=2\r\nContent-Length: 2\r\n\r\nin"
                        },
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let securePort = UInt16(secure.localAddress!.port!)
        let plain = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(Scripted { _ in
                "HTTP/1.1 302 Found\r\nLocation: https://2130706433:\(securePort)/\r\nSet-Cookie: a=1; path=/\r\nSet-Cookie: d=4; Secure\r\n"
                    + "Set-Cookie: e=5; Path=/other\r\nSet-Cookie: old=; Expires=Thu, 01-Jan-1970 00:00:00 GMT\r\nContent-Length: 0\r\n\r\n"
            }) }
            .bind(host: "127.0.0.1", port: 0).get()
        let plainPort = UInt16(plain.localAddress!.port!)
        let proxy = RetroHTTPProxyServer(configuration: RetroHTTPProxyConfiguration(
            bindHost: "127.0.0.1", port: 0, allowInsecureUpstreamTLS: true, allowLocalDestinations: true
        ))
        let port = try await proxy.start()
        let answer = try await get("http://2130706433:\(plainPort)/", headers: "Cookie: a=0; c=3; old=1\r\n", through: port)
        #expect(answer.hasSuffix("\r\n\r\nin"), "\(answer)")
        let cookies = answer.split(separator: "\r\n").filter { $0.lowercased().hasPrefix("set-cookie:") }
        #expect(cookies.count == 4 && cookies[0].contains("a=1") && cookies[3].contains("b=2"), "\(cookies)")
        await proxy.stop()
        try await plain.close()
        try await secure.close()
    }

    /// Only macOS turns photos, so elsewhere each of them resumes.
    @Test("A browser that resumes a photo gets all of it if the proxy turns it or can't tell", arguments: [
        (orientation: UInt8(1), isCutOff: false), (6, false), (1, true),
    ])
    func resumedPhotos(orientation: UInt8, isCutOff: Bool) async throws {
        let tiff: [UInt8] = [0x4D, 0x4D, 0, 42, 0, 0, 0, 8, 0, 1, 1, 18, 0, 3, 0, 0, 0, 1, 0, orientation, 0, 0]
        let exif = Array("Exif\0\0".utf8) + tiff
        // A comment that is longer than the part the proxy reads, or the orientation
        let segment: [UInt8] = isCutOff ? [0xFF, 0xFE, 0xFF, 0xFF] : [0xFF, 0xE1, 0, UInt8(exif.count + 2)] + exif
        let photo = [0xFF, 0xD8] + segment + [0xFF, 0xDA, 0, 2] + Array("the end".utf8)
        let page = String(String.UnicodeScalarView(photo.map { Unicode.Scalar($0) }))
        try await withProxy(page: page, allowLocal: true, mode: .retro) { _, _, originPort, _, send in
            let answer = try await send("GET http://127.0.0.1:\(originPort)/photo.jpg HTTP/1.0\r\nRange: bytes=5-\r\n\r\n")
            let isWhole = RetroImageTranscoder.isPlatformTranscodingAvailable && (orientation != 1 || isCutOff)
            #expect(answer.contains(isWhole ? " 200 " : " 206 "))
        }
    }

    @Test("Services on this computer are refused under every spelling of the address")
    func localDestinationsRefused() async throws {
        try await withProxy { _, _, originPort, log, send in
            for host in ["127.0.0.1", "localhost", "[::ffff:127.0.0.1]", "2130706433", "0.0.0.0"] {
                let answer = try await send("GET http://\(host):\(originPort)/ HTTP/1.0\r\n\r\n")
                #expect(answer.contains(" 403 "), "\(host)")
            }
            #expect(log.text.isEmpty)
        }
    }

    @Test("Requests for the proxy itself get a status page instead of a loop")
    func selfRequest() async throws {
        for allowLocal in [false, true] {
            try await withProxy(allowLocal: allowLocal) { proxy, proxyPort, _, _, send in
                for request in [
                    "GET / HTTP/1.0\r\n\r\n",
                    "GET / HTTP/1.1\r\nHost: localhost:\(proxyPort)\r\n\r\n",
                    "GET http://127.0.0.1:\(proxyPort)/ HTTP/1.0\r\n\r\n",
                ] {
                    let answer = try await send(request)
                    #expect(answer.contains(" 200 ") && answer.contains("AfterTalk Retro Proxy"))
                }
                #expect(await proxy.stats().totalRequests == 3)
            }
        }
    }

    @Test("A request that comes back with the proxy's own Via header is refused")
    func viaLoop() async throws {
        try await withProxy(allowLocal: true) { _, _, originPort, log, send in
            _ = try await send("GET http://127.0.0.1:\(originPort)/ HTTP/1.0\r\n\r\n")
            let via = try #require(log.text.split(separator: "\r\n").first { $0.hasPrefix("Via: 1.0 aftertalk-") })
            let answer = try await send("GET http://127.0.0.1:\(originPort)/ HTTP/1.0\r\n\(via)\r\n\r\n")
            #expect(answer.contains(" 502 "))
            let second = try await send("GET http://127.0.0.1:\(originPort)/ HTTP/1.0\r\nVia: 1.0 other\r\n\r\n")
            #expect(second.contains("origin"))
        }
    }

    /// Answers each request with what `answer` returns, and closes.
    private final class Scripted: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        let answer: @Sendable (String) -> String
        init(_ answer: @escaping @Sendable (String) -> String) { self.answer = answer }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let channel = context.channel
            channel.writeAndFlush(ByteBuffer(string: answer(String(buffer: unwrapInboundIn(data)))))
                .whenComplete { _ in channel.close(promise: nil) }
        }
    }

    private func get(_ url: String, headers: String = "", through port: UInt16) async throws -> String {
        let promise = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: String.self)
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(Collector(promise: promise)) }
            .connect(host: "127.0.0.1", port: Int(port)).get()
        try await channel.writeAndFlush(ByteBuffer(string: "GET \(url) HTTP/1.0\r\n\(headers)\r\n"))
        return try await promise.futureResult.get()
    }

    @Test("An archived redirect to another address reaches the browser, one to another date does not")
    func archivedRedirects() async throws {
        @Sendable func host(in request: String) -> Substring {
            request.split(separator: "\r\n").first { $0.lowercased().hasPrefix("host: ") }?.dropFirst(6) ?? ""
        }
        let archive = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(Scripted { request in
                switch request.split(separator: " ")[1] {
                case "/web/19991231id_/http://site.example/dir":
                    // An absolute address with a fragment, which the browser needs too.
                    "HTTP/1.0 302 Found\r\nLocation: http://\(host(in: request))/web/19991231id_/http://site.example/dir/#part\r\nContent-Length: 0\r\n\r\n"
                case "/web/19991231id_/http://site.example/dir/":
                    "HTTP/1.0 302 Found\r\nLocation: /web/19990101id_/http://www.site.example:80/dir/\r\nContent-Length: 0\r\n\r\n"
                default:
                    "HTTP/1.0 200 OK\r\nContent-Type: text/html\r\n\r\n<html><body><a href=\"page.html\">p</a></body></html>"
                }
            }) }
            .bind(host: "127.0.0.1", port: 0).get()
        var configuration = RetroHTTPProxyConfiguration(bindHost: "127.0.0.1", port: 0, allowLocalDestinations: true)
        configuration.transformMode = .wayback
        configuration.waybackDate = "19991231"
        configuration.waybackBaseURL = "http://127.0.0.1:\(archive.localAddress!.port!)"
        let proxy = RetroHTTPProxyServer(configuration: configuration)
        let port = try await proxy.start()

        let redirect = try await get("http://site.example/dir", through: port)
        #expect(redirect.hasPrefix("HTTP/1.0 302"))
        #expect(redirect.contains("Location: http://site.example/dir/#part\r\n"))
        let page = try await get("http://site.example/dir/", through: port)
        #expect(page.hasPrefix("HTTP/1.0 200"))
        #expect(page.contains("page.html"))
        await proxy.stop()
        try await archive.close()
    }

    @Test("A site whose HTTPS port resets connections is fetched over HTTP")
    func resetHTTPSPort() async throws {
        let site = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(Scripted { request in
                "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\n\r\nplain site\(request.contains("secret") ? ", cookie" : "")"
            }) }
            .bind(host: "127.0.0.1", port: 0).get()
        let resetting = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            // Closing a connection with unread data resets it.
            .childChannelOption(ChannelOptions.autoRead, value: false)
            .childChannelInitializer { channel in
                // Long enough for the proxy's first bytes to arrive.
                channel.eventLoop.scheduleTask(in: .milliseconds(100)) { channel.close(promise: nil) }
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let httpPort = UInt16(site.localAddress!.port!)
        let proxy = RetroHTTPProxyServer(
            configuration: RetroHTTPProxyConfiguration(bindHost: "127.0.0.1", port: 0, allowLocalDestinations: true),
            limits: .init(httpPort: httpPort, httpsPort: UInt16(resetting.localAddress!.port!))
        )
        let port = try await proxy.start()
        let answer = try await get("http://2130706433:\(httpPort)/", headers: "Cookie: id=secret\r\n", through: port)
        #expect(answer.contains("plain site"))
        #expect(!answer.contains("cookie")) // An attacker may have reset the connection.
        await proxy.stop()
        try await site.close()
        try await resetting.close()
    }

    @Test("A link with https:// does not take away a site that works only over plain HTTP")
    func httpsLinkToPlainSite() async throws {
        let closed = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let closedPort = UInt16(closed.localAddress!.port!)
        try await closed.close().get()
        // The page's link names the site itself, as a "Secure login" link does. The origin closes a TLS connection.
        try await withProxy(
            page: "<a href=\"https://127.0.0.1:1/\">other</a>", allowLocal: true, limits: { .init(httpPort: $0, httpsPort: closedPort) }
        ) { proxy, _, originPort, log, send in
            await proxy.rememberHTTPSLink(to: HTTPSAuthorityKey(host: "127.0.0.1", port: originPort, formPath: "/"))
            // A form that a page sends with https:// stays secret.
            let form = try await send("POST http://127.0.0.1:\(originPort)/ HTTP/1.0\r\nContent-Length: 6\r\n\r\nsecret")
            #expect(form.contains(" 502 "))
            #expect(!log.text.contains("secret"))
            for _ in 0..<2 {
                let page = try await send("GET http://127.0.0.1:\(originPort)/ HTTP/1.0\r\n\r\n")
                #expect(page.contains("other"))
            }
            // Also after the proxy has learned that the site takes no HTTPS connections.
            let second = try await send("POST http://127.0.0.1:\(originPort)/ HTTP/1.0\r\nContent-Length: 6\r\n\r\nsecret")
            #expect(second.contains(" 502 "))
            #expect(!log.text.contains("secret"))
            // A form that was sent with http:// from the start still arrives.
            let feedback = try await send("POST http://127.0.0.1:\(originPort)/feedback HTTP/1.0\r\nContent-Length: 5\r\n\r\nhello")
            #expect(feedback.contains(" 200 "))
            #expect(log.text.contains("hello"))
        }
    }

    @Test("A form on an error page that came over HTTPS is never sent in the clear")
    func formOnSecureErrorPage() async throws {
        let sslContext = try LoopbackTestCerts.makeServerSSLContext()
        let page = "<form method=post action=/login><input name=p></form>"
        let secure = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: sslContext),
                        Scripted { _ in
                            "HTTP/1.1 403 Forbidden\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\n\r\n\(page)"
                        },
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let securePort = UInt16(secure.localAddress!.port!)
        try await withProxy(
            allowLocal: true, limits: { .init(httpPort: $0, httpsPort: securePort) }, allowInsecureTLS: true
        ) { _, _, originPort, log, send in
            let site = "http://2130706433:\(originPort)"
            #expect(try await send("GET \(site)/login HTTP/1.0\r\n\r\n").contains(" 403 "))
            try await secure.close().get()
            let login = try await send("POST \(site)/login HTTP/1.0\r\nContent-Length: 6\r\n\r\nsecret")
            #expect(login.contains(" 502 "))
            #expect(!log.text.contains("secret"))
        }
    }

    @Test("Many forms on one site do not make the proxy forget that they use HTTPS")
    func manyForms() async throws {
        let closed = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let closedPort = UInt16(closed.localAddress!.port!)
        try await closed.close().get()
        try await withProxy(
            allowLocal: true, limits: { .init(httpPort: $0, httpsPort: closedPort, rememberedForms: 4) }
        ) { proxy, _, originPort, log, send in
            await proxy.rememberHTTPSLink(to: HTTPSAuthorityKey(host: "127.0.0.1", port: originPort, formPath: "/login"))
            for index in 0..<20 {
                await proxy.rememberHTTPSLink(to: HTTPSAuthorityKey(host: "other.example", port: 80, formPath: "/\(index)"))
            }
            let login = try await send("POST http://127.0.0.1:\(originPort)/login HTTP/1.0\r\nContent-Length: 6\r\n\r\nsecret")
            #expect(login.contains(" 502 "))
            #expect(!log.text.contains("secret"))
        }
    }

    @Test("A host known to use HTTPS never gets the request in the clear")
    func noCleartextFallbackForHTTPSHost() async throws {
        try await withProxy(allowLocal: true) { proxy, _, originPort, log, send in
            await proxy.rememberHTTPSAuthority(HTTPSAuthorityKey(host: "127.0.0.1", port: originPort))
            let answer = try await send("GET http://127.0.0.1:\(originPort)/ HTTP/1.0\r\nCookie: secret\r\n\r\n")
            #expect(answer.contains(" 502 "))
            #expect(!log.text.contains("secret"))
        }
    }

    @Test("A cookie marked Secure comes back to the site over HTTPS, and never goes out in the clear")
    func secureCookies() async throws {
        let sslContext = try LoopbackTestCerts.makeServerSSLContext()
        let log = Origin.Log()
        let secure = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: sslContext),
                        Scripted { request in
                            log.append(Data(request.utf8))
                            return "HTTP/1.1 200 OK\r\nSet-Cookie: sid=TOP=SECRET; Path=/; secure; HttpOnly\r\nSet-Cookie: lang=en\r\nContent-Length: 2\r\n\r\nok"
                        },
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let securePort = UInt16(secure.localAddress!.port!)
        // The proxy knows that port 1080 of the host uses HTTPS. The origin in the clear is on another port of it.
        try await withProxy(
            allowLocal: true, limits: { _ in .init(httpPort: 1080, httpsPort: securePort) }, allowInsecureTLS: true
        ) { _, _, plainPort, plainLog, send in
            let answer = try await send("GET http://2130706433:1080/ HTTP/1.0\r\n\r\n")
            let cookies = answer.components(separatedBy: "\r\n").compactMap { line in
                line.hasPrefix("Set-Cookie: ") ? line.dropFirst(12).split(separator: ";").first.map(String.init) : nil
            }
            #expect(cookies.count == 2)
            #expect(!answer.lowercased().contains("; secure"))
            let header = "Cookie: \(cookies.joined(separator: "; "))\r\nReferer: http://2130706433:1080/reset?token=PRIVATE\r\n"
            _ = try await send("GET http://2130706433:1080/again HTTP/1.0\r\n\(header)\r\n")
            #expect(log.text.contains("Cookie: sid=TOP=SECRET; lang=en\r\n"))
            // What a script has copied from the cookie is what the site expects, too.
            let copied = cookies[0].dropFirst(4)
            let form = "token=\(copied)&again=\(copied)&end"
            _ = try await send("POST http://2130706433:1080/form?t=\(copied) HTTP/1.0\r\nX-Token: \(copied)\r\nContent-Length: \(form.utf8.count)\r\n\r\n\(form)")
            #expect(log.text.contains("POST /form?t=TOP=SECRET HTTP"))
            #expect(log.text.contains("X-Token: TOP=SECRET\r\n"))
            #expect(log.text.contains("token=TOP=SECRET&again=TOP=SECRET&end"))
            #expect(log.text.contains("Content-Length: 37\r\n"))
            #expect(!log.text.contains("aftertalk-https"))
            #expect(try await send("GET http://2130706433:\(plainPort)/x.gif HTTP/1.0\r\n\(header)\r\n").contains("origin"))
            #expect(plainLog.text.contains("Cookie: lang=en\r\n"))
            #expect(!plainLog.text.contains("SECRET"))
            #expect(!plainLog.text.lowercased().contains("referer"))
        }
        try await secure.close().get()
    }

    @Test("The log has no control characters from the browser or the site")
    func logText() async throws {
        let origin = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { $0.pipeline.addHandler(Scripted { _ in "HTTP/1.1 200 \u{1B}[2J\r\nContent-Length: 0\r\n\r\n" }) }
            .bind(host: "127.0.0.1", port: 0).get()
        try await withProxy(allowLocal: true) { proxy, port, _, _, _ in
            _ = try await get("http://127.0.0.1:\(origin.localAddress!.port!)/\u{1B}]0;owned\u{7}", through: port)
            let entry = try #require(proxy.logBuffer.snapshot().last)
            #expect(entry.summary.contains("^[]0;owned^G"))
            #expect(entry.status == "200 ^[[2J")
        }
        try await origin.close().get()
    }

    /// `2130706433` is 127.0.0.1 in a form that does not look local, so the proxy tries HTTPS
    /// first, as for a public host.
    @Test("After a failed certificate check the plain request carries no credentials")
    func tlsFallbackWithoutCredentials() async throws {
        let sslContext = try LoopbackTestCerts.makeServerSSLContext()
        let tlsLog = Origin.Log()
        let tlsOrigin = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: sslContext),
                        Origin(greeting: "", page: "secure", log: tlsLog),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let tlsPort = UInt16(tlsOrigin.localAddress!.port!)
        let closed = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let closedPort = UInt16(closed.localAddress!.port!)
        try await closed.close().get()

        func request(_ method: String, _ originPort: UInt16) -> String {
            "\(method) http://2130706433:\(originPort)/ HTTP/1.0\r\nCookie: secret\r\nAuthorization: Basic secret\r\n\r\n"
        }
        try await withProxy(allowLocal: true, limits: { .init(httpPort: $0, httpsPort: tlsPort) }) { _, _, originPort, log, send in
            let page = try await send(request("GET", originPort))
            #expect(page.contains("origin"))
            #expect(!log.text.contains("secret"))
            // The handshake failed before the form was sent, so it goes out once, in the clear as its page asked.
            let posted = try await send(request("POST", originPort))
            #expect(posted.contains("origin"))
            #expect(log.text.components(separatedBy: "POST").count == 2)
            #expect(!log.text.contains("secret"))
            #expect(!tlsLog.text.contains("POST"))
        }
        try await withProxy(allowLocal: true, limits: { .init(httpPort: $0, httpsPort: closedPort) }) { _, _, originPort, log, send in
            // Without an HTTPS connection nothing was sent yet, so any request goes out in the clear, once.
            let posted = try await send(request("POST", originPort))
            #expect(posted.contains("origin"))
            #expect(log.text.components(separatedBy: "POST").count == 2)
            #expect(log.text.contains("secret"))
            let page = try await send(request("GET", originPort))
            #expect(page.contains("origin"))
        }
        #expect(tlsLog.text.isEmpty)
        try await tlsOrigin.close().get()
    }

    @Test("A site that sends HTTPS visitors back to HTTP is fetched over HTTP instead of redirecting in circles")
    func redirectBackToHTTP() async throws {
        let sslContext = try LoopbackTestCerts.makeServerSSLContext()
        let group = MultiThreadedEventLoopGroup.singleton
        final class Redirect: ChannelInboundHandler, @unchecked Sendable {
            typealias InboundIn = ByteBuffer
            typealias OutboundOut = ByteBuffer
            let log: Origin.Log
            init(log: Origin.Log) { self.log = log }
            func channelRead(context: ChannelHandlerContext, data: NIOAny) {
                let request = String(buffer: unwrapInboundIn(data))
                log.append(Data(request.utf8))
                let host = request.split(separator: "\r\n").first { $0.hasPrefix("X-Origin: ") }?.dropFirst(10) ?? ""
                let path = request.split(separator: " ").dropFirst().first ?? "/"
                let reply = "HTTP/1.1 \(path == "/submit" ? 307 : 302) Moved\r\nLocation: http://\(host)\(path == "/submit" ? path : "/page")\r\nContent-Length: 0\r\n\r\n"
                let channel = context.channel
                context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: reply))).whenComplete { _ in channel.close(promise: nil) }
            }
        }
        let tlsLog = Origin.Log()
        let tlsOrigin = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: sslContext), Redirect(log: tlsLog),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let tlsPort = UInt16(tlsOrigin.localAddress!.port!)
        try await withProxy(
            allowLocal: true, limits: { .init(httpPort: $0, httpsPort: tlsPort) }, allowInsecureTLS: true
        ) { _, _, originPort, log, send in
            let host = "2130706433:\(originPort)"
            for _ in 0..<2 {
                let answer = try await send("GET http://\(host)/page HTTP/1.0\r\nX-Origin: \(host)\r\n\r\n")
                #expect(answer.contains(" 200 ") && answer.contains("origin"))
            }
            #expect(log.text.components(separatedBy: "GET /page").count == 3)
            // Only that page is known to be on HTTP. A form elsewhere on the site still goes out encrypted.
            _ = try await send("POST http://\(host)/login HTTP/1.0\r\nX-Origin: \(host)\r\nContent-Length: 0\r\n\r\n")
            #expect(!log.text.contains("POST"))
            #expect(tlsLog.text.contains("POST /login"))
            // A browser that is told to send its form again over HTTP gets through the second time.
            let form = "POST http://\(host)/submit HTTP/1.0\r\nX-Origin: \(host)\r\nContent-Length: 0\r\n\r\n"
            #expect(try await send(form).contains(" 307 "))
            #expect(!log.text.contains("POST"))
            #expect(try await send(form).contains(" 200 "))
            #expect(log.text.contains("POST /submit"))
        }
        // The second request went straight to HTTP.
        #expect(tlsLog.text.components(separatedBy: "GET /page").count == 2)
        try await tlsOrigin.close().get()
    }

    @Test("The TLS bridge's log tells whether the secure connection was made", .timeLimit(.minutes(1)), arguments: [true, false])
    func tlsBridgeLog(isTrusted: Bool) async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let sslContext = try LoopbackTestCerts.makeServerSSLContext()
        let server = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: sslContext),
                        Origin(greeting: "ready", page: "", log: .init()),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let rule = TLSBridgeForwardRule(
            name: "Mail", localHost: "127.0.0.1", localPort: 0, remoteHost: "127.0.0.1",
            remotePort: UInt16(server.localAddress!.port!), startTLS: .none, enabled: true, allowInsecureTLS: isTrusted
        )
        let bridge = RetroTLSBridgeServer()
        let port = try #require(await bridge.start(rules: [rule])[rule.id])
        let promise = group.next().makePromise(of: String.self)
        let client = try await ClientBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(Collector(promise: promise)) }
            .connect(host: "127.0.0.1", port: Int(port)).get()
        try? await client.writeAndFlush(ByteBuffer(string: "hello")).get()
        #expect(try await promise.futureResult.get().hasPrefix("ready") == isTrusted)
        await bridge.stop()
        try await server.close().get()
        let entries = bridge.logBuffer.snapshot()
        #expect(entries.contains { $0.status.contains("Connected") } == isTrusted, "\(entries.map(\.status))")
        #expect(entries.contains { $0.isError && $0.status.contains("TLS failed") } == !isTrusted, "\(entries.map(\.status))")
    }

    @Test("A server that never answers the TLS handshake does not hold the client", .timeLimit(.minutes(1)))
    func tlsBridgeHandshakeDeadline() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let server = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let rule = TLSBridgeForwardRule(
            name: "Mail", localHost: "127.0.0.1", localPort: 0, remoteHost: "127.0.0.1",
            remotePort: UInt16(server.localAddress!.port!), startTLS: .none, enabled: true, allowInsecureTLS: true
        )
        let bridge = RetroTLSBridgeServer(startTLSTimeoutSeconds: 1)
        let port = try #require(await bridge.start(rules: [rule])[rule.id])
        let promise = group.next().makePromise(of: String.self)
        _ = try await ClientBootstrap(group: group)
            .channelInitializer { $0.pipeline.addHandler(Collector(promise: promise)) }
            .connect(host: "127.0.0.1", port: Int(port)).get()
        #expect(try await promise.futureResult.get() == "")
        #expect(bridge.logBuffer.snapshot().contains { $0.isError && $0.status.contains("timed out") })
        await bridge.stop()
        try await server.close().get()
    }

    @Test("The TLS bridge limits its clients and closes silent connections", .timeLimit(.minutes(1)))
    func tlsBridgeLimits() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let sslContext = try LoopbackTestCerts.makeServerSSLContext()
        let server = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandlers([
                        NIOSSLServerHandler(context: sslContext),
                        Origin(greeting: "ready", page: "", log: .init()),
                    ])
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let rule = TLSBridgeForwardRule(
            name: "Test", localHost: "127.0.0.1", localPort: 0, remoteHost: "127.0.0.1",
            remotePort: UInt16(server.localAddress!.port!), startTLS: .none, enabled: true, allowInsecureTLS: true
        )
        let bridge = RetroTLSBridgeServer(clientConnections: 1, idleTimeout: .seconds(1))
        let port = try #require(await bridge.start(rules: [rule])[rule.id])
        func open() async throws -> EventLoopFuture<String> {
            let promise = group.next().makePromise(of: String.self)
            _ = try await ClientBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandler(Collector(promise: promise)) }
                .connect(host: "127.0.0.1", port: Int(port)).get()
            return promise.futureResult
        }
        let first = try await open()
        // Connections run on different event loops, so let the first one be counted.
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await open().get() == "")
        #expect(try await first.get() == "ready")
        await bridge.stop()
        try await server.close().get()
    }

    @Test("A TLS bridge that is stopped while it starts does not hang", .timeLimit(.minutes(1)))
    func tlsBridgeStoppedWhileStarting() async {
        let rule = TLSBridgeForwardRule(
            name: "Test", localPort: 0, remoteHost: "127.0.0.1", remotePort: 9, startTLS: .none
        )
        for attempt in 0..<300 {
            let bridge = RetroTLSBridgeServer()
            let start = Task { try await bridge.start(rules: [rule, rule]) }
            try? await Task.sleep(for: .microseconds(attempt % 30 * 20))
            await bridge.stop()
            _ = await start.result
            // The start can also come after the stop.
            await bridge.stop()
            #expect(await !bridge.isRunning)
        }
    }

    @Test("Rewriting a large page does not hold up the proxy")
    func transformationOffActor() async throws {
        let page = "<html><body>" + String(repeating: "<p><a href=\"https://example.test/\">x</a></p>", count: 40_000) + "</body></html>"
        // The thread sanitizer makes the rewriting take more than the usual 30 seconds.
        try await withProxy(page: page, allowLocal: true, limits: { _ in .init(conversion: .seconds(240)) }) { proxy, _, originPort, _, send in
            let finished = Origin.Log()
            async let longestWait: Duration = {
                var longest = Duration.zero
                while finished.text.isEmpty {
                    let start = ContinuousClock.now
                    _ = await proxy.stats()
                    longest = max(longest, ContinuousClock.now - start)
                    try? await Task.sleep(for: .milliseconds(5))
                }
                return longest
            }()
            let start = ContinuousClock.now
            let answer = try await send("GET http://127.0.0.1:\(originPort)/ HTTP/1.0\r\n\r\n")
            let total = ContinuousClock.now - start
            finished.append(Data("done".utf8))
            #expect(answer.contains("http://example.test/"))
            // On the actor, one call would wait for the whole rewriting, nearly all of `total`.
            let longest = await longestWait
            #expect(longest < total / 2, "waited \(longest) of \(total)")
        }
    }

    @Test("Connections over the limit are refused until one closes, and silent ones are closed")
    func connectionLimits() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        func open(_ port: UInt16, sending text: String) async throws -> (any Channel, EventLoopFuture<String>) {
            let promise = group.next().makePromise(of: String.self)
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandler(Collector(promise: promise)) }
                .connect(host: "127.0.0.1", port: Int(port)).get()
            try await channel.writeAndFlush(ByteBuffer(string: text)).get()
            return (channel, promise.futureResult)
        }
        /// Asks until a connection is free again; the proxy notices a close a moment later.
        func servedAgain(_ send: (String) async throws -> String) async throws -> Bool {
            for _ in 0..<500 {
                if try await send("GET / HTTP/1.0\r\n\r\n").contains(" 200 ") { return true }
                try await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        try await withProxy(limits: { _ in .init(clientConnections: 1) }) { proxy, proxyPort, _, _, send in
            let (held, _) = try await open(proxyPort, sending: "GET ")
            // Connections run on different event loops, so wait until the held one is counted.
            for _ in 0..<500 where await proxy.stats().activeConnections == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try await send("GET / HTTP/1.0\r\n\r\n").contains(" 503 "))
            try await held.close().get()
            #expect(try await servedAgain(send))
        }
        try await withProxy(limits: { _ in .init(clientIdle: .milliseconds(300)) }) { _, proxyPort, _, _, _ in
            let (_, silent) = try await open(proxyPort, sending: "GET ")
            #expect(try await silent.get().isEmpty)
        }
        // The origin's greeting shows that the tunnel was open before it was closed for silence.
        try await withProxy(
            greeting: "220 ready\r\n", allowLocal: true, limits: { _ in .init(tunnelIdle: .milliseconds(300)) }, connectPorts: { [$0] }
        ) { _, proxyPort, originPort, _, _ in
            let (_, tunnel) = try await open(proxyPort, sending: "CONNECT 127.0.0.1:\(originPort) HTTP/1.0\r\n\r\n")
            #expect(try await tunnel.get().hasSuffix("220 ready\r\n"))
        }
    }

    /// Starts an answer that never ends, and counts the connections that are open.
    private final class EndlessOrigin: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        let open: Mutex<Int>
        init() { open = Mutex(0) }
        func channelActive(context: ChannelHandlerContext) { open.withLock { $0 += 1 } }
        func channelInactive(context: ChannelHandlerContext) { open.withLock { $0 -= 1 } }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            context.channel.writeAndFlush(ByteBuffer(string: "HTTP/1.1 200 OK\r\nContent-Length: 9999\r\n\r\nstart"), promise: nil)
        }
    }

    @Test("When the browser closes the connection, the download ends and the connection is free again", .timeLimit(.minutes(1)))
    func closedClientEndsDownload() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let handler = EndlessOrigin()
        let origin = try await ServerBootstrap(group: group)
            .childChannelInitializer { $0.pipeline.addHandler(handler) }
            .bind(host: "127.0.0.1", port: 0).get()
        func wait(for count: Int) async throws {
            while handler.open.withLock({ $0 }) != count { try await Task.sleep(for: .milliseconds(5)) }
        }
        try await withProxy(allowLocal: true, limits: { _ in .init(clientConnections: 1) }) { proxy, proxyPort, _, _, _ in
            for round in 0..<3 {
                let client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: Int(proxyPort)).get()
                try await client.writeAndFlush(
                    ByteBuffer(string: "GET http://127.0.0.1:\(origin.localAddress!.port!)/\(round) HTTP/1.0\r\n\r\n")
                ).get()
                try await wait(for: 1)
                try await client.close().get()
                try await wait(for: 0)
                while await proxy.stats().activeConnections > 0 { try await Task.sleep(for: .milliseconds(5)) }
            }
            #expect(proxy.logBuffer.snapshot().allSatisfy { !$0.isError })
        }
        try await origin.close().get()
    }

    @Test("A page with many forms inside each other is converted quickly")
    func nestedForms() throws {
        let field = "<input name=_charset_ type=hidden>"
        let page = String(repeating: "<form><div></form>", count: 200) + String(repeating: field, count: 2000)
        let start = ContinuousClock.now
        let result = HTMLRewriter.rewriteHTMLForTLSDowngrade(page, normalizeCharsetToUTF8: true, formCharset: "gbk")
        // About a second here. Selecting the fields of each form took minutes.
        #expect(start.duration(to: .now) < .seconds(20))
        // The fields belong to the innermost form.
        #expect(result.components(separatedBy: "gbk from-utf8 _charset_").count == 2)
    }

    @Test("Converting stops when the time is up, or when the browser has gone")
    func conversionLimit() async throws {
        #expect(throws: WorkLimit.Stopped.self) {
            try WorkLimit(.zero).run { HTMLRewriter.simplifyHTMLForRetroBrowser("<p>a</p>") }
        }
        let cancelled = WorkLimit(.seconds(60))
        #expect(try cancelled.run { HTMLRewriter.simplifyHTMLForRetroBrowser("<p>a</p>") }.contains("<p>a</p>"))
        cancelled.cancel()
        #expect(throws: WorkLimit.Stopped.self) { try cancelled.run { } }

        // Cancelled while it runs, so that only the checks inside the conversion can notice.
        let svg = Data("<svg width='9' height='9'><rect width='9' height='9'/></svg>".utf8)
        for convert in [
            { _ = HTMLRewriter.rewriteCSSForTLSDowngrade("a { color: red }") },
            { _ = SVGRasterizer.rasterizeToGIF(data: svg) },
        ] {
            let work = WorkLimit(.seconds(60))
            #expect(throws: WorkLimit.Stopped.self) {
                try work.run {
                    work.cancel()
                    convert()
                }
            }
        }

        try await withProxy(page: "<p>a</p>", allowLocal: true, limits: { _ in .init(conversion: .zero) }) { _, _, port, _, send in
            let answer = try await send("GET http://127.0.0.1:\(port)/ HTTP/1.0\r\n\r\n")
            #expect(answer.contains(" 502 ") && answer.contains("takes too long to convert"), "\(answer)")
        }
    }

    @Test("A body compressed many times, or in very many pieces, is refused")
    func manyCompressionLayers() throws {
        // An empty gzip member (RFC 1952 section 2.3) with an empty fixed block (RFC 1951 section 3.2.6)
        let empty = Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3, 3, 0] + [UInt8](repeating: 0, count: 8))
        #expect(try HTTPDecompressor.decompress(empty + empty, contentEncoding: "gzip").isEmpty)
        #expect(throws: HTTPDecompressionError.tooManyLayers) {
            try HTTPDecompressor.decompress(empty, contentEncoding: "gzip, gzip, identity, gzip")
        }
        let members = Data((0...HTTPDecompressor.maxMembers).flatMap { _ in empty })
        #expect(throws: HTTPDecompressionError.tooManyLayers) { try HTTPDecompressor.gunzip(members) }
    }

#if os(Linux)
    /// A full queue of waiting connections makes Linux ignore new ones, like a server that does not answer.
    @Test("When the browser closes while the proxy still connects, the connection is free again", .timeLimit(.minutes(1)), arguments: ["GET http://%/", "CONNECT %"])
    func closedClientEndsConnecting(request: String) async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        let origin = try await ServerBootstrap(group: group)
            .serverChannelOption(.backlog, value: 1)
            .serverChannelOption(.autoRead, value: false)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = origin.localAddress!.port!
        var waiting: [any Channel] = []
        while let channel = try? await ClientBootstrap(group: group).connectTimeout(.milliseconds(500))
            .connect(host: "127.0.0.1", port: port).get() {
            waiting.append(channel)
            try #require(waiting.count < 50)
        }
        try await withProxy(
            allowLocal: true, limits: { _ in .init(clientConnections: 1) }, connectPorts: { _ in [UInt16(port)] }
        ) { proxy, proxyPort, _, _, _ in
            let client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: Int(proxyPort)).get()
            let line = request.replacingOccurrences(of: "%", with: "127.0.0.1:\(port)")
            try await client.writeAndFlush(ByteBuffer(string: "\(line) HTTP/1.0\r\n\r\n")).get()
            try await Task.sleep(for: .milliseconds(300))
            #expect(await proxy.stats().activeConnections == 1)
            try await client.close().get()
            let closed = ContinuousClock.now
            while await proxy.stats().activeConnections > 0 { try await Task.sleep(for: .milliseconds(5)) }
            // Both kinds of connection give up by themselves only after 15 seconds or more.
            #expect(closed.duration(to: .now) < .seconds(8))
            #expect(proxy.logBuffer.snapshot().allSatisfy { !$0.isError })
        }
        for channel in waiting { try await channel.close().get() }
        try await origin.close().get()
    }
#endif

    @Test("A client that is still sending when it is refused gets the whole answer")
    func refusalSurvivesUnreadRequest() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        try await withProxy(limits: { _ in .init(clientConnections: 1) }) { proxy, proxyPort, _, _, _ in
            let held = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: Int(proxyPort)).get()
            for _ in 0..<500 where await proxy.stats().activeConnections == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            // The refusal is on its way before the request is sent.
            let (answer, end) = try await PlainSocketClient.exchange(port: proxyPort, request: "GET / HTTP/1.0\r\n\r\n")
            #expect(answer.contains("too many open connections"))
            #expect(end == 0, "The connection must end normally, not with a reset")
            try await held.close().get()
        }
        // A client that never closes is disconnected.
        try await withProxy(limits: { _ in .init(clientConnections: 1, lingeringClose: .milliseconds(200)) }) { proxy, proxyPort, _, _, _ in
            let promise = group.next().makePromise(of: String.self)
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { $0.pipeline.addHandler(Collector(promise: promise)) }
                .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .connect(host: "127.0.0.1", port: Int(proxyPort)).get()
            try await channel.writeAndFlush(ByteBuffer(string: "GET / HTTP/1.0\r\n\r\n")).get()
            var closed = false
            for _ in 0..<500 where !closed {
                try await Task.sleep(for: .milliseconds(10))
                let stats = await proxy.stats()
                closed = stats.totalRequests > 0 && stats.activeConnections == 0
            }
            #expect(closed)
            try? await channel.close().get()
        }
    }

    @Test("CONNECT reaches only allowed ports and no service on this computer")
    func connectRestrictions() async throws {
        try await withProxy(allowLocal: true) { _, _, originPort, log, send in
            let answer = try await send("CONNECT 127.0.0.1:\(originPort) HTTP/1.0\r\n\r\n")
            #expect(answer.contains(" 403 "))
            #expect(log.text.isEmpty)
        }
        try await withProxy(connectPorts: { [$0] }) { _, _, originPort, log, send in
            let second = try await send("CONNECT localhost:\(originPort) HTTP/1.0\r\n\r\n")
            #expect(second.contains(" 403 "))
            #expect(log.text.isEmpty)
        }
    }

    @Test("A CONNECT tunnel keeps the server's greeting and the client's early bytes")
    func connectKeepsEarlyBytes() async throws {
        try await withProxy(greeting: "220 ready\r\n", allowLocal: true, connectPorts: { [$0] }) { _, _, originPort, _, send in
            for _ in 0..<20 {
                let answer = try await send("CONNECT 127.0.0.1:\(originPort) HTTP/1.0\r\n\r\nEARLY")
                #expect(answer == "HTTP/1.0 200 Connection Established\r\n\r\n220 ready\r\necho:EARLY")
            }
        }
    }

    @Test("Only clients on local networks are served by default")
    func clientAddresses() throws {
        func isLocal(_ ip: String) throws -> Bool {
            ProxyAddressRules.isLocalClient(try SocketAddress(ipAddress: ip, port: 1))
        }
        for ip in ["127.0.0.1", "10.1.2.3", "172.31.0.1", "192.168.0.9", "169.254.3.4", "::1", "fe80::1", "fd00::1", "::ffff:10.0.0.1"] {
            #expect(try isLocal(ip), "\(ip)")
        }
        for ip in ["203.0.113.7", "172.32.0.1", "2001:db8::7", "::ffff:203.0.113.7"] {
            #expect(try !isLocal(ip), "\(ip)")
        }
    }
}
#endif

/// A blocking socket client. NIO closes its own side as soon as the server does, which hides whether
/// the connection was closed or reset.
private enum PlainSocketClient {
    /// Connects, waits, sends `request`, and reads to the end.
    /// - Returns: what was received, and how it ended: 0 normally, -1 with a reset.
    static func exchange(port: UInt16, request: String) async throws -> (answer: String, end: Int) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                #if canImport(Glibc)
                let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
                #else
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                #endif
                defer { _ = close(fd) }
                var address = sockaddr_in()
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.bigEndian
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                let connected = withUnsafePointer(to: &address) { pointer in
                    unsafe pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        unsafe connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard connected == 0 else {
                    continuation.resume(throwing: POSIXError(.ECONNREFUSED))
                    return
                }
                usleep(100_000)
                let bytes = Array(request.utf8)
                _ = unsafe send(fd, bytes, bytes.count, 0)
                usleep(100_000)
                var received = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                var end = 0
                // After a reset, Linux still ends `recv` with 0 and shows the reset only here.
                var socketError: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                _ = unsafe getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
                while true {
                    end = unsafe recv(fd, &buffer, buffer.count, 0)
                    guard end > 0 else { break }
                    received.append(contentsOf: buffer[..<end])
                }
                if socketError != 0 { end = -1 }
                continuation.resume(returning: (String(decoding: received, as: UTF8.self), end))
            }
        }
    }
}

@Suite("Responses that end early")
struct TruncatedResponseTests {
    private func finish(_ text: String) throws -> HTTPResponse? {
        var parser = IncrementalHTTPResponseParser()
        if let whole = try parser.feed(Data(text.utf8)) { return whole }
        return try parser.finishEOF()
    }

    @Test("A cut-off download is an error, not a finished file")
    func downloads() {
        for head in [
            "HTTP/1.1 200 OK\r\nContent-Type: application/x-stuffit\r\nContent-Length: 100\r\n\r\nSIT!",
            "HTTP/1.1 200 OK\r\nContent-Type: application/x-stuffit\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nSIT!\r\n",
            "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Encoding: gzip\r\nContent-Length: 100\r\n\r\nSIT!",
        ] {
            #expect(throws: HTTPParseError.self) { _ = try finish(head) }
        }
    }

    @Test("Part of a page is shown, and a body without a length ends with the connection")
    func pages() throws {
        #expect(try finish("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 100\r\n\r\n<p>Hi")?.body == Data("<p>Hi".utf8))
        #expect(try finish("HTTP/1.0 200 OK\r\nContent-Type: application/x-stuffit\r\n\r\nSIT!")?.body == Data("SIT!".utf8))
    }

    @Test("Old browsers get redirects that they know, unless that would lose a form", arguments: [
        ("GET", 307, 302), ("GET", 308, 301), ("HEAD", 308, 301), ("GET", 303, 303), ("POST", 307, 307), ("POST", 308, 308),
    ])
    func redirectsForOldBrowsers(method: String, code: Int, expected: Int) throws {
        let moved = HTTPResponse(statusCode: code, headers: [("Location", "http://example.com/new")])
        let answer = try BrowserProxyExchange.clientResponse(moved, mode: .passthrough, method: method)
        #expect(answer.statusCode == expected)
        #expect(answer.reasonPhrase == HTTPResponse.defaultReasonPhrase(for: expected))
    }

    @Test("An address with spaces is completed instead of cut off", arguments: [
        ("GET /my old file.html HTTP/1.0", "/my%20old%20file.html"), ("GET /a%20b HTTP/1.0", "/a%20b"), ("GET /a", "/a"),
    ])
    func spacesInAddress(line: String, target: String) throws {
        let parsed = try #require(try HTTPWireParser.parseRequest(from: Data("\(line)\r\n\r\n".utf8)))
        #expect(parsed.request.target == target)
        #expect(parsed.request.version == "HTTP/1.0")
    }

    @Test("When a server ends TLS without saying so, what it sent before still arrives")
    func uncleanShutdown() throws {
        /// A slow Mac: what is written to it takes until `release()`.
        final class SlowWriter: ChannelOutboundHandler {
            typealias OutboundIn = ByteBuffer
            var waiting: [(NIOAny, EventLoopPromise<Void>?)] = []
            func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
                waiting.append((data, promise))
            }
            func release(context: ChannelHandlerContext) {
                for (data, promise) in waiting { context.write(data, promise: promise) }
                context.flush()
            }
        }
        let writer = SlowWriter()
        let mac = EmbeddedChannel(handler: writer)
        try mac.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
        let server = EmbeddedChannel(handler: ProxyByteRelayHandler(peer: mac))
        try server.writeInbound(ByteBuffer(string: "last mail"))
        server.pipeline.fireErrorCaught(NIOSSLError.uncleanShutdown)
        mac.embeddedEventLoop.run()
        #expect(mac.isActive)
        writer.release(context: try mac.pipeline.syncOperations.context(handler: writer))
        mac.embeddedEventLoop.run()
        #expect(try mac.readOutbound(as: ByteBuffer.self) == ByteBuffer(string: "last mail"))
        #expect(!mac.isActive)
    }
}
