// TimbuktuDrawingTests.swift
// TimbuktuProtocolTests
//
// Clipping, outlines and lines in the picture, and screenshots of a slow Mac.

import Foundation
import NIOCore
import NIOPosix
import TestSupport
import Testing
@testable import TimbuktuProtocol

private func be(_ v: Int16) -> [UInt8] { let u = UInt16(bitPattern: v); return [0x03, UInt8(u >> 8), UInt8(u & 255)] }

/// L-shaped region in 16x16: everything but the lower right quarter.
private func lRegion() -> [UInt8] {
    var out: [UInt8] = [40] + TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 16, dw: 16)
    var px: Int16 = 0, py: Int16 = 0
    func y(_ v: Int16) { out += be(v &- py); py = v }
    func x(_ v: Int16) { out += be(v &- px); px = v }
    y(0); x(0); x(16); x(0x7FFF)
    y(8); x(8); x(16); x(0x7FFF)
    y(16); x(0); x(8); x(0x7FFF)
    y(0x7FFF)
    return out
}
private let same = TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 0, dw: 0)

private func dec() throws -> TimbuktuQDPDecoder {
    let d = TimbuktuQDPDecoder(initialWidth: 16, initialHeight: 16, initialDepth: 8)
    _ = try d.feed(TimbuktuQDPEncoder.encodeStreamHeader(width: 16, height: 16, depth: 8, qdpVersion: 11))
    return d
}
private func rows(_ d: TimbuktuQDPDecoder) -> [String] {
    let f = d.snapshot()
    return (0..<16).map { y in String((0..<16).map { f.rgba[(y * 16 + $0) * 4] == 0 ? "#" : "." }) }
}
private func draw(_ p: [UInt8], _ d: TimbuktuQDPDecoder) throws { _ = try d.feed(Data(TimbuktuQDPEncoder.wrapChunk(payload: p))) }

private final class SlowStream: TimbuktuStreamTransport, @unchecked Sendable {
    let base: any TimbuktuStreamTransport; var left: Int; let pause: Duration
    init(_ b: any TimbuktuStreamTransport, _ n: Int, pause p: Duration) { base = b; left = n; pause = p }
    func send(_ data: Data) async throws { try await base.send(data) }
    func receive(maxBytes: Int) async throws -> Data? {
        if left > 0 {
            let d = try await base.receive(maxBytes: min(left, maxBytes)); left -= d?.count ?? 0
            if left == 0 { left = -1 }
            return d
        }
        if left == -1 { left = 0; try await Task.sleep(for: pause) }
        return try await base.receive(maxBytes: maxBytes)
    }
    func close() async { await base.close() }
}
private struct SlowHost: TimbuktuTransportProvider {
    let host: TimbuktuMockHost; let header: Int; var pause = Duration.milliseconds(700)
    var endpointDescription: String { "slow" }
    func sendTransaction(_ p: Data, timeout: Duration) async throws -> Data { try await host.sendTransaction(p, timeout: timeout) }
    func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
        SlowStream(try await host.openStream(port: port, timeout: timeout), header, pause: pause)
    }
}
/// The screens are 16 by 16 pixels, and `#` is black.
@Suite("Timbuktu drawing")
struct TimbuktuDrawingTests {
    private func line(from start: (v: Int16, h: Int16), by: (v: Int16, h: Int16)) -> [UInt8] {
        [0x36] + TimbuktuQDPEncoder.encodeAbsoluteDeltaPoint(v: start.v, h: start.h)
            + TimbuktuQDPEncoder.encodeAbsoluteDeltaPoint(v: by.v, h: by.h)
    }

    @Test("Only the visible region is painted, not its whole bounding box")
    func visibleRegion() throws {
        let decoder = try dec()
        try draw([0x09] + lRegion() + [0x46] + same, decoder)
        #expect(rows(decoder)[3] == "################")
        #expect(rows(decoder)[12] == "########........")
    }

    @Test("FrameRgn draws the outline, and PaintRgn fills the region")
    func regions() throws {
        let framed = try dec()
        try draw([0x4A] + lRegion(), framed)
        #expect(rows(framed)[3] == "#..............#")
        #expect(rows(framed)[12] == "#......#........")
        let painted = try dec()
        try draw([0x4B] + lRegion(), painted)
        #expect(rows(painted)[12] == "########........")
    }

    /// Draws `row` on all 16 rows, as a bitmap or as pixels with a color table of white and black.
    private func copyBits(_ row: [UInt8], mode: UInt16, hasColors: Bool, rect: [UInt8]) -> [UInt8] {
        let flags = mode << 10 | (hasColors ? 1 << 1 : 0)
        return [0x3E] + rect + [UInt8(flags >> 8), UInt8(flags & 255)] + (hasColors ? [1, 0, 255] : [])
            + (0..<16).flatMap { _ in [0] + row }
    }

    /// *Inside Macintosh: Imaging With QuickDraw*, Ch. 3, Table 3-1 and Ch. 4, "Transparent".
    @Test("A picture is combined with what is there as its mode says", arguments: [
        (0, "####....####...."), (1, "############...."), (2, "....########...."), (3, "....####........"),
        (4, "....####....####"), (5, "########....####"), (6, "####........####"), (7, "####............"),
        (36, "############...."),
    ], [false, true])
    func copyModes(mode: (number: UInt16, row: String), hasColors: Bool) throws {
        let decoder = try dec()
        try draw(copyBits(
            [0xFF, 0x00], mode: 0, hasColors: hasColors,
            rect: TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 16, dw: 16)
        ), decoder)
        #expect(rows(decoder)[5] == "########........")
        try draw(copyBits([0xF0, 0xF0], mode: mode.number, hasColors: hasColors, rect: same), decoder)
        #expect(rows(decoder)[5] == mode.row)
    }

    @Test("A line drawn twice with an XOR pen disappears")
    func xorLine() throws {
        let decoder = try dec()
        try draw([0x11, 10] + line(from: (-12, -16), by: (0, 15)), decoder)
        #expect(rows(decoder)[4] == "################")
        try draw(line(from: (0, -15), by: (0, 15)), decoder)
        #expect(rows(decoder)[4] == "................")
    }

    @Test("The pen's size is the thickness of a line")
    func thickLine() throws {
        let decoder = try dec()
        // Points are relative to the last one, which is at 16, 16 in the beginning: the pen is 3 by 3, and the
        // line goes from row 1, column 2 to column 12.
        try draw(
            [0x10] + TimbuktuQDPEncoder.encodeAbsoluteDeltaPoint(v: -13, h: -13)
                + line(from: (-2, -1), by: (0, 10)), decoder
        )
        #expect(rows(decoder).enumerated().filter { $0.element.contains("#") }.map(\.offset) == [1, 2, 3])
        #expect(rows(decoder)[2] == "..#############.")
    }

    @Test("A screenshot waits for the picture of a slow Mac")
    func slowScreenshot() async throws {
        let host = TimbuktuMockHost()
        let header = TimbuktuQDPEncoder.encodeStreamHeader(width: 64, height: 48, depth: 8).count + 5
        let frame = try await TimbuktuClient.captureScreenshot(
            provider: SlowHost(host: host, header: header), timeout: .seconds(30)
        )
        #expect(frame.hasPicture)
        #expect(frame.rgba.contains { $0 != 0xFF })
        await host.stop()
    }

    @Test("A Mac that needs more than 3 seconds to draw still gets time for its last updates")
    func settlesAfterSlowPicture() async throws {
        let host = TimbuktuMockHost()
        let header = TimbuktuQDPEncoder.encodeStreamHeader(width: 64, height: 48, depth: 8).count + 5
        let start = ContinuousClock.now
        let frame = try await TimbuktuClient.captureScreenshot(
            provider: SlowHost(host: host, header: header, pause: .milliseconds(3200)),
            timeout: .seconds(60), settleDuration: .milliseconds(900)
        )
        #expect(frame.isFullyDrawn)
        #expect(ContinuousClock.now - start >= .milliseconds(4100))
        await host.stop()
    }

    @Test("The screen's TCP connection opens")
    func tcpStream() async throws {
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(server.localAddress?.port)
        let stream = try await TimbuktuTCPIPTransportProvider(host: "127.0.0.1")
            .openStream(port: UInt16(port), timeout: .seconds(30))
        await stream.close()
        try await server.close().get()
    }

    @Test("A selection swaps the background with the highlight color and leaves the text alone")
    func highlight() throws {
        let decoder = try dec()
        func color(_ x: Int, _ y: Int) -> [UInt8] { Array(decoder.snapshot().rgba[((y * 16 + x) * 4)...].prefix(3)) }
        try draw([0x4B] + lRegion(), decoder)
        let (black, white) = (color(0, 0), color(12, 12))
        try draw([0x37, 35, 0x38, 0x48] + same, decoder)
        #expect(color(0, 0) == black)
        #expect(color(12, 12) != white && color(12, 12) != black)
        try draw([0x38, 0x48] + same, decoder)
        #expect(color(0, 0) == black && color(12, 12) == white)
        // Without the highlight bit it is a plain Invert.
        try draw([0x48] + same, decoder)
        #expect(color(0, 0) == white && color(12, 12) == black)
    }

    /// Fails to send, like a connection that is gone.
    private actor FailingStream: TimbuktuStreamTransport {
        struct Gone: Error {}
        let base: any TimbuktuStreamTransport
        private(set) var isClosed = false
        init(_ base: any TimbuktuStreamTransport) { self.base = base }
        func send(_ data: Data) async throws { throw Gone() }
        func receive(maxBytes: Int) async throws -> Data? { try await base.receive(maxBytes: maxBytes) }
        func close() async { isClosed = true; await base.close() }
    }
    private actor FailingHost: TimbuktuTransportProvider {
        let host = TimbuktuMockHost()
        private(set) var stream: FailingStream?
        nonisolated var endpointDescription: String { "failing" }
        func sendTransaction(_ p: Data, timeout: Duration) async throws -> Data {
            try await host.sendTransaction(p, timeout: timeout)
        }
        func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
            let stream = FailingStream(try await host.openStream(port: port, timeout: timeout))
            self.stream = stream
            return stream
        }
    }

    @Test("A connection that fails while the session opens is closed")
    func failedOpeningClosesStream() async throws {
        let host = FailingHost()
        await #expect(throws: FailingStream.Gone.self) { try await TimbuktuClient.openScreenSession(provider: host) }
        #expect(await host.stream?.isClosed == true)
        await host.host.stop()
    }

    /// *Imaging With QuickDraw*, Ch. 3, "Pattern modes": patCopy, patOr, patXor, patBic and their inversions.
    @Test("A 1-bit pattern follows the pen's mode on white and on black")
    func patternModes() throws {
        func paint(mode: UInt8, black: Bool) throws -> Set<Character> {
            let d = try dec()
            let whole = TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 16, dw: 16)
            // PaintRect or EraseRect, then PenPat (gray), PenMode and PaintRect.
            try draw([black ? 0x46 : 0x47] + whole + [0x22, 0x11, mode, 0x46] + same, d)
            return Set(rows(d).joined())
        }
        let mixed: Set<Character> = ["#", "."]
        #expect(try [8, 9, 10, 11].map { try paint(mode: $0, black: false) } == [mixed, mixed, mixed, ["."]])
        #expect(try [8, 9, 10, 11].map { try paint(mode: $0, black: true) } == [mixed, ["#"], mixed, mixed])
    }
}
