// StyleWriterDecoder.swift
// PAPProtocol
//
// Pure-Swift, WASI-safe job analyzer and decoder for Apple Color StyleWriter /
// GrayShare / PrinterShare print jobs received over AppleTalk PAP.
//
// Specification & Protocol Scope Notes:
// - Apple StyleWriter II and Color StyleWriter (1500, 2200, 2400, 2500, Pro) were
//   QuickDraw host-based inkjet printers (built on Canon BubbleJet / HP-derived engines)
//   that lacked an onboard PostScript interpreter.
// - On AppleTalk networks, these printers were exposed either via Apple's *GrayShare* /
//   *ColorShare* (PrinterShare extension on a host Mac) or the optional *Color StyleWriter
//   LocalTalk Module*, advertising NBP entity types `"Color StyleWriter"`, `"StyleWriter"`,
//   or `"GrayShare"` over standard PAP (*Inside AppleTalk, 2nd Ed.*, Ch. 10 pp. 10-4–10-16).
// - Protocol scope & limitations:
//   1. Full NBP registration, PAP `SendStatus`/`Status`, `OpenConn`/`SendData`/`EOF`
//      spooling, and raw job capture are supported for all StyleWriter/GrayShare clients.
//   2. If the incoming PAP payload is a PCL3/BubbleJet raster stream (`ESC E` / `ESC *`)
//      or plain text (e.g., from `aft print send` or diagnostic tools), ``StyleWriterDecoder``
//      renders crisp RGBA pages ready for PNG/PDF/CUPS output.
//   3. Proprietary Apple PrinterShare/GrayShare compressed QuickDraw spool streams
//      (which vary across System 7 / Mac OS 8 driver releases and have no public Apple wire
//      specification) are detected cleanly, summarized with header diagnostics, and preserved
//      losslessly as raw `.swraw` spool captures via ``PrintOutputBackend``.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Detected stream format inside a StyleWriter / GrayShare PAP job.
public enum StyleWriterStreamFormat: String, Sendable, Equatable {
    /// Embedded HP PCL3 raster stream (e.g., Color StyleWriter Pro / compatible drivers).
    case pcl3Raster
    /// Printable plain text (e.g., diagnostic or CLI text print job).
    case plainText
    /// Proprietary Apple GrayShare / ColorShare / Canon BubbleJet binary spool stream
    /// (captured losslessly as `.swraw`).
    case proprietarySpool
}

/// Output produced by ``StyleWriterDecoder/decode(_:)``.
public struct StyleWriterDecodeResult: Equatable, Sendable {
    /// Detected payload format inside the PAP job.
    public let detectedFormat: StyleWriterStreamFormat
    /// Rendered RGBA pages when the stream could be decoded (`.pcl3Raster` or `.plainText`),
    /// or empty when the stream is an opaque `.proprietarySpool` that must be saved raw.
    public let pages: [RasterPage]
    /// Human-readable summary suitable for logs and GUI job details.
    public let summary: String
    /// Original raw bytes received over PAP.
    public let rawByteCount: Int

    public init(
        detectedFormat: StyleWriterStreamFormat,
        pages: [RasterPage],
        summary: String,
        rawByteCount: Int
    ) {
        self.detectedFormat = detectedFormat
        self.pages = pages
        self.summary = summary
        self.rawByteCount = rawByteCount
    }
}

/// Analyzer and decoder for Apple Color StyleWriter / GrayShare PAP jobs.
///
/// Inspects the leading bytes of the received PAP data stream without regexes to
/// classify the job as PCL3 raster, plain text, or proprietary PrinterShare/GrayShare
/// binary spool data.
public struct StyleWriterDecoder: Sendable {
    /// Resolution used when rendering plain-text StyleWriter jobs (default 144 dpi).
    public let textDPI: Int

    /// Create a StyleWriter / GrayShare decoder.
    public init(textDPI: Int = 144) {
        self.textDPI = max(72, textDPI)
    }

    /// Analyze and (when supported) render a StyleWriter / GrayShare PAP job stream.
    public func decode(_ data: Data) -> StyleWriterDecodeResult {
        guard !data.isEmpty else {
            return StyleWriterDecodeResult(
                detectedFormat: .proprietarySpool,
                pages: [],
                summary: "Empty StyleWriter job (0 bytes)",
                rawByteCount: 0
            )
        }

        // 1. Check for PCL3 escape sequences (`ESC E` or `ESC *` / `ESC &`) used by
        //    Color StyleWriter Pro (HP DeskJet-based engine) or PCL3 test senders.
        if looksLikePCL3(data) {
            let pclResult = PCL3Decoder().decode(data)
            if !pclResult.pages.isEmpty {
                return StyleWriterDecodeResult(
                    detectedFormat: .pcl3Raster,
                    pages: pclResult.pages,
                    summary: "Decoded StyleWriter PCL3 stream (\(pclResult.pages.count) page(s), \(pclResult.resolutionDPI) dpi)",
                    rawByteCount: data.count
                )
            }
        }

        // 2. Check for printable plain text (no NUL bytes, predominantly ASCII printable/whitespace).
        if looksLikePlainText(data) {
            let pageW = Int((8.5 * Double(textDPI)).rounded())
            let pageH = Int((11.0 * Double(textDPI)).rounded())
            let marginX = Int((0.5 * Double(textDPI)).rounded())
            let marginY = Int((0.5 * Double(textDPI)).rounded())
            let charAdvance = max(8, textDPI / 10)
            let lineHeight = max(12, textDPI / 6)
            let scaleX = max(1, charAdvance / 8)
            let scaleY = max(1, textDPI / 72)

            var pages: [RasterPage] = []
            var page = RasterPage(width: pageW, height: pageH, dpiX: textDPI, dpiY: textDPI)
            var x = marginX
            var y = marginY

            for byte in data {
                switch byte {
                case 0x0D:
                    x = marginX
                case 0x0A:
                    x = marginX
                    y += lineHeight
                    if y + lineHeight > pageH - marginY && page.hasInk {
                        pages.append(page)
                        page = RasterPage(width: pageW, height: pageH, dpiX: textDPI, dpiY: textDPI)
                        y = marginY
                    }
                case 0x0C:
                    if page.hasInk {
                        pages.append(page)
                        page = RasterPage(width: pageW, height: pageH, dpiX: textDPI, dpiY: textDPI)
                    }
                    x = marginX
                    y = marginY
                case 0x09:
                    let col = max(0, (x - marginX) / charAdvance)
                    x = marginX + ((col / 8) + 1) * 8 * charAdvance
                default:
                    if byte >= 0x20 {
                        if x + charAdvance > pageW - marginX {
                            x = marginX
                            y += lineHeight
                        }
                        page.drawGlyph(
                            byte: byte,
                            originX: x,
                            originY: y,
                            scaleX: scaleX,
                            scaleY: scaleY,
                            color: .black
                        )
                        x += charAdvance
                    }
                }
            }
            if page.hasInk || pages.isEmpty {
                pages.append(page)
            }
            return StyleWriterDecodeResult(
                detectedFormat: .plainText,
                pages: pages,
                summary: "Rendered StyleWriter text job (\(pages.count) page(s))",
                rawByteCount: data.count
            )
        }

        // 3. Proprietary Apple GrayShare / ColorShare / Canon BJ binary raster spool stream.
        let headerHex = data.prefix(8).map { b in
            let hi = (b >> 4) & 0x0F
            let lo = b & 0x0F
            let hexChars: [UInt8] = Array("0123456789ABCDEF".utf8)
            return String(decoding: [hexChars[Int(hi)], hexChars[Int(lo)]], as: UTF8.self)
        }.joined(separator: " ")
        return StyleWriterDecodeResult(
            detectedFormat: .proprietarySpool,
            pages: [],
            summary: "Captured raw StyleWriter/GrayShare spool (\(data.count) bytes, header: \(headerHex))",
            rawByteCount: data.count
        )
    }

    private func looksLikePCL3(_ data: Data) -> Bool {
        let scan = data.prefix(64)
        var prevWasESC = false
        for b in scan {
            if prevWasESC {
                if b == 0x45 || b == 0x2A || b == 0x26 { // ESC E, ESC *, ESC &
                    return true
                }
                prevWasESC = false
            } else if b == 0x1B {
                prevWasESC = true
            }
        }
        return false
    }

    private func looksLikePlainText(_ data: Data) -> Bool {
        let sample = data.prefix(512)
        guard !sample.isEmpty else { return false }
        var printable = 0
        for b in sample {
            if b == 0x00 || b == 0x1B {
                return false
            }
            if (b >= 0x20 && b <= 0x7E) || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D {
                printable += 1
            }
        }
        return Double(printable) / Double(sample.count) >= 0.90
    }
}
