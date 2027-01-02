// RemoteCaptureAndKeysTests.swift
// ClassicMacFormatsTests
//
// Unit tests for shared Remote Control pure-Swift capture & Classic Mac special
// key-combo logic:
// - Classic Mac ADB virtual keycodes (*Inside Macintosh: Toolbox Essentials*, Fig. 2-10)
//   and strict modifier-down -> key-down -> key-up -> reverse modifier-up ordering
// - Crisp 1x native-resolution PNG screenshot encoding (bit-exact pixel round-trip)
// - Pure-Swift GIF89a animated screen recorder (Classic Mac palette, tight bounding-box
//   frame diffs, transparent skip index 255, duplicate-frame delay coalescing, LZW
//   round-trip decoded via ImageIO on macOS, and off-cooperative-pool async session)

import Foundation
import Testing
import ClassicMacFormats
import Utilities
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

@Suite("Remote Control Capture, GIF Recorder & Special Keys Tests")
struct RemoteCaptureAndKeysTests {

    // MARK: - Classic Mac Special Key Combos & Modifier Ordering

    @Test("All Classic Mac special key combos match Inside Macintosh Fig. 2-10 ADB virtual keycodes")
    func testClassicMacSpecialKeyADBCodes() {
        // System shortcuts intercepted by modern hosts
        #expect(ClassicMacSpecialKeyCombo.cmdShift3.adbKeyCode == 0x14)
        #expect(ClassicMacSpecialKeyCombo.cmdShift3.macRomanChar == UInt8(ascii: "3"))
        #expect(ClassicMacSpecialKeyCombo.cmdShift3.modifiers == [.command, .shift])

        #expect(ClassicMacSpecialKeyCombo.cmdShift4.adbKeyCode == 0x15)
        #expect(ClassicMacSpecialKeyCombo.cmdShift4.macRomanChar == UInt8(ascii: "4"))
        #expect(ClassicMacSpecialKeyCombo.cmdShift4.modifiers == [.command, .shift])

        #expect(ClassicMacSpecialKeyCombo.cmdOptEsc.adbKeyCode == 0x35)
        #expect(ClassicMacSpecialKeyCombo.cmdOptEsc.macRomanChar == 0x1B)
        #expect(ClassicMacSpecialKeyCombo.cmdOptEsc.modifiers == [.command, .option])

        #expect(ClassicMacSpecialKeyCombo.cmdPower.adbKeyCode == 0x7F)
        #expect(ClassicMacSpecialKeyCombo.cmdPower.macRomanChar == 0x00)
        #expect(ClassicMacSpecialKeyCombo.cmdPower.modifiers == [.command])

        #expect(ClassicMacSpecialKeyCombo.cmdTab.adbKeyCode == 0x30)
        #expect(ClassicMacSpecialKeyCombo.cmdTab.macRomanChar == 0x09)
        #expect(ClassicMacSpecialKeyCombo.cmdTab.modifiers == [.command])

        // Extended editing keys (Universal Interfaces Events.h)
        #expect(ClassicMacSpecialKeyCombo.help.adbKeyCode == 0x72)
        #expect(ClassicMacSpecialKeyCombo.help.macRomanChar == 0x05)
        #expect(ClassicMacSpecialKeyCombo.help.modifiers.isEmpty)

        #expect(ClassicMacSpecialKeyCombo.clear.adbKeyCode == 0x47)
        #expect(ClassicMacSpecialKeyCombo.clear.macRomanChar == 0x1B)
        #expect(ClassicMacSpecialKeyCombo.clear.modifiers.isEmpty)

        #expect(ClassicMacSpecialKeyCombo.forwardDelete.adbKeyCode == 0x75)
        #expect(ClassicMacSpecialKeyCombo.forwardDelete.macRomanChar == 0x7F)
        #expect(ClassicMacSpecialKeyCombo.forwardDelete.modifiers.isEmpty)

        // Apple Extended Keyboard II Function Keys F1-F15
        let expectedFKeys: [(ClassicMacSpecialKeyCombo, UInt8)] = [
            (.f1, 0x7A), (.f2, 0x78), (.f3, 0x63), (.f4, 0x76), (.f5, 0x60),
            (.f6, 0x61), (.f7, 0x62), (.f8, 0x64), (.f9, 0x65), (.f10, 0x6D),
            (.f11, 0x67), (.f12, 0x6F), (.f13, 0x69), (.f14, 0x6B), (.f15, 0x71),
        ]
        for (combo, expectedADB) in expectedFKeys {
            #expect(combo.adbKeyCode == expectedADB)
            #expect(combo.macRomanChar == 0x10) // kFunctionKeyCharCode
            #expect(combo.modifiers.isEmpty)
        }
    }

    @Test("Key combo sequences emit strict modifier-down -> key-down -> key-up -> reverse modifier-up order")
    func testModifierDownUpOrdering() {
        // Cmd+Shift+3: 2 modifiers down, '3' down/up, 2 modifiers up in reverse LIFO order
        let cmdShift3Steps = ClassicMacSpecialKeyCombo.cmdShift3.eventSteps
        #expect(cmdShift3Steps.count == 6)
        #expect(cmdShift3Steps[0] == ClassicMacKeyEventStep(adbKeyCode: 0x37, macRomanChar: 0x00, isKeyUp: false, modifiers: [.command]))
        #expect(cmdShift3Steps[1] == ClassicMacKeyEventStep(adbKeyCode: 0x38, macRomanChar: 0x00, isKeyUp: false, modifiers: [.command, .shift]))
        #expect(cmdShift3Steps[2] == ClassicMacKeyEventStep(adbKeyCode: 0x14, macRomanChar: 0x33, isKeyUp: false, modifiers: [.command, .shift]))
        #expect(cmdShift3Steps[3] == ClassicMacKeyEventStep(adbKeyCode: 0x14, macRomanChar: 0x33, isKeyUp: true,  modifiers: [.command, .shift]))
        #expect(cmdShift3Steps[4] == ClassicMacKeyEventStep(adbKeyCode: 0x38, macRomanChar: 0x00, isKeyUp: true,  modifiers: [.command]))
        #expect(cmdShift3Steps[5] == ClassicMacKeyEventStep(adbKeyCode: 0x37, macRomanChar: 0x00, isKeyUp: true,  modifiers: []))

        // Cmd+Opt+Esc: Command down -> Option down -> Esc down -> Esc up -> Option up -> Command up
        let forceQuitSteps = ClassicMacSpecialKeyCombo.cmdOptEsc.eventSteps
        #expect(forceQuitSteps.count == 6)
        #expect(forceQuitSteps[0].adbKeyCode == 0x37 && !forceQuitSteps[0].isKeyUp)
        #expect(forceQuitSteps[1].adbKeyCode == 0x3A && !forceQuitSteps[1].isKeyUp)
        #expect(forceQuitSteps[2].adbKeyCode == 0x35 && !forceQuitSteps[2].isKeyUp && forceQuitSteps[2].modifiers == [.command, .option])
        #expect(forceQuitSteps[3].adbKeyCode == 0x35 && forceQuitSteps[3].isKeyUp  && forceQuitSteps[3].modifiers == [.command, .option])
        #expect(forceQuitSteps[4].adbKeyCode == 0x3A && forceQuitSteps[4].isKeyUp  && forceQuitSteps[4].modifiers == [.command])
        #expect(forceQuitSteps[5].adbKeyCode == 0x37 && forceQuitSteps[5].isKeyUp  && forceQuitSteps[5].modifiers.isEmpty)

        // Cmd+Power: Command down -> Power (0x7F) down/up -> Command up
        let macsBugSteps = ClassicMacSpecialKeyCombo.cmdPower.eventSteps
        #expect(macsBugSteps.count == 4)
        #expect(macsBugSteps[0].adbKeyCode == 0x37 && !macsBugSteps[0].isKeyUp)
        #expect(macsBugSteps[1].adbKeyCode == 0x7F && !macsBugSteps[1].isKeyUp && macsBugSteps[1].modifiers == [.command])
        #expect(macsBugSteps[2].adbKeyCode == 0x7F && macsBugSteps[2].isKeyUp  && macsBugSteps[2].modifiers == [.command])
        #expect(macsBugSteps[3].adbKeyCode == 0x37 && macsBugSteps[3].isKeyUp  && macsBugSteps[3].modifiers.isEmpty)

        // Unmodified F15: only key-down and key-up
        let f15Steps = ClassicMacSpecialKeyCombo.f15.eventSteps
        #expect(f15Steps.count == 2)
        #expect(f15Steps[0] == ClassicMacKeyEventStep(adbKeyCode: 0x71, macRomanChar: 0x10, isKeyUp: false, modifiers: []))
        #expect(f15Steps[1] == ClassicMacKeyEventStep(adbKeyCode: 0x71, macRomanChar: 0x10, isKeyUp: true,  modifiers: []))
    }

    @Test("Special key combo alias parsing handles CLI and MCP variants")
    func testSpecialKeyComboParsing() {
        #expect(ClassicMacSpecialKeyCombo.parse("cmd+shift+3") == .cmdShift3)
        #expect(ClassicMacSpecialKeyCombo.parse("Command-Shift-4") == .cmdShift4)
        #expect(ClassicMacSpecialKeyCombo.parse("force_quit") == .cmdOptEsc)
        #expect(ClassicMacSpecialKeyCombo.parse("cmd+option+escape") == .cmdOptEsc)
        #expect(ClassicMacSpecialKeyCombo.parse("macsbug") == .cmdPower)
        #expect(ClassicMacSpecialKeyCombo.parse("cmd-power") == .cmdPower)
        #expect(ClassicMacSpecialKeyCombo.parse("CMD+TAB") == .cmdTab)
        #expect(ClassicMacSpecialKeyCombo.parse("del") == .forwardDelete)
        #expect(ClassicMacSpecialKeyCombo.parse("Help") == .help)
        #expect(ClassicMacSpecialKeyCombo.parse("clear") == .clear)
        #expect(ClassicMacSpecialKeyCombo.parse("F13") == .f13)
        #expect(ClassicMacSpecialKeyCombo.parse("f15") == .f15)
        #expect(ClassicMacSpecialKeyCombo.parse("not-a-key") == nil)
    }

    // MARK: - Crisp 1x Native PNG Screenshot Capture

    @Test("1x native PNG screenshot preserves exact dimensions and bit-for-bit pixel values")
    func testCrisp1xPNGScreenshotRoundTrip() throws {
        let width = 16
        let height = 12
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let off = (y * width + x) * 4
                // Crisp 1-pixel checkerboard + diagonal red stripe (exposes any scaling blur immediately)
                if x == y {
                    rgba[off] = 0xCC; rgba[off + 1] = 0x00; rgba[off + 2] = 0x00; rgba[off + 3] = 0xFF
                } else if (x + y) % 2 == 0 {
                    rgba[off] = 0xDD; rgba[off + 1] = 0xDD; rgba[off + 2] = 0xDD; rgba[off + 3] = 0xFF
                } else {
                    rgba[off] = 0x11; rgba[off + 1] = 0x22; rgba[off + 2] = 0x33; rgba[off + 3] = 0xFF
                }
            }
        }

        let snapshot = try #require(RemoteFramebufferSnapshot(width: width, height: height, rgba: Data(rgba)))

        // Verify default path (CoreGraphics on macOS / pure Swift on Linux+WASI)
        let defaultPNG = try #require(snapshot.encodePNG(preferPureSwift: false))
        #expect(defaultPNG.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        let decodedDefault = try MacPNGDecoder.decode(defaultPNG)
        #expect(decodedDefault.width == width)
        #expect(decodedDefault.height == height)
        #expect(decodedDefault.rgba == rgba)

        // Verify pure-Swift ISO/IEC 15948 encoder path
        let purePNG = try #require(snapshot.encodePNG(preferPureSwift: true))
        let decodedPure = try MacPNGDecoder.decode(purePNG)
        #expect(decodedPure.width == width)
        #expect(decodedPure.height == height)
        #expect(decodedPure.rgba == rgba)

        // Reject malformed inputs cleanly
        #expect(RemoteFramebufferSnapshot(width: 0, height: 10, rgba: Data(rgba)) == nil)
        #expect(RemoteFramebufferSnapshot(width: 16, height: 12, rgba: Data([0, 1, 2])) == nil)
    }

    @Test("Default capture filenames sanitize computer names and format UTC timestamps")
    func testDefaultCaptureFilenames() {
        // 2026-12-28 20:30:15 UTC
        let date = Date(timeIntervalSince1970: 1_798_489_815)
        let pngName = RemoteScreenshotEncoder.defaultFilename(
            computerName: "Quadra 700 / Lab #1",
            fileExtension: "png",
            date: date
        )
        #expect(pngName == "Quadra-700-Lab-1-20261228-203015.png")

        let gifName = RemoteScreenshotEncoder.defaultFilename(
            computerName: "   !!!  ",
            fileExtension: "GIF",
            date: date
        )
        #expect(gifName == "Classic-Mac-20261228-203015.gif")
    }

    // MARK: - Pure-Swift Animated GIF89a Recorder

    @Test("ClassicMacGIFPalette preserves exact Platinum grays and reserves index 255 for transparency")
    func testClassicMacGIFPaletteAccuracy() {
        #expect(ClassicMacGIFPalette.rgbTable.count == 256 * 3)
        let platinumGrays: [UInt8] = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        for gray in platinumGrays {
            let idx = ClassicMacGIFPalette.nearestIndex(r: gray, g: gray, b: gray)
            #expect(idx < ClassicMacGIFPalette.transparentIndex)
            let pr = ClassicMacGIFPalette.rgbTable[Int(idx) * 3]
            let pg = ClassicMacGIFPalette.rgbTable[Int(idx) * 3 + 1]
            let pb = ClassicMacGIFPalette.rgbTable[Int(idx) * 3 + 2]
            #expect(pr == gray && pg == gray && pb == gray)
        }
        // Chromatic colors never map to transparent index 255
        for r in stride(from: 0, through: 255, by: 51) {
            for g in stride(from: 0, through: 255, by: 51) {
                for b in stride(from: 0, through: 255, by: 51) {
                    let idx = ClassicMacGIFPalette.nearestIndex(r: UInt8(r), g: UInt8(g), b: UInt8(b))
                    #expect(idx < ClassicMacGIFPalette.transparentIndex)
                }
            }
        }
    }

    @Test("AnimatedGIFEncoder emits valid GIF89a with frame-diff bounding boxes and duplicate coalescing")
    func testAnimatedGIFEncoderDiffAndCoalescing() throws {
        let width = 32
        let height = 24
        var encoder = try #require(AnimatedGIFEncoder(width: width, height: height, loopCount: 0))

        // Frame 0: solid Classic Mac Platinum gray (#DDDDDD)
        var frame0 = [UInt8](repeating: 0xFF, count: width * height * 4)
        for i in 0..<(width * height) {
            frame0[i * 4] = 0xDD
            frame0[i * 4 + 1] = 0xDD
            frame0[i * 4 + 2] = 0xDD
        }
        let added0 = encoder.addFrame(rgba: Data(frame0), delayCentiseconds: 10)
        #expect(added0)

        // Frame 1: exact duplicate -> coalesces delay into frame 0 (no extra emitted frame)
        let added1 = encoder.addFrame(rgba: Data(frame0), delayCentiseconds: 15)
        #expect(added1)
        #expect(encoder.submittedFrameCount == 2)

        // Frame 2: paint a small 4x4 Classic Mac red square at (10, 8)
        var frame2 = frame0
        for y in 8..<12 {
            for x in 10..<14 {
                let off = (y * width + x) * 4
                frame2[off] = 0xCC
                frame2[off + 1] = 0x00
                frame2[off + 2] = 0x00
            }
        }
        let added2 = encoder.addFrame(rgba: Data(frame2), delayCentiseconds: 12)
        #expect(added2)

        let gifData = encoder.finalize()
        #expect(encoder.emittedFrameCount == 2) // Frame 0+1 coalesced + Frame 2 delta
        #expect(gifData.prefix(6) == Data("GIF89a".utf8))
        #expect(gifData.last == 0x3B) // GIF Trailer
        #expect(gifData.range(of: Data("NETSCAPE2.0".utf8)) != nil)

        // Verify logical screen descriptor width & height (LE16 at +6, +8)
        let lsdW = UInt16(gifData[6]) | (UInt16(gifData[7]) << 8)
        let lsdH = UInt16(gifData[8]) | (UInt16(gifData[9]) << 8)
        #expect(lsdW == UInt16(width))
        #expect(lsdH == UInt16(height))

        // Parse Image Descriptors in the stream to verify frame 2 was cropped to the tight 4x4 delta rect
        let descriptors = parseGIFImageDescriptors(gifData)
        #expect(descriptors.count == 2)
        #expect(descriptors[0] == GIFImageRect(left: 0, top: 0, width: width, height: height, delayCS: 25, hasTransparency: false))
        #expect(descriptors[1] == GIFImageRect(left: 10, top: 8, width: 4, height: 4, delayCS: 12, hasTransparency: true))

        #if canImport(ImageIO)
        // Cross-verify full LZW decompression & compositing using Apple's ImageIO GIF decoder!
        let source = try #require(CGImageSourceCreateWithData(gifData as CFData, nil))
        #expect(CGImageSourceGetCount(source) == 2)
        let img0 = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let img1 = try #require(CGImageSourceCreateImageAtIndex(source, 1, nil))
        #expect(img0.width == width && img0.height == height)
        #expect(img1.width == width && img1.height == height)

        let px0 = try #require(readPixelRGB(from: img0, x: 11, y: 9))
        #expect(px0.r == 0xDD && px0.g == 0xDD && px0.b == 0xDD)

        let px1Changed = try #require(readPixelRGB(from: img1, x: 11, y: 9))
        #expect(px1Changed.r == 0xCC && px1Changed.g == 0x00 && px1Changed.b == 0x00)

        let px1Unchanged = try #require(readPixelRGB(from: img1, x: 0, y: 0))
        #expect(px1Unchanged.r == 0xDD && px1Unchanged.g == 0xDD && px1Unchanged.b == 0xDD)
        #endif
    }

    @Test("RemoteGIFRecordingSession encodes multi-frame animations asynchronously off the cooperative pool")
    func testRemoteGIFRecordingSessionAsyncAndCancel() async throws {
        let session = RemoteGIFRecordingSession(limits: .init(minFrameInterval: 0.01, maxFrames: 60))
        let w = 24
        let h = 16
        var f0 = [UInt8](repeating: 0xFF, count: w * h * 4)
        for i in 0..<(w * h) {
            f0[i * 4] = 0x4E; f0[i * 4 + 1] = 0x6F; f0[i * 4 + 2] = 0x80
        }
        var f1 = f0
        for x in 0..<8 {
            let off = (4 * w + x) * 4
            f1[off] = 0x99; f1[off + 1] = 0x99; f1[off + 2] = 0xFF
        }

        session.submitFrame(rgba: Data(f0), width: w, height: h, timestamp: 100.0)
        session.submitFrame(rgba: Data(f1), width: w, height: h, timestamp: 100.15)
        let gif = try #require(await session.finish(endTimestamp: 100.30))
        #expect(gif.prefix(6) == Data("GIF89a".utf8))
        #expect(gif.last == 0x3B)

        // Cancelled session returns nil cleanly
        let cancelled = RemoteGIFRecordingSession()
        cancelled.submitFrame(rgba: Data(f0), width: w, height: h, timestamp: 10.0)
        cancelled.cancel()
        #expect(await cancelled.finish(endTimestamp: 10.2) == nil)
    }

    @Test("A recording says that it is full, also when a frame that had to wait fills it")
    func recordingLimit() async throws {
        final class Limits: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func add(_ stats: RemoteGIFRecordingStats) { lock.withLock { if stats.reachedLimit { count += 1 } } }
            var all: Int { lock.withLock { count } }
        }
        let limits = Limits()
        let session = RemoteGIFRecordingSession(limits: .init(minFrameInterval: 0.1, maxFrames: 1))
        for (shade, time) in [(0, 10.0), (1, 10.05), (2, 12.0), (3, 13.0)] as [(UInt8, TimeInterval)] {
            let frame = Data(repeating: shade, count: 8 * 8 * 4)
            session.submitFrame(rgba: frame, width: 8, height: 8, timestamp: time) { limits.add($0) }
        }
        #expect(await session.finish(endTimestamp: 14) != nil)
        #expect(limits.all == 1)
    }

    // MARK: - Minimal GIF89a Structural Inspector Helpers

    private struct GIFImageRect: Equatable {
        let left: Int
        let top: Int
        let width: Int
        let height: Int
        let delayCS: Int
        let hasTransparency: Bool
    }

    private func parseGIFImageDescriptors(_ data: Data) -> [GIFImageRect] {
        let bytes = [UInt8](data)
        guard bytes.count >= 13 else { return [] }
        let packedLSD = bytes[10]
        var i = 13
        if (packedLSD & 0x80) != 0 {
            let gctSize = 3 * (1 << (Int(packedLSD & 0x07) + 1))
            i += gctSize
        }

        var rects: [GIFImageRect] = []
        var lastDelayCS = 0
        var lastTrans = false

        while i < bytes.count {
            let b = bytes[i]
            if b == 0x3B { break } // Trailer
            if b == 0x21 { // Extension
                guard i + 2 < bytes.count else { break }
                let label = bytes[i + 1]
                i += 2
                if label == 0xF9 && i + 5 < bytes.count && bytes[i] == 4 {
                    let gcePacked = bytes[i + 1]
                    lastTrans = (gcePacked & 0x01) != 0
                    lastDelayCS = Int(bytes[i + 2]) | (Int(bytes[i + 3]) << 8)
                }
                while i < bytes.count {
                    let subLen = Int(bytes[i])
                    i += 1
                    if subLen == 0 { break }
                    i += subLen
                }
            } else if b == 0x2C { // Image Descriptor
                guard i + 10 <= bytes.count else { break }
                let left = Int(bytes[i + 1]) | (Int(bytes[i + 2]) << 8)
                let top = Int(bytes[i + 3]) | (Int(bytes[i + 4]) << 8)
                let w = Int(bytes[i + 5]) | (Int(bytes[i + 6]) << 8)
                let h = Int(bytes[i + 7]) | (Int(bytes[i + 8]) << 8)
                let packedID = bytes[i + 9]
                i += 10
                if (packedID & 0x80) != 0 {
                    let lctSize = 3 * (1 << (Int(packedID & 0x07) + 1))
                    i += lctSize
                }
                i += 1 // LZW minimum code size
                while i < bytes.count {
                    let subLen = Int(bytes[i])
                    i += 1
                    if subLen == 0 { break }
                    i += subLen
                }
                rects.append(GIFImageRect(
                    left: left, top: top, width: w, height: h,
                    delayCS: lastDelayCS, hasTransparency: lastTrans
                ))
            } else {
                break
            }
        }
        return rects
    }

    #if canImport(ImageIO)
    private func readPixelRGB(from image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8)? {
        let w = image.width
        let h = image.height
        guard x >= 0, y >= 0, x < w, y < h else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let off = (y * w + x) * 4
        return (buf[off], buf[off + 1], buf[off + 2])
    }
    #endif
}
