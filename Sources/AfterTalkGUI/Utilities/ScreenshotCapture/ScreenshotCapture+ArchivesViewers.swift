// ScreenshotCapture+ArchivesViewers.swift
// AfterTalkGUI
//
// Rich Classic Mac viewer fixtures (snd/PICT/styl), Disk Copy 4.2 fixture, and archive/viewer capture sequences.

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import AfterTalkClient
import SwiftImGui
import CImGui
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleTalkRouter
import RetroProxy
import ClassicMacArchives
import Utilities

extension ScreenshotCapture {
    // MARK: - Rich Classic Mac Viewers Fixtures & Capture (Issue #58)

    /// Builds a Format 1 stdSH 22,255 Hz 8-bit unsigned PCM 'snd ' resource with a damped major chord chime.
    static func buildDemoSoundResource() -> Data {
        let sampleRate = 22254.545454545456
        let sampleRateFixed: UInt32 = 0x56EE8BA3
        let count = Int(sampleRate * 0.85) // 0.85s chime
        var samples = [UInt8](repeating: 0x80, count: count)
        let freqs = [523.25, 659.25, 783.99, 1046.50] // C5 major chord
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let attack = min(1.0, t / 0.015)
            let decay = exp(-t * 3.8)
            var v = 0.0
            for (idx, f) in freqs.enumerated() {
                let weight = idx == 0 ? 0.35 : (idx == 3 ? 0.15 : 0.25)
                v += sin(2.0 * .pi * f * t) * weight
            }
            // Add a gentle second chime pulse at 0.35s for a richer waveform silhouette
            if t >= 0.35 {
                let t2 = t - 0.35
                let env2 = min(1.0, t2 / 0.012) * exp(-t2 * 5.0) * 0.72
                v += (sin(2.0 * .pi * 783.99 * t2) * 0.55 + sin(2.0 * .pi * 1174.66 * t2) * 0.45) * env2
            }
            let scaled = max(-1.0, min(1.0, v * attack * decay))
            let u = Int((scaled * 120.0).rounded()) + 128
            samples[i] = UInt8(max(0, min(255, u)))
        }

        var d = Data()
        d.appendUInt16BE(1)       // Format 1
        d.appendUInt16BE(1)       // 1 synth
        d.appendUInt16BE(5)       // sampledSynth
        d.appendUInt32BE(0x0080)  // mono
        d.appendUInt16BE(1)       // 1 command
        d.appendUInt16BE(0x8051)  // dataOffsetFlag | bufferCmd
        d.appendUInt16BE(0)
        d.appendUInt32BE(20)      // SoundHeader offset
        // stdSH (22 bytes)
        d.appendUInt32BE(0)
        d.appendUInt32BE(UInt32(samples.count))
        d.appendUInt32BE(sampleRateFixed)
        d.appendUInt32BE(0)
        d.appendUInt32BE(0)
        d.append(0x00)            // stdSH
        d.append(60)
        d.append(contentsOf: samples)
        return d
    }

    /// Builds a rich QuickDraw PICT v2 resource (DirectBitsRect 32-bit gradient + rainbow stripes + vector shapes + LongText).
    static func buildDemoPICTResource() -> Data {
        let w = 320
        let h = 200
        func appendRect(_ d: inout Data, top: Int16, left: Int16, bottom: Int16, right: Int16) {
            d.appendUInt16BE(UInt16(bitPattern: top))
            d.appendUInt16BE(UInt16(bitPattern: left))
            d.appendUInt16BE(UInt16(bitPattern: bottom))
            d.appendUInt16BE(UInt16(bitPattern: right))
        }

        var d = Data()
        d.appendUInt16BE(0)
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        d.appendUInt16BE(0x0011)
        d.appendUInt16BE(0x02FF)
        d.appendUInt16BE(0x0C00)
        d.appendUInt16BE(0xFFFE)
        d.append(Data(count: 22))

        // DirectBitsRect (0x009A): 32-bit RGB uncompressed background gradient + classic six-color Apple stripes
        d.appendUInt16BE(0x009A)
        d.appendUInt32BE(0x000000FF)
        d.appendUInt16BE(UInt16(0x8000 | (w * 4)))
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        d.appendUInt16BE(0)          // pmVersion
        d.appendUInt16BE(1)          // packType = 1 (uncompressed)
        d.appendUInt32BE(0)
        d.appendUInt32BE(0x00480000)
        d.appendUInt32BE(0x00480000)
        d.appendUInt16BE(16)         // RGBDirect
        d.appendUInt16BE(32)         // 32-bit
        d.appendUInt16BE(3)
        d.appendUInt16BE(8)
        d.appendUInt32BE(0)
        d.appendUInt32BE(0)
        d.appendUInt32BE(0)
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        appendRect(&d, top: 0, left: 0, bottom: Int16(h), right: Int16(w))
        d.appendUInt16BE(0)

        let rainbow: [(UInt8, UInt8, UInt8)] = [
            (97, 187, 70),   // Green
            (253, 184, 39),  // Yellow
            (245, 130, 31),  // Orange
            (224, 58, 62),   // Red
            (150, 61, 151),  // Purple
            (0, 157, 220),   // Blue
        ]
        var pixels = Data(capacity: w * h * 4)
        for y in 0..<h {
            let fy = Double(y) / Double(h - 1)
            for x in 0..<w {
                let fx = Double(x) / Double(w - 1)
                var r = UInt8(max(0, min(255, Int(228 - fy * 62 + fx * 18))))
                var g = UInt8(max(0, min(255, Int(232 - fy * 52))))
                var b = UInt8(max(0, min(255, Int(248 - fy * 18))))
                // Six-color classic Macintosh stripe band across the center
                if y >= 54 && y < 126 && x >= 24 && x < w - 24 {
                    let stripeIdx = min(5, (y - 54) / 12)
                    (r, g, b) = rainbow[stripeIdx]
                }
                pixels.append(0xFF) // pad/A
                pixels.append(r)
                pixels.append(g)
                pixels.append(b)
            }
        }
        d.append(pixels)

        // QuickDraw vector frame border + inner Platinum bevel + label
        d.appendUInt16BE(0x001A) // RGBFgCol = dark navy
        d.appendUInt16BE(0x2200); d.appendUInt16BE(0x2200); d.appendUInt16BE(0x4400)
        d.appendUInt16BE(0x0007) // PnSize 2x2
        d.appendUInt16BE(2); d.appendUInt16BE(2)
        d.appendUInt16BE(0x0030) // FrameRect outer
        appendRect(&d, top: 6, left: 6, bottom: Int16(h - 6), right: Int16(w - 6))
        d.appendUInt16BE(0x0030) // FrameRect stripe box
        appendRect(&d, top: 52, left: 22, bottom: 128, right: Int16(w - 22))

        // White title banner + QuickDraw LongText
        d.appendUInt16BE(0x001A)
        d.appendUInt16BE(0xFFFF); d.appendUInt16BE(0xFFFF); d.appendUInt16BE(0xFFFF)
        d.appendUInt16BE(0x0031) // PaintRect
        appendRect(&d, top: 142, left: 24, bottom: 178, right: Int16(w - 24))
        d.appendUInt16BE(0x001A)
        d.appendUInt16BE(0x1100); d.appendUInt16BE(0x1100); d.appendUInt16BE(0x3300)
        d.appendUInt16BE(0x0007)
        d.appendUInt16BE(1); d.appendUInt16BE(1)
        d.appendUInt16BE(0x0030)
        appendRect(&d, top: 142, left: 24, bottom: 178, right: Int16(w - 24))
        d.appendUInt16BE(0x000D) // TxSize = 18
        d.appendUInt16BE(18)
        d.appendUInt16BE(0x0028) // LongText
        d.appendUInt16BE(167)    // y
        d.appendUInt16BE(46)     // x
        let label = "QUICKDRAW PICT V2"
        d.append(UInt8(label.count))
        d.append(contentsOf: Array(label.utf8))
        if d.count % 2 != 0 { d.append(0) }

        d.appendUInt16BE(0x00FF) // OpEndPic
        return d
    }

    /// Builds a SimpleText / TeachText MacRoman TEXT + StScrpRec 'styl' pair demonstrating
    /// classic fonts, point sizes, RGB colors, bold, italic, underline, outline, and shadow.
    static func buildDemoSimpleTextPair() -> (text: Data, styl: Data) {
        struct Span {
            let text: String
            let fontID: Int16
            let face: UInt8
            let size: Int16
            let r: UInt16
            let g: UInt16
            let b: UInt16
        }
        let spans: [Span] = [
            Span(text: "Welcome to Mac OS 9\r", fontID: 0, face: 0x11, size: 22, r: 0x2222, g: 0x2222, b: 0x6666), // Chicago 22pt Bold+Shadow Navy
            Span(text: "SimpleText Styled Document Preview\r\r", fontID: 21, face: 0x06, size: 13, r: 0x9999, g: 0x1111, b: 0x2222), // Helvetica Italic+Underline Crimson
            Span(text: "Classic Macintosh ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0), // Geneva Plain
            Span(text: "SimpleText", fontID: 3, face: 0x01, size: 12, r: 0x0000, g: 0x4444, b: 0xAAAA), // Geneva Bold Blue
            Span(text: " and ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "TeachText", fontID: 20, face: 0x02, size: 14, r: 0x0000, g: 0x6666, b: 0x2222), // Times Italic Green
            Span(text: " store rich typography inside the resource fork's ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "'styl'", fontID: 4, face: 0x01, size: 12, r: 0x7777, g: 0x2222, b: 0x8888), // Monaco Bold Purple
            Span(text: " resource (StScrpRec).\r\r", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "Supported Text Styles:\r", fontID: 0, face: 0x04, size: 14, r: 0, g: 0, b: 0), // Chicago Underline
            Span(text: "  • Bold, ", fontID: 3, face: 0x01, size: 12, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "Italic, ", fontID: 20, face: 0x02, size: 13, r: 0x1111, g: 0x1111, b: 0x1111),
            Span(text: "Underline, ", fontID: 3, face: 0x04, size: 12, r: 0x0000, g: 0x3333, b: 0xBBBB),
            Span(text: "Outline", fontID: 0, face: 0x08, size: 15, r: 0xCC00, g: 0x3300, b: 0x0000),
            Span(text: ", and ", fontID: 3, face: 0x00, size: 12, r: 0, g: 0, b: 0),
            Span(text: "Shadow\r\r", fontID: 0, face: 0x10, size: 15, r: 0x2222, g: 0x4444, b: 0x8888),
            Span(text: "Code sample in Monaco 11pt:\r", fontID: 2, face: 0x02, size: 12, r: 0x4444, g: 0x4444, b: 0x4444),
            Span(text: "  aft afp connect --host 65280.42.250 --user eric\r", fontID: 4, face: 0x00, size: 11, r: 0x0000, g: 0x5555, b: 0x2222),
        ]

        var textData = Data()
        var stylData = Data()
        stylData.appendUInt16BE(UInt16(spans.count))

        for span in spans {
            let startOffset = Int32(textData.count)
            let encoded = MacRomanCodec.encodeWithReplacement(span.text)
            textData.append(encoded)

            stylData.appendUInt32BE(UInt32(bitPattern: startOffset))
            stylData.appendUInt16BE(UInt16(bitPattern: span.size + 4))
            stylData.appendUInt16BE(UInt16(bitPattern: span.size))
            stylData.appendUInt16BE(UInt16(bitPattern: span.fontID))
            stylData.append(span.face)
            stylData.append(0) // filler
            stylData.appendUInt16BE(UInt16(bitPattern: span.size))
            stylData.appendUInt16BE(span.r)
            stylData.appendUInt16BE(span.g)
            stylData.appendUInt16BE(span.b)
        }
        return (textData, stylData)
    }

    /// Captures focused Retina screenshots of all new Issue #58 rich Classic Mac viewers:
    /// 1) Resource Viewer 'snd ' waveform + audio controls
    /// 2) Resource Viewer 'PICT' v2 preview
    /// 3) Standalone PICT File Viewer (512-byte header)
    /// 4) SimpleText 'styl' Styled Text Viewer
    /// 5) Resource Viewer 'styl' Style Table inspector
    static func runRichViewersCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10) // Classic Mac OS 9 Lavender
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.showMainWindow = false

        let client = AFPClient(transport: DemoNoOpAFPTransport())
        let session = BrowserSession(
            client: client,
            volumeID: 1,
            volumeName: "Macintosh HD",
            serverName: "Quadra 800",
            ownsVolume: false
        )
        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 80, left: 80, bottom: 400, right: 600)
        session.directoryFinderInfo = dirFI
        appState.browserSessions = [session]

        let rsrcData = buildDemoResourceFork()
        session.setResourceViewer(data: rsrcData, fileName: "Scrapbook File")

        // 1. Resource Viewer — 'snd ' waveform & Play / Export WAV controls
        if let sndIdx = session.resourceViewerTypes.firstIndex(where: { $0.type == "snd " }) {
            session.resourceViewerSelectedTypeIndex = Int32(sndIdx)
            session.resourceViewerSelectedResIndex = 0
            session.updateSelectedResourcePreview()
        }
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(450)
        await snap("viewer-01-resource-snd.png", in: outputDir, focusedOnly: true)

        // 2. Resource Viewer — 'PICT' v2 resource preview
        if let pictIdx = session.resourceViewerTypes.firstIndex(where: { $0.type == "PICT" }) {
            session.resourceViewerSelectedTypeIndex = Int32(pictIdx)
            session.resourceViewerSelectedResIndex = 0
            session.updateSelectedResourcePreview()
        }
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(400)
        await snap("viewer-02-resource-pict.png", in: outputDir, focusedOnly: true)

        // 3. Resource Viewer — 'styl' resource Style Table inspector
        if let stylIdx = session.resourceViewerTypes.firstIndex(where: { $0.type == "styl" }) {
            session.resourceViewerSelectedTypeIndex = Int32(stylIdx)
            session.resourceViewerSelectedResIndex = 0
            session.updateSelectedResourcePreview()
            session.resourceViewerStylShowTable = true
        }
        SetWindowFocus.now("###rsrcviewer_\(session.id)")
        await waitFrames(400)
        await snap("viewer-03-resource-styl-table.png", in: outputDir, focusedOnly: true)
        session.closeResourceViewer()

        // 4. Standalone PICT File Viewer (512-byte header stripped automatically)
        var pictFile = Data(count: 512)
        pictFile.append(buildDemoPICTResource())
        session.setContentViewerPICT(pictFile, fileName: "Platinum Banner.pict")
        SetWindowFocus.now("###textviewer_\(session.id)")
        await waitFrames(400)
        await snap("viewer-04-pict-file-viewer.png", in: outputDir, focusedOnly: true)

        // 5. SimpleText Styled Text Viewer ('TEXT' + 'styl')
        let (stylText, stylData) = buildDemoSimpleTextPair()
        session.setContentViewerStyledText(textData: stylText, stylData: stylData, fileName: "Read Me First")
        SetWindowFocus.now("###textviewer_\(session.id)")
        await waitFrames(400)
        await snap("viewer-05-simpletext-styl.png", in: outputDir, focusedOnly: true)
        session.closeContentViewer()

        await waitFrames(150)
        Application.quit()
    }

    /// Build a real Disk Copy 4.2 HFS volume in memory for authentic Classic Mac archive & disk image QA captures.
    private static func buildDemoDiskCopy42Image() -> Data {
        let readmeData = Data(demoReadmeText.utf8)
        let rsrcData = buildDemoResourceFork()
        let appData = Data(repeating: 0x4E, count: 1024)
        let rsrcBlocks = UInt16((rsrcData.count + 511) / 512)

        let blockSize = 512
        let firstAllocSector = 4
        let totalAllocBlocks = max(64, 24 + Int(rsrcBlocks) + 16)
        var img = Data(count: (firstAllocSector + totalAllocBlocks) * blockSize)

        func writeBE16(_ off: Int, _ v: UInt16) {
            img[off] = UInt8(v >> 8); img[off + 1] = UInt8(v & 0xFF)
        }
        func writeBE32(_ off: Int, _ v: UInt32) {
            img[off] = UInt8((v >> 24) & 0xFF); img[off + 1] = UInt8((v >> 16) & 0xFF)
            img[off + 2] = UInt8((v >> 8) & 0xFF); img[off + 3] = UInt8(v & 0xFF)
        }
        func writeBlocks(startBlock: Int, data: Data) {
            let start = (firstAllocSector + startBlock) * blockSize
            let len = min(data.count, img.count - start)
            img.replaceSubrange(start..<(start + len), with: data.prefix(len))
        }
        func makeHeaderNode(firstLeaf: UInt32, lastLeaf: UInt32, totalNodes: UInt32, numRecs: UInt32) -> Data {
            var node = Data(count: 512)
            node[8] = 0x01; node[11] = 3
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            func put32(_ o: Int, _ v: UInt32) {
                node[o] = UInt8((v >> 24) & 0xFF); node[o + 1] = UInt8((v >> 16) & 0xFF)
                node[o + 2] = UInt8((v >> 8) & 0xFF); node[o + 3] = UInt8(v & 0xFF)
            }
            put16(14, 1); put32(16, firstLeaf); put32(20, numRecs)
            put32(24, firstLeaf); put32(28, lastLeaf); put16(32, 512)
            put16(34, 37); put32(36, totalNodes)
            put16(510, 14); put16(508, 120); put16(506, 248); put16(504, 504)
            return node
        }
        func makeLeafNode(fLink: UInt32, bLink: UInt32, records: [Data]) -> Data {
            var node = Data(count: 512)
            func put16(_ o: Int, _ v: UInt16) { node[o] = UInt8(v >> 8); node[o + 1] = UInt8(v & 0xFF) }
            func put32(_ o: Int, _ v: UInt32) {
                node[o] = UInt8((v >> 24) & 0xFF); node[o + 1] = UInt8((v >> 16) & 0xFF)
                node[o + 2] = UInt8((v >> 8) & 0xFF); node[o + 3] = UInt8(v & 0xFF)
            }
            put32(0, fLink); put32(4, bLink); node[8] = 0xFF; node[9] = 1
            put16(10, UInt16(records.count))
            var cursor = 14
            for (i, rec) in records.enumerated() {
                put16(512 - 2 * (i + 1), UInt16(cursor))
                node.replaceSubrange(cursor..<(cursor + rec.count), with: rec)
                cursor += rec.count
            }
            put16(512 - 2 * (records.count + 1), UInt16(cursor))
            return node
        }
        func makeKey(parentID: UInt32, name: String) -> Data {
            let nb = Array(MacRomanCodec.encodeWithReplacement(name).prefix(31))
            var k = Data([UInt8(6 + nb.count), 0])
            k.appendUInt32BE(parentID)
            k.append(UInt8(nb.count))
            k.append(contentsOf: nb)
            if k.count % 2 != 0 { k.append(0) }
            return k
        }
        let macTs = ClassicMacDate.macTimestamp(from: Date(timeIntervalSince1970: 943_920_000))
        func makeDir(parentID: UInt32, id: UInt32, name: String, valence: UInt16, label: Int = 0) -> Data {
            var rec = makeKey(parentID: parentID, name: name)
            var b = Data(count: 70)
            b[0] = 1
            b[4] = UInt8(valence >> 8); b[5] = UInt8(valence & 0xFF)
            for (i, byte) in id.bigEndianBytes.enumerated() { b[6 + i] = byte }
            for (i, byte) in macTs.bigEndianBytes.enumerated() { b[10 + i] = byte; b[14 + i] = byte }
            var fi = FinderInfo(isDirectory: true)
            fi.finderFlags.setLabelColor(label)
            let fiData = fi.data
            b.replaceSubrange(22..<38, with: fiData.prefix(16))
            b.replaceSubrange(38..<54, with: fiData.suffix(16))
            rec.append(b)
            return rec
        }
        func makeFile(parentID: UInt32, id: UInt32, name: String, type: String, creator: String, label: Int = 0,
                      dataLen: Int, rsrcLen: Int, dataExt: (UInt16, UInt16), rsrcExt: (UInt16, UInt16)) -> Data {
            var rec = makeKey(parentID: parentID, name: name)
            var b = Data(count: 102)
            b[0] = 2
            var fi = FinderInfo(isDirectory: false)
            fi.fileType = Utilities.FourCharCode(type)
            fi.creator = Utilities.FourCharCode(creator)
            fi.finderFlags = [.hasBeenInited, .hasBundle]
            fi.finderFlags.setLabelColor(label)
            let fiData = fi.data
            b.replaceSubrange(4..<20, with: fiData.prefix(16))
            b.replaceSubrange(56..<72, with: fiData.suffix(16))
            func p32(_ o: Int, _ v: UInt32) {
                for (i, byte) in v.bigEndianBytes.enumerated() { b[o + i] = byte }
            }
            p32(20, id); p32(26, UInt32(dataLen)); p32(30, UInt32(((dataLen + 511) / 512) * 512))
            p32(36, UInt32(rsrcLen)); p32(40, UInt32(((rsrcLen + 511) / 512) * 512))
            p32(44, macTs); p32(48, macTs)
            b[74] = UInt8(dataExt.0 >> 8); b[75] = UInt8(dataExt.0 & 0xFF)
            b[76] = UInt8(dataExt.1 >> 8); b[77] = UInt8(dataExt.1 & 0xFF)
            b[86] = UInt8(rsrcExt.0 >> 8); b[87] = UInt8(rsrcExt.0 & 0xFF)
            b[88] = UInt8(rsrcExt.1 >> 8); b[89] = UInt8(rsrcExt.1 & 0xFF)
            rec.append(b)
            return rec
        }

        writeBlocks(startBlock: 10, data: readmeData)
        writeBlocks(startBlock: 14, data: appData)
        writeBlocks(startBlock: 18, data: rsrcData)

        // Empty Extents Overflow (block 0)
        writeBlocks(startBlock: 0, data: makeHeaderNode(firstLeaf: 0, lastLeaf: 0, totalNodes: 1, numRecs: 0))

        // Catalog B-Tree (blocks 1..3: header + 2 leaves)
        let leaf1 = makeLeafNode(fLink: 2, bLink: 0, records: [
            makeDir(parentID: 2, id: 16, name: "Utilities", valence: 2, label: 5),
            makeDir(parentID: 2, id: 17, name: "Documentation", valence: 1, label: 0),
            makeFile(parentID: 2, id: 18, name: "StuffIt Expander", type: "APPL", creator: "SITx", label: 6,
                     dataLen: appData.count, rsrcLen: rsrcData.count, dataExt: (14, 2), rsrcExt: (18, rsrcBlocks)),
        ])
        let leaf2 = makeLeafNode(fLink: 0, bLink: 1, records: [
            makeFile(parentID: 2, id: 19, name: "Read Me First", type: "TEXT", creator: "ttxt", label: 0,
                     dataLen: readmeData.count, rsrcLen: 0, dataExt: (10, 2), rsrcExt: (0, 0)),
            makeFile(parentID: 16, id: 20, name: "ResEdit 2.1.3", type: "APPL", creator: "RSED", label: 2,
                     dataLen: appData.count, rsrcLen: rsrcData.count, dataExt: (14, 2), rsrcExt: (18, rsrcBlocks)),
            makeFile(parentID: 16, id: 21, name: "Disk Copy 4.2", type: "APPL", creator: "dCpy", label: 0,
                     dataLen: appData.count, rsrcLen: 0, dataExt: (14, 2), rsrcExt: (0, 0)),
            makeFile(parentID: 17, id: 22, name: "Release Notes", type: "TEXT", creator: "ttxt", label: 0,
                     dataLen: readmeData.count, rsrcLen: 0, dataExt: (10, 2), rsrcExt: (0, 0)),
        ])
        writeBlocks(startBlock: 1, data: makeHeaderNode(firstLeaf: 1, lastLeaf: 2, totalNodes: 3, numRecs: 7))
        writeBlocks(startBlock: 2, data: leaf1)
        writeBlocks(startBlock: 3, data: leaf2)

        // MDB at offset 1024
        let mdb = 1024
        writeBE16(mdb, 0x4244)
        writeBE32(mdb + 2, macTs); writeBE32(mdb + 6, macTs)
        writeBE16(mdb + 12, 2); writeBE16(mdb + 18, UInt16(totalAllocBlocks))
        writeBE32(mdb + 20, UInt32(blockSize)); writeBE16(mdb + 28, UInt16(firstAllocSector))
        writeBE32(mdb + 30, 30); writeBE16(mdb + 34, 38)
        let vn = Array("StuffIt Expander 5.5".utf8)
        img[mdb + 36] = UInt8(vn.count)
        for (i, b) in vn.enumerated() { img[mdb + 37 + i] = b }
        writeBE32(mdb + 130, 512); writeBE16(mdb + 134, 0); writeBE16(mdb + 136, 1)
        writeBE32(mdb + 146, 1536); writeBE16(mdb + 150, 1); writeBE16(mdb + 152, 3)

        // Wrap in Disk Copy 4.2 header
        var dc42 = Data(count: 84)
        dc42[0] = UInt8(vn.count)
        for (i, b) in vn.enumerated() { dc42[1 + i] = b }
        for (i, b) in UInt32(img.count).bigEndianBytes.enumerated() { dc42[64 + i] = b }
        for (i, b) in ClassicMacCRC.diskCopy42Checksum(img).bigEndianBytes.enumerated() { dc42[72 + i] = b }
        dc42[80] = 0x03; dc42[81] = 0x22; dc42[82] = 0x01; dc42[83] = 0x00
        return dc42 + img
    }

    static func runArchivesCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(10)
        appState.stopDiscovery()
        appState.showMainWindow = false

        // 1. Read-Only HFS Disk Image Browser (List View with expanded folder + Type/Creator + Resource Fork icon)
        let dc42Data = buildDemoDiskCopy42Image()
        if let volume = try? HFSVolume.parse(dc42Data) {
            appState.openDiskImage(
                volume: volume,
                sourceName: "stuffit_expander_5.5.img",
                sourceLocation: "Quadra 800 — Macintosh HD"
            )
            if let diskSession = appState.diskImageSessions.first {
                diskSession.viewMode = .list
                if let utilDir = diskSession.items.first(where: { $0.name == "Utilities" }) {
                    diskSession.toggleFolderExpanded(utilDir)
                }
                if let expApp = diskSession.items.first(where: { $0.name == "StuffIt Expander" }) {
                    diskSession.selectedNodeIDs = [expApp.nodeID]
                }
                SetWindowFocus.now("###diskimage_\(diskSession.id)")
                await waitFrames(450)
                await snap("01-hfs-disk-image-list.png", in: outputDir, focusedOnly: true)

                // 2. Icon View of the same HFS Disk Image
                diskSession.viewMode = .icon
                await waitFrames(350)
                await snap("02-hfs-disk-image-icons.png", in: outputDir, focusedOnly: true)

                // 2b. Disk Image inline Content Viewer (text) & Resource Viewer (3-pane ResEdit)
                if let readme = diskSession.items.first(where: { $0.name == "Read Me First" }) {
                    diskSession.openContentViewer(for: readme)
                    SetWindowFocus.now("###dimg_text_\(diskSession.id)")
                    await waitFrames(350)
                    await snap("02b-hfs-disk-image-content-viewer.png", in: outputDir, focusedOnly: true)
                    diskSession.closeContentViewer()
                }
                if let expApp = diskSession.items.first(where: { $0.name == "StuffIt Expander" }) {
                    diskSession.openResourceViewer(for: expApp)
                    SetWindowFocus.now("###dimg_rsrc_\(diskSession.id)")
                    await waitFrames(350)
                    await snap("02c-hfs-disk-image-resource-viewer.png", in: outputDir, focusedOnly: true)
                    diskSession.closeResourceViewer()
                }

                diskSession.isOpen = false
                await waitFrames(150)
            }
        }

        // 3. Platinum Finder window with Classic Mac archive files & Context Menu open
        let baseDate = Date(timeIntervalSince1970: 943_920_000)
        let archiveItems: [AFPFileInfo] = [
            makeDemoItem(nodeID: 10, parentID: 2, name: "Applications", isDir: true, label: 5, loc: (24, 18), offspring: 8, modDate: baseDate),
            makeDemoItem(nodeID: 11, parentID: 2, name: "MacTCP_2.0.6.sit", isDir: false, type: "SITD", creator: "SIT!", label: 0, loc: (132, 18), dataLen: 184_320, rsrcLen: 4096, modDate: baseDate),
            makeDemoItem(nodeID: 12, parentID: 2, name: "ResEdit_2.1.3.hqx", isDir: false, type: "TEXT", creator: "BnHq", label: 0, loc: (240, 18), dataLen: 612_400, rsrcLen: 0, modDate: baseDate),
            makeDemoItem(nodeID: 13, parentID: 2, name: "System_7.5.3.bin", isDir: false, type: "mBIN", creator: "MACS", label: 0, loc: (348, 18), dataLen: 1_474_688, rsrcLen: 0, modDate: baseDate),
            makeDemoItem(nodeID: 14, parentID: 2, name: "StuffIt_5.5.img", isDir: false, type: "dImg", creator: "dCpy", label: 6, loc: (24, 108), dataLen: 1_474_644, rsrcLen: 0, modDate: baseDate),
            makeDemoItem(nodeID: 15, parentID: 2, name: "SimpleText", isDir: false, type: "APPL", creator: "ttxt", label: 0, loc: (132, 108), dataLen: 4096, rsrcLen: 1837, modDate: baseDate),
        ]
        let client = AFPClient(transport: DemoNoOpAFPTransport())
        let session = BrowserSession(
            client: client,
            volumeID: 1,
            volumeName: "Macintosh HD",
            serverName: "Quadra 800",
            ownsVolume: false
        )
        var volInfo = AFPVolumeInfo()
        volInfo.volumeID = 1
        volInfo.name = "Macintosh HD"
        volInfo.totalBytes = 2_147_483_648
        volInfo.freeBytes = 1_932_735_283
        session.volumeInfo = volInfo
        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 80, left: 80, bottom: 440, right: 640)
        session.directoryFinderInfo = dirFI
        session.items = archiveItems
        session.rebuildListRows()
        session.viewMode = .icon
        session.selectedNodeIDs = [11] // MacTCP_2.0.6.sit
        appState.browserSessions = [session]
        SetWindowFocus.now("###browser_\(session.id)")
        await waitFrames(300)
        session.demoOpenContextMenuNodeID = 11
        await waitFrames(300)
        await snap("03-finder-archive-context-menu.png", in: outputDir, focusedOnly: true)
        session.isOpen = false
        appState.browserSessions = []
        await waitFrames(150)

        // 4. Settings -> Finder tab showing Classic Mac Archives auto-decode checkbox
        appState.openFinderIntegrationWindow()
        await waitFrames(350)
        await snap("04-settings-finder-archives.png", in: outputDir, focusedOnly: true)
        appState.showSettings = false
        await waitFrames(150)
        PlatformBridge.exitProcess(0)
    }

    // MARK: - Finder-Style Quick Look Capture (Issue #357)

    /// Captures Light & Dark 2x Retina screenshots of Finder-style Spacebar Quick Look open
    /// alongside File Browser (SimpleText, PICT, System 7 Sound waveform, Disk Image summary
    /// with "Open in Browser", and Fallback Info Card) plus Disk Image Browser Quick Look.
    static func runQuickLookCaptureSequence(appState: AppState, outputDir: URL) async {
        appState.selectScheme(0) // Classic Mac OS 9 Platinum
        appState.stopDiscovery()
        appState.bonjourBrowser.clearResults()
        appState.showMainWindow = false

        let baseDate = Date(timeIntervalSince1970: 943_920_000) // Nov 30, 1999
        let (stylText, _) = buildDemoSimpleTextPair()
        let demoRsrc = buildDemoResourceFork()
        var pictFile = Data(count: 512)
        pictFile.append(buildDemoPICTResource())
        let diskImageData = buildDemoDiskCopy42Image()

        let items: [AFPFileInfo] = [
            makeDemoItem(nodeID: 10, parentID: 2, name: "Applications", isDir: true, label: 4, loc: (24, 14), offspring: 8, modDate: baseDate),
            makeDemoItem(nodeID: 20, parentID: 2, name: "Read Me First", isDir: false, type: "TEXT", creator: "ttxt", label: 0, loc: (132, 14), dataLen: Int64(stylText.count), rsrcLen: Int64(demoRsrc.count), modDate: baseDate.addingTimeInterval(3600)),
            makeDemoItem(nodeID: 21, parentID: 2, name: "Platinum Banner.pict", isDir: false, type: "PICT", creator: "ttxt", label: 6, loc: (240, 14), dataLen: Int64(pictFile.count), rsrcLen: 0, modDate: baseDate.addingTimeInterval(1800)),
            makeDemoItem(nodeID: 22, parentID: 2, name: "Sosumi Chime", isDir: false, type: "sfil", creator: "movr", label: 2, loc: (348, 14), dataLen: 0, rsrcLen: Int64(demoRsrc.count), modDate: baseDate.addingTimeInterval(-1200)),
            makeDemoItem(nodeID: 23, parentID: 2, name: "MacOS9_Utilities.img", isDir: false, type: "dImg", creator: "dCpy", label: 5, loc: (24, 100), dataLen: Int64(diskImageData.count), rsrcLen: 0, modDate: baseDate.addingTimeInterval(-7200)),
            makeDemoItem(nodeID: 24, parentID: 2, name: "SimpleText", isDir: false, type: "APPL", creator: "ttxt", label: 0, loc: (132, 100), dataLen: 4096, rsrcLen: Int64(demoRsrc.count), modDate: baseDate),
        ]

        let dataForks: [UInt32: Data] = [
            20: stylText,
            21: pictFile,
            23: diskImageData,
            24: Data(repeating: 0x4E, count: 4096),
        ]
        let rsrcForks: [UInt32: Data] = [
            20: demoRsrc,
            22: demoRsrc,
            24: demoRsrc,
        ]
        let demoReader = QuickLookForkReader(
            readDataFork: { item, maxLen in
                guard let d = dataForks[item.nodeID] else { return nil }
                return d.count > maxLen ? Data(d.prefix(maxLen)) : d
            },
            readResourceFork: { item, maxLen in
                guard let d = rsrcForks[item.nodeID] else { return nil }
                return d.count > maxLen ? Data(d.prefix(maxLen)) : d
            }
        )

        let client = AFPClient(transport: DemoNoOpAFPTransport())
        let session = BrowserSession(
            client: client,
            volumeID: 1,
            volumeName: "Macintosh HD",
            serverName: "PowerMac G4",
            ownsVolume: false
        )
        var volInfo = AFPVolumeInfo()
        volInfo.volumeID = 1
        volInfo.name = "Macintosh HD"
        volInfo.totalBytes = 4_294_967_296
        volInfo.freeBytes = 2_847_391_744
        session.volumeInfo = volInfo
        var dirFI = FinderInfo(isDirectory: true)
        dirFI.windowRect = (top: 60, left: 40, bottom: 440, right: 560)
        session.directoryFinderInfo = dirFI
        session.items = items
        session.viewMode = .list
        session.rebuildListRows()
        appState.browserSessions = [session]

        let modes: [(AppearanceMode, String)] = [
            (.light, "light"),
            (.dark, "dark"),
        ]

        for (mode, suffix) in modes {
            appState.selectAppearanceMode(mode)
            await waitFrames(200)

            // 1. Quick Look SimpleText ('TEXT' + 'styl') alongside File Browser
            session.selectedNodeIDs = [20]
            session.quickLook.open(item: items[1], wherePath: session.quickLookWherePath, reader: demoReader)
            SetWindowFocus.now("###textviewer_\(session.id)")
            await waitFrames(400)
            await snap("ql-01-simpletext-\(suffix).png", in: outputDir)

            // 2. Quick Look QuickDraw PICT alongside File Browser
            session.selectedNodeIDs = [21]
            session.quickLook.open(item: items[2], wherePath: session.quickLookWherePath, reader: demoReader)
            SetWindowFocus.now("###textviewer_\(session.id)")
            await waitFrames(400)
            await snap("ql-02-pict-\(suffix).png", in: outputDir)

            // 3. Quick Look System 7 Sound ('sfil' / 'snd ') with waveform & Play/Stop
            session.selectedNodeIDs = [22]
            session.quickLook.open(item: items[3], wherePath: session.quickLookWherePath, reader: demoReader)
            SetWindowFocus.now("###textviewer_\(session.id)")
            await waitFrames(400)
            await snap("ql-03-sound-\(suffix).png", in: outputDir)

            // 4. Quick Look Disk Image summary card with "Open in Browser"
            session.selectedNodeIDs = [23]
            session.quickLook.open(item: items[4], wherePath: session.quickLookWherePath, reader: demoReader)
            SetWindowFocus.now("###textviewer_\(session.id)")
            await waitFrames(400)
            await snap("ql-04-diskimage-\(suffix).png", in: outputDir)

            // 5. Quick Look Application / Binary Fallback Info Card
            session.selectedNodeIDs = [24]
            session.quickLook.open(item: items[5], wherePath: session.quickLookWherePath, reader: demoReader)
            SetWindowFocus.now("###textviewer_\(session.id)")
            await waitFrames(400)
            await snap("ql-05-fallback-info-\(suffix).png", in: outputDir)
        }

        session.closeContentViewer()
        session.isOpen = false
        appState.browserSessions = []

        // 6. Quick Look inside Disk Image Browser (Light & Dark)
        if let hfsVol = try? HFSVolume.parse(diskImageData) {
            appState.openDiskImage(volume: hfsVol, sourceName: "MacOS9_Utilities.img", sourceLocation: "PowerMac G4 — Macintosh HD:")
            if let diskSession = appState.diskImageSessions.first {
                diskSession.viewMode = .list
                diskSession.rebuildListRows()
                if let readme = diskSession.items.first(where: { $0.name == "Read Me First" }) {
                    for (mode, suffix) in modes {
                        appState.selectAppearanceMode(mode)
                        diskSession.selectedNodeIDs = [readme.nodeID]
                        diskSession.openQuickLook(for: readme)
                        SetWindowFocus.now("###dimg_text_\(diskSession.id)")
                        await waitFrames(400)
                        await snap("ql-06-disk-browser-\(suffix).png", in: outputDir)
                    }
                }
                diskSession.closeContentViewer()
                diskSession.isOpen = false
            }
        }

        await waitFrames(150)
        PlatformBridge.exitProcess(0)
    }

}
