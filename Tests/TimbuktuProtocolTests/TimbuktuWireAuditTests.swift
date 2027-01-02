// TimbuktuWireAuditTests.swift
// Targeted regression tests for Timbuktu QDP decoder crashes, cursor cache hit desync, and wire bounds.

import Testing
import Foundation
import TestSupport
@testable import TimbuktuProtocol

@Suite("Timbuktu Protocol Wire Audit Regression Tests")
struct TimbuktuWireAuditTests {

    private func makeInitializedDecoder() throws -> TimbuktuQDPDecoder {
        let dec = TimbuktuQDPDecoder(initialWidth: 64, initialHeight: 64, initialDepth: 8)
        let hdr = TimbuktuQDPEncoder.encodeStreamHeader(width: 64, height: 64, depth: 8, qdpVersion: 11)
        _ = try dec.feed(Data(hdr))
        return dec
    }

    private func wrapOpcodeChunk(_ opcode: UInt8, payload: [UInt8]) -> Data {
        var bytes: [UInt8] = [opcode]
        bytes.append(UInt8((payload.count >> 8) & 0xFF))
        bytes.append(UInt8(payload.count & 0xFF))
        bytes.append(contentsOf: payload)
        return Data(bytes)
    }

    @Test("TimbuktuQDPDecoder rejects invalid wire bpp and negative staged bitmap dimensions without trapping")
    func qdpRejectsMalformedBppAndNegativeStagedDimensions() throws {
        // 1. 0x71 Start Staged Bitmap with invalid bpp=9 (used to trap UInt8((1 << 9) - 1))
        let dec1 = try makeInitializedDecoder()
        let badBpp71 = wrapOpcodeChunk(0x71, payload: [0x00, 0x01, 9, 0x00, 0x00, 0x08, 0x00, 0x01, 0x00])
        #expect(throws: TimbuktuError.self) {
            _ = try dec1.feed(badBpp71)
        }

        // 2. 0x71 with negative rowsInChunk = -1 (used to cause negative dstStart OOB crash on 0x72)
        let dec2 = try makeInitializedDecoder()
        let negRows71 = wrapOpcodeChunk(0x71, payload: [0xFF, 0xFF, 8, 0x00, 0x00, 0x08, 0x00, 0x04, 0x00])
        #expect(throws: TimbuktuError.self) {
            _ = try dec2.feed(negRows71)
        }

        // 3. 0x71 with negative bytesPerRow = -10, totalRows = -10 (positive product, negative row offsets)
        let dec3 = try makeInitializedDecoder()
        let negBpr71 = wrapOpcodeChunk(0x71, payload: [0x00, 0x01, 8, 0x00, 0xFF, 0xF6, 0xFF, 0xF6, 0x00])
        #expect(throws: TimbuktuError.self) {
            _ = try dec3.feed(negBpr71)
        }

        // 4. 0x77 wrapper containing 0x3E CopyBits with invalid 6-bit srcBpp = 24
        let dec4 = try makeInitializedDecoder()
        var copyBitsPayload: [UInt8] = [0x3E]
        copyBitsPayload.append(contentsOf: TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 4, dw: 4))
        copyBitsPayload.append(contentsOf: [0x00, 0x30]) // srcBpp = 24
        #expect(throws: TimbuktuError.self) {
            _ = try dec4.feed(Data(TimbuktuQDPEncoder.wrapChunk(payload: copyBitsPayload)))
        }

        // 5. 0x77 wrapper containing 0x39 Set Screen Dimensions with huge 32767x32767
        let dec5 = try makeInitializedDecoder()
        let hugeDimsPayload: [UInt8] = [0x39, 0x80, 0x7F, 0xFF, 0x80, 0x7F, 0xFF]
        #expect(throws: TimbuktuError.self) {
            _ = try dec5.feed(Data(TimbuktuQDPEncoder.wrapChunk(payload: hugeDimsPayload)))
        }
    }

    @Test("TimbuktuWire.encodeFontIntersect caps >32767 entries safely without Int16 overflow trap")
    func fontIntersectCapsAtInt16Max() {
        let oversized = Array(repeating: (fontID: Int16(1), clearMask0: UInt16(0xFFFF), clearMask1: UInt16(0xFFFF), clearMask2: UInt16(0xFFFF)), count: 33_000)
        let encoded = TimbuktuWire.encodeFontIntersect(entries: oversized)
        let count = Int16(bitPattern: (UInt16(encoded[2]) << 8) | UInt16(encoded[3]))
        #expect(count == Int16.max)
        #expect(encoded.count == 4 + Int(Int16.max) * 8)
    }

    @Test("A polygon sent in several chunks is drawn like one sent whole")
    func stagedPolygon() throws {
        // The corners of a square, each relative to the one before
        let start = TimbuktuQDPEncoder.encodeAbsoluteDeltaPoint(v: -54, h: -54)
            + TimbuktuQDPEncoder.encodeAbsoluteDeltaPoint(v: 0, h: 30)
        let rest = TimbuktuQDPEncoder.encodeAbsoluteDeltaPoint(v: 30, h: 0)
            + TimbuktuQDPEncoder.encodeAbsoluteDeltaPoint(v: 0, h: -30)
        let box = TimbuktuQDPEncoder.encodeDeltaRect(dt: 10, dl: 10, dh: 30, dw: 30)
        let size: UInt8 = 10 + 4 * 4
        let blank = try makeInitializedDecoder().snapshot().toPNG()

        for opcode: UInt8 in [0x5E, 0x5F] { // frame and paint
            let whole = try makeInitializedDecoder()
            _ = try whole.feed(Data(TimbuktuQDPEncoder.wrapChunk(payload: [opcode, size] + box + start + rest)))
            #expect(whole.snapshot().toPNG() != blank)

            let staged = try makeInitializedDecoder()
            _ = try staged.feed(wrapOpcodeChunk(0x75, payload: [size] + box + start))
            _ = try staged.feed(wrapOpcodeChunk(0x76, payload: rest))
            _ = try staged.feed(Data(TimbuktuQDPEncoder.wrapChunk(payload: [opcode, 0xFF, 0xFF, 0xFF])))
            #expect(staged.snapshot().toPNG() == whole.snapshot().toPNG())
        }
    }

    @Test("Numbers are only read from data that holds them")
    func shortNumbers() {
        #expect(TimbuktuWire.readU16BE(Data(), at: 0) == 0)
        #expect(TimbuktuWire.readU32BE(Data([1, 2, 3]), at: 0) == 0)
        #expect(TimbuktuWire.readU32BE(Data([0, 1, 2, 3, 4]).dropFirst(), at: 0) == 0x0102_0304)
    }

    @Test("Oversized session, staged-bitmap, and SaveBits dimensions stay bounded")
    func oversizedDimensionsStayBounded() throws {
        // The initial size comes from the host's session setup reply.
        let huge = TimbuktuQDPDecoder(initialWidth: 65_535, initialHeight: 65_535, initialDepth: 8)
        #expect(huge.width <= 8192 && huge.height <= 8192)
        #expect(huge.width * huge.height <= 16_777_216)

        // 0x71 with 32767 bytes per row and 32767 rows would allocate 1 GiB.
        let decoder = try makeInitializedDecoder()
        let staged = wrapOpcodeChunk(0x71, payload: [0x00, 0x01, 8, 0x00, 0x7F, 0xFF, 0x7F, 0xFF, 0x00])
        #expect(throws: TimbuktuError.self) { _ = try decoder.feed(staged) }

        // 0x65 SaveBits Push of a rectangle far larger than the 64x64 screen keeps only what is visible.
        let saver = try makeInitializedDecoder()
        let push = [0x65] + TimbuktuQDPEncoder.encodeDeltaRect(dt: -16_000, dl: -16_000, dh: 32_000, dw: 32_000)
        let started = ContinuousClock.now
        _ = try? saver.feed(Data(TimbuktuQDPEncoder.wrapChunk(payload: push)))
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test("Tiny commands cannot ask for endless drawing or a huge cache")
    func workLimits() throws {
        // 0x46 paints a rectangle; here thousands of full screens arrive in one read.
        let screens = { (count: Int) -> Data in
            var payload = [0x46] + TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 480, dw: 640)
            for _ in 1..<count { payload += [0x46] + TimbuktuQDPEncoder.encodeDeltaRect(dt: 0, dl: 0, dh: 0, dw: 0) }
            return Data(TimbuktuQDPEncoder.wrapChunk(payload: payload))
        }
        let header = TimbuktuQDPEncoder.encodeStreamHeader(width: 640, height: 480, depth: 8, qdpVersion: 11)
        let decoder = TimbuktuQDPDecoder(initialWidth: 640, initialHeight: 480, initialDepth: 8)
        _ = try decoder.feed(Data(header))
        // Real hosts redraw a screen a few times per read.
        for _ in 0..<4 { #expect(try decoder.feed(screens(8)).updated) }
        #expect(throws: TimbuktuError.qdpDecodeFailed("Too much drawing for the amount of data")) {
            _ = try decoder.feed(screens(4_000))
        }

        let hugeCache: [UInt8] = [0x3B, 8, 0x78, 0, 11, 0x7F, 0xFF, 0xFF, 0xFF, 0x10, 0x00]
        #expect(throws: TimbuktuError.self) {
            _ = try TimbuktuQDPDecoder(initialWidth: 64, initialHeight: 64, initialDepth: 8).feed(Data(hugeCache))
        }
    }

    @Test("A bitmap without any width is done at once")
    func emptyBitmaps() throws {
        // `0x15` draws a bitmap of 65,535 rows with no pixels in them, again and again.
        var payload: [UInt8] = [0x15, 0x00, 0b0011_0011, 0x80, 0x00, 0xFF, 0xFF, 0x15, 0x00, 0x00]
        for _ in 0..<5_000 { payload += [0x15, 0x80] }
        let decoder = TimbuktuQDPDecoder(initialWidth: 640, initialHeight: 480, initialDepth: 8)
        let started = ContinuousClock.now
        _ = try? decoder.feed(Data([0x3B, 8, 0x78, 0, 10, 0, 1, 0, 0, 0, 16] + TimbuktuQDPEncoder.wrapChunk(payload: payload)))
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test("Attachments that do not fit the 32-bit sizes are refused before anything is sent")
    func oversizedAttachments() async {
        struct NoNetwork: TimbuktuTransportProvider {
            let endpointDescription = "none"
            func sendTransaction(_ payload: Data, timeout: Duration) async throws -> Data { throw TimbuktuError.sessionClosed }
            func openStream(port: UInt16, timeout: Duration) async throws -> any TimbuktuStreamTransport {
                throw TimbuktuError.sessionClosed
            }
        }
        let large = TimbuktuFileAttachment(filename: "Movie", dataFork: Data(count: 0x8000_0000))
        await #expect(throws: TimbuktuError.attachmentsTooLarge("Movie")) {
            try await TimbuktuClient.sendFlashNote(provider: NoNetwork(), note: TimbuktuFlashNote(message: "Hi", attachments: [large]))
        }
    }

    @Test("A refused screen size leaves the picture as it was")
    func refusedScreenSize() throws {
        let decoder = TimbuktuQDPDecoder(initialWidth: 640, initialHeight: 480, initialDepth: 8)
        _ = try decoder.feed(Data(TimbuktuQDPEncoder.encodeStreamHeader(width: 640, height: 480, depth: 8, qdpVersion: 11)))
        // New sizes in turn, until the decoder finds that it is too much work for so little data.
        var payload: [UInt8] = []
        for turn in 0..<2_000 {
            let height = turn.isMultiple(of: 2) ? 481 : 480
            payload += [0x39, 0x80, UInt8(height >> 8), UInt8(height & 0xFF), 0x80, 0x02, 0x80]
        }
        #expect(throws: TimbuktuError.self) { _ = try decoder.feed(Data(TimbuktuQDPEncoder.wrapChunk(payload: payload))) }
        #expect(decoder.snapshot().rgba.count == decoder.width * decoder.height * 4)
    }

    /// Host side that ends the stream at once and counts `close()` calls.
    private actor EndedStream: TimbuktuStreamTransport {
        private(set) var closeCount = 0
        func send(_ data: Data) async throws {}
        func receive(maxBytes: Int) async throws -> Data? { nil }
        func close() async { closeCount += 1 }
    }

    @Test("A session ended by the host releases its stream exactly once")
    func hostEndReleasesStream() async throws {
        let stream = EndedStream()
        let session = TimbuktuScreenSession(
            stream: stream,
            hostInfo: TimbuktuHostInfo(
                protocolVersion: 0x0023, hostName: "Host", machineInfo: "", hostPlatform: .macintosh,
                authMethod: .desChallengeResponse, challenge: Data(count: 8), queriedService: .observe,
                serviceVersion: 11, guestAllowed: true, authRequired: false, oldGuestAllowed: false,
                registeredUserAllowed: false
            ),
            setupReply: TimbuktuSessionSetupReply(
                protocolVersion: 0x0023, serviceID: .observe, negotiatedServiceVersion: 11
            ),
            mode: .observe
        )
        await session.startReading()
        await #expect(throws: (any Error).self) {
            _ = try await session.waitForFrame(afterSequence: 0, timeout: .seconds(5))
        }
        await session.close()
        #expect(await stream.closeCount == 1)
    }
}
