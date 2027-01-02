// MacClipboardCodec.swift
// ClassicMacFormats
//
// Shared Classic Macintosh <-> modern host clipboard model, lossless text/image converters
// (UTF-8 <-> MacRoman + LF <-> CR; PNG <-> QuickDraw PICT v2), and Scrap Manager binary
// buffer codec shared across PPCToolbox, TimbuktuProtocol, CLI, GUI, and MCP.
//
// Authoritative specifications:
// - *Inside Macintosh: More Macintosh Toolbox*, Chapter 2 "Scrap Manager":
//   - Scrap flavor buffer layout: concatenated `[OSType: 4B BE][byteLength: 4B BE][data][0..1 pad]`
//     with even-byte alignment per flavor (`(byteLength & 1) == 1` appends 1 pad byte).
// - Verified against Timbuktu Pro 5.0 `pef_2_Host.ScreenSharingHost.ppc.pef` (`FUN_10009f70`,
//   `FUN_1000a138`, `FUN_1000a2f8`) and `ScreenShare_Client_DropIn.pef` (`FUN_10022f88`,
//   `FUN_10023150`, `FUN_10023310`).
// - *Inside Macintosh: Imaging with QuickDraw*, Appendix A (QuickDraw PICT v2).
// - Unicode Consortium Mac OS Roman mapping (System 8.5+ with 0xDB Euro).

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
import Utilities

// MARK: - Scrap Flavor Model

/// A single Classic Macintosh Scrap Manager flavor entry (`'TEXT'`, `'PICT'`, `'styl'`, etc.).
///
/// Wire representation (*Inside Macintosh: More Macintosh Toolbox*, Ch. 2 "Scrap Manager";
/// verified in Timbuktu Pro 5.0 `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x1000a138`):
/// - `+0..+3`: 4-byte big-endian `OSType` (`type`)
/// - `+4..+7`: 4-byte big-endian unpadded payload length (`data.count`)
/// - `+8..`: payload bytes, padded with 1 zero byte on the wire when `data.count` is odd.
public struct MacScrapFlavor: Equatable, Sendable {
    /// Well-known Classic Mac OS Scrap Manager `'TEXT'` flavor (`0x54455854`, MacRoman + CR).
    public static let typeTEXT: UInt32 = 0x5445_5854
    /// Well-known Classic Mac OS Scrap Manager `'PICT'` flavor (`0x50494354`, QuickDraw Picture).
    public static let typePICT: UInt32 = 0x5049_4354
    /// Well-known Classic Mac OS Scrap Manager `'styl'` flavor (`0x7374796C`, TextEdit `StScrpRec`).
    public static let typeStyl: UInt32 = 0x7374_796C
    /// UTF-16 Unicode text flavor (`'utxt' = 0x75747874`, Mac OS 8.5–9.2.2).
    public static let typeUtxt: UInt32 = 0x7574_7874
    /// UTF-8 text flavor (`'utf8' = 0x75746638`).
    public static let typeUtf8: UInt32 = 0x7574_6638

    /// Big-endian 32-bit Mac `OSType` code (e.g. `0x54455854` for `'TEXT'`).
    public let type: UInt32
    /// Raw unpadded flavor payload bytes.
    public let data: Data

    /// Create a Scrap Manager flavor entry from a numeric `OSType`.
    public init(type: UInt32, data: Data) {
        self.type = type
        self.data = data
    }

    /// Create a Scrap Manager flavor entry from a 4-character MacRoman code (e.g. `"TEXT"`, `"PICT"`).
    public init?(typeCode: String, data: Data) {
        guard let encoded = MacRomanCodec.encode(typeCode), encoded.count == 4 else {
            return nil
        }
        let s = encoded.startIndex
        let raw = (UInt32(encoded[s]) << 24)
            | (UInt32(encoded[s + 1]) << 16)
            | (UInt32(encoded[s + 2]) << 8)
            | UInt32(encoded[s + 3])
        self.type = raw
        self.data = data
    }

    /// Printable 4-character MacRoman representation of `type` (e.g. `"TEXT"`, `"PICT"`),
    /// or hex (`"0xXXXXXXXX"`) if any byte is non-printable.
    public var typeCode: String {
        let bytes: [UInt8] = [
            UInt8((type >> 24) & 0xFF),
            UInt8((type >> 16) & 0xFF),
            UInt8((type >> 8) & 0xFF),
            UInt8(type & 0xFF),
        ]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 != 0x7F }),
           let decoded = MacRomanCodec.decode(Data(bytes)) {
            return decoded
        }
        let digits: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F"]
        let hex = bytes.map { "\(digits[Int($0 >> 4)])\(digits[Int($0 & 0x0F)])" }.joined()
        return "0x\(hex)"
    }
}

// MARK: - Unified Host/Classic Clipboard Content

/// Decoded clipboard snapshot exchanging text and/or images between a modern host
/// (UTF-8 + LF text, PNG images) and a Classic Macintosh (MacRoman + CR `'TEXT'`, QuickDraw `'PICT'`).
public struct MacClipboardContent: Equatable, Sendable {
    /// Host-normalized UTF-8 text (`\n` line endings), if text was present on the clipboard.
    public let text: String?
    /// Host-normalized PNG image bytes, if a `PICT` or PNG image was present.
    public let pngImage: Data?
    /// The JPEG file inside a `PICT` that holds nothing else to draw, as QuickTime programs make them. There is no
    /// JPEG decoder here, so ``pngImage`` is `nil` then, and the app's image loader has to convert it.
    public let jpegImage: Data?
    /// Width in pixels of ``pngImage`` or ``jpegImage``.
    public let imageWidth: Int?
    /// Height in pixels of ``pngImage`` or ``jpegImage``.
    public let imageHeight: Int?
    /// Raw Classic Mac Scrap Manager flavors preserved verbatim (when pulled from Classic Mac OS
    /// or pre-encoded for push).
    public let rawFlavors: [MacScrapFlavor]

    /// Creates a clipboard snapshot.
    public init(
        text: String? = nil,
        pngImage: Data? = nil,
        jpegImage: Data? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil,
        rawFlavors: [MacScrapFlavor] = []
    ) {
        self.text = text
        self.pngImage = pngImage
        self.jpegImage = jpegImage
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.rawFlavors = rawFlavors
    }

    /// The image as it can be saved to a file or handed on: ``pngImage``, or else ``jpegImage``.
    public var imageFile: (data: Data, formatName: String, mimeType: String)? {
        if let pngImage { return (pngImage, "PNG", "image/png") }
        return jpegImage.map { ($0, "JPEG", "image/jpeg") }
    }

    /// True if neither text, an image, nor raw flavors are present.
    public var isEmpty: Bool {
        text == nil && pngImage == nil && jpegImage == nil && rawFlavors.isEmpty
    }

    /// True if a PNG image is present, the only kind that can be sent to a Classic Mac.
    public var hasImage: Bool {
        pngImage != nil
    }

    /// True if a text payload is present.
    public var hasText: Bool {
        text != nil
    }

    /// Compact human-readable summary for status labels and CLI/MCP logs.
    public var summaryDescription: String {
        var parts: [String] = []
        if let text {
            parts.append("text (\(text.count) chars)")
        }
        if let png = pngImage {
            if let w = imageWidth, let h = imageHeight {
                parts.append("image \(w)x\(h) (\(png.count) B PNG)")
            } else {
                parts.append("image (\(png.count) B PNG)")
            }
        } else if let jpeg = jpegImage {
            let size = if let w = imageWidth, let h = imageHeight { " \(w)x\(h)" } else { "" }
            parts.append("image\(size) (\(jpeg.count) B JPEG)")
        }
        if parts.isEmpty && !rawFlavors.isEmpty {
            let codes = rawFlavors.map { "'\($0.typeCode)' (\($0.data.count) B)" }.joined(separator: ", ")
            parts.append(codes)
        }
        return parts.isEmpty ? "empty" : parts.joined(separator: " + ")
    }
}

// MARK: - Clipboard Codec Errors

/// Errors raised when decoding malformed Classic Mac Scrap Manager buffers or unsupported images.
public enum MacClipboardCodecError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Scrap buffer ended mid-header or mid-flavor payload.
    case truncatedScrapBuffer(expected: Int, available: Int)
    /// Flavor length exceeds safety bounds.
    case flavorTooLarge(typeCode: String, length: UInt32)
    /// Host PNG could not be decoded or converted into QuickDraw PICT v2.
    case imageConversionFailed(String)

    public var description: String {
        switch self {
        case .truncatedScrapBuffer(let expected, let available):
            return "Truncated Classic Mac Scrap buffer (expected \(expected) bytes, got \(available))"
        case .flavorTooLarge(let typeCode, let length):
            return "Scrap flavor '\(typeCode)' length \(length) exceeds maximum limit"
        case .imageConversionFailed(let reason):
            return "Clipboard image conversion failed: \(reason)"
        }
    }
}

// MARK: - Lossless Format & Scrap Buffer Codec

/// Lossless bidirectional converters between modern host clipboard formats (UTF-8/LF, PNG)
/// and Classic Macintosh Scrap Manager / Apple Event formats (`'TEXT'` MacRoman/CR, `'PICT'` v2).
public enum MacClipboardCodec {
    /// Maximum single scrap flavor size accepted during decoding (32 MiB).
    public static let maxFlavorSize: UInt32 = 32 * 1024 * 1024

    // MARK: Text Conversion (UTF-8 / LF <-> MacRoman / CR)

    /// Converts Classic Mac OS `'TEXT'` bytes (MacRoman with CR `0x0D` line endings) into a
    /// modern host UTF-8 `String` with LF (`\n`) line endings.
    ///
    /// Handles `\r\n` (CRLF) cleanly without doubling newlines, and maps all 256 MacRoman
    /// byte values losslessly via ``MacRomanCodec/decode(_:)-6u2d2``.
    public static func classicTextToHostUTF8(_ data: Data) -> String {
        let decoded = MacRomanCodec.decode(data) ?? ""
        return normalizeLineEndingsToLF(decoded)
    }

    /// Converts a modern host UTF-8 `String` into Classic Mac OS `'TEXT'` bytes (MacRoman with
    /// CR `0x0D` line endings).
    ///
    /// Normalizes both `\r\n` and `\n` to `\r` (`0x0D`) before encoding via
    /// ``MacRomanCodec/encodeWithReplacement(_:replacement:)`` so Classic Mac text editors
    /// (SimpleText, BBEdit, TeachText, HyperCard) display paragraphs natively.
    public static func hostUTF8ToClassicText(_ text: String, replacement: UInt8 = 0x3F) -> Data {
        let crText = normalizeLineEndingsToCR(text)
        return MacRomanCodec.encodeWithReplacement(crText, replacement: replacement)
    }

    /// Converts all `\r\n` and `\r` line breaks to Unix `\n` (`0x0A`).
    public static func normalizeLineEndingsToLF(_ text: String) -> String {
        guard text.unicodeScalars.contains("\r") else { return text }
        var out = String()
        out.reserveCapacity(text.utf8.count)
        var iter = text.unicodeScalars.makeIterator()
        var pendingCR = false
        while let scalar = iter.next() {
            if pendingCR {
                pendingCR = false
                if scalar == "\n" {
                    // CRLF -> single LF
                    out.unicodeScalars.append("\n")
                    continue
                } else {
                    out.unicodeScalars.append("\n")
                }
            }
            if scalar == "\r" {
                pendingCR = true
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        if pendingCR {
            out.unicodeScalars.append("\n")
        }
        return out
    }

    /// Converts all `\r\n` and `\n` line breaks to Classic Mac `\r` (`0x0D`).
    public static func normalizeLineEndingsToCR(_ text: String) -> String {
        guard text.unicodeScalars.contains("\n") else { return text }
        var out = String()
        out.reserveCapacity(text.utf8.count)
        var iter = text.unicodeScalars.makeIterator()
        var pendingCR = false
        while let scalar = iter.next() {
            if pendingCR {
                pendingCR = false
                if scalar == "\n" {
                    // CRLF -> single CR
                    out.unicodeScalars.append("\r")
                    continue
                } else {
                    out.unicodeScalars.append("\r")
                }
            }
            if scalar == "\r" {
                pendingCR = true
            } else if scalar == "\n" {
                out.unicodeScalars.append("\r")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        if pendingCR {
            out.unicodeScalars.append("\r")
        }
        return out
    }

    // MARK: Image Conversion (QuickDraw PICT <-> PNG)

    /// Converts Classic Mac OS QuickDraw `'PICT'` bytes (with or without a 512-byte file header)
    /// into a standard host PNG image plus pixel dimensions.
    ///
    /// Uses ``MacPICTDecoder/decode(_:hasFileHeader:)`` and ``MacIconParser/encodePNG(rgba:width:height:)``.
    /// If the PICT holds only a PNG in a `CompressedQuickTime` (`0x8200`) opcode, returns it directly.
    ///
    /// Returns `nil` for a picture that is only a JPEG (see ``classicPICTToHostJPEG(_:)``) or another QuickTime
    /// format: those are not decoded here, and the empty canvas is not the picture. A JPEG beside other content is
    /// drawn as a crossed box.
    public static func classicPICTToHostPNG(_ pictData: Data) -> (png: Data, width: Int, height: Int)? {
        guard var decoded = MacPICTDecoder.decode(pictData) else {
            return nil
        }
        if let embedded = decoded.embeddedImageData {
            return decoded.embeddedImageFormat == "PNG" ? (embedded, decoded.width, decoded.height) : nil
        }
        if !decoded.embeddedImages.isEmpty {
            var pixelsLeft = MacPICTDecoder.maxPixels
            let images = decoded.embeddedImages.map { file -> DecodedPICTImage? in
                guard pixelsLeft > 0, let image = try? MacPNGDecoder.decode(file) else { return nil }
                pixelsLeft -= image.width * image.height
                return DecodedPICTImage(rgba: image.rgba, width: image.width, height: image.height)
            }
            if images.contains(where: { $0 != nil }) {
                decoded = MacPICTDecoder.decode(pictData, embeddedImages: images) ?? decoded
            }
        }
        // Beside an unknown QuickTime image there can be drawings, and often a text for Macs without QuickTime.
        if decoded.embeddedImageFormat != nil, decoded.rgba.allSatisfy({ $0 == 255 }) { return nil }
        guard let png = MacIconParser.encodePNG(
            rgba: Data(decoded.rgba),
            width: decoded.width,
            height: decoded.height
        ) else {
            return nil
        }
        return (png, decoded.width, decoded.height)
    }

    /// Returns the JPEG file of a QuickDraw `'PICT'` that holds nothing else, in a `CompressedQuickTime` (`0x8200`) opcode.
    public static func classicPICTToHostJPEG(_ pictData: Data) -> (jpeg: Data, width: Int, height: Int)? {
        guard let decoded = MacPICTDecoder.decode(pictData), decoded.embeddedImageFormat == "JPEG",
              let jpeg = decoded.embeddedImageData else { return nil }
        return (jpeg, decoded.width, decoded.height)
    }

    /// Converts a modern host PNG image into raw Classic Mac OS Scrap Manager QuickDraw `'PICT'`
    /// Extended Version 2 bytes (no 512-byte file header).
    ///
    /// Decodes the PNG via pure-Swift ``MacPNGDecoder`` and encodes via ``MacPICTEncoder``.
    public static func hostPNGToClassicPICT(_ pngData: Data) throws -> Data {
        let decoded: DecodedPNGImage
        do {
            decoded = try MacPNGDecoder.decode(pngData)
        } catch {
            throw MacClipboardCodecError.imageConversionFailed("\(error)")
        }
        guard let pict = MacPICTEncoder.encode(
            rgba: decoded.rgba,
            width: decoded.width,
            height: decoded.height,
            includeFileHeader: false
        ) else {
            throw MacClipboardCodecError.imageConversionFailed(
                "Could not encode \(decoded.width)x\(decoded.height) image as QuickDraw PICT v2"
            )
        }
        return pict
    }

    // MARK: Classic Mac OS Scrap Manager Buffer Framing

    /// Encodes one or more ``MacScrapFlavor`` records into the raw Classic Mac OS Scrap Manager
    /// byte stream used by `InfoScrap()->scrapHandle` and Timbuktu Pro Service 4 (`clipboard`).
    ///
    /// Wire layout (*Inside Macintosh: More Macintosh Toolbox*, Ch. 2 "Scrap Manager"; verified
    /// in Timbuktu Pro 5.0 `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x10009f70` & `0x1000a138`):
    /// - Each flavor is `[OSType: 4B BE][byteLength: 4B BE][data: byteLength B][pad: 0 or 1 zero B]`
    ///   where odd `byteLength` adds 1 zero pad byte for 16-bit alignment.
    /// - Returns both the concatenated scrap `data` and `maxFlavorBytes` (the maximum even-padded
    ///   payload length of any single flavor, matching `FUN_10009f70`).
    public static func encodeScrapBuffer(_ flavors: [MacScrapFlavor]) -> (data: Data, maxFlavorBytes: UInt32) {
        var totalEstimate = 0
        for f in flavors {
            totalEstimate += 8 + f.data.count + (f.data.count & 1)
        }
        var out = [UInt8]()
        out.reserveCapacity(totalEstimate)
        var maxFlavorBytes: UInt32 = 0

        for flavor in flavors {
            let len = UInt32(flavor.data.count)
            // 4-byte OSType BE
            out.append(UInt8((flavor.type >> 24) & 0xFF))
            out.append(UInt8((flavor.type >> 16) & 0xFF))
            out.append(UInt8((flavor.type >> 8) & 0xFF))
            out.append(UInt8(flavor.type & 0xFF))
            // 4-byte unpadded byteLength BE
            out.append(UInt8((len >> 24) & 0xFF))
            out.append(UInt8((len >> 16) & 0xFF))
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
            // Flavor bytes
            out.append(contentsOf: flavor.data)
            // Even-byte pad (`if (len & 1) == 1`, verified in FUN_10009f70 & FUN_1000a138)
            var paddedLen = len
            if (len & 1) != 0 {
                out.append(0x00)
                paddedLen &+= 1
            }
            if paddedLen > maxFlavorBytes {
                maxFlavorBytes = paddedLen
            }
        }
        return (Data(out), maxFlavorBytes)
    }

    /// Decodes a raw Classic Mac OS Scrap Manager buffer into its constituent ``MacScrapFlavor`` entries.
    ///
    /// Verified against Timbuktu Pro 5.0 `pef_2_Host.ScreenSharingHost.ppc.pef @ 0x1000a138`
    /// (`FSRead(4 type)` + `FSRead(4 len)` + `FSRead(len + (len & 1))` → `PutScrap(len, type, buf)`).
    public static func decodeScrapBuffer(_ data: Data) throws -> [MacScrapFlavor] {
        let bytes = [UInt8](data)
        var offset = 0
        var flavors: [MacScrapFlavor] = []

        while offset < bytes.count {
            guard offset + 8 <= bytes.count else {
                throw MacClipboardCodecError.truncatedScrapBuffer(
                    expected: offset + 8,
                    available: bytes.count
                )
            }
            let type = (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
            let length = (UInt32(bytes[offset + 4]) << 24)
                | (UInt32(bytes[offset + 5]) << 16)
                | (UInt32(bytes[offset + 6]) << 8)
                | UInt32(bytes[offset + 7])
            offset += 8

            let flavorPlaceholder = MacScrapFlavor(type: type, data: Data())
            guard length <= maxFlavorSize else {
                throw MacClipboardCodecError.flavorTooLarge(
                    typeCode: flavorPlaceholder.typeCode,
                    length: length
                )
            }

            let unpaddedLen = Int(length)
            guard offset + unpaddedLen <= bytes.count else {
                throw MacClipboardCodecError.truncatedScrapBuffer(
                    expected: offset + unpaddedLen,
                    available: bytes.count
                )
            }
            let payload = Data(bytes[offset..<(offset + unpaddedLen)])
            flavors.append(MacScrapFlavor(type: type, data: payload))
            offset += unpaddedLen

            // Skip optional 1-byte even alignment pad (if present before EOF; FUN_1000a138 accepts
            // eofErr (-39) on the trailing pad byte of the final flavor).
            if (unpaddedLen & 1) != 0 && offset < bytes.count {
                offset += 1
            }
        }
        return flavors
    }

    // MARK: High-Level Conversion Between MacClipboardContent and Scrap Flavors

    /// Converts a list of Classic Mac Scrap Manager flavors into a host-friendly ``MacClipboardContent``,
    /// automatically decoding `'TEXT'`/`'utxt'`/`'utf8'` and `'PICT'` flavors.
    public static func content(fromScrapFlavors flavors: [MacScrapFlavor]) -> MacClipboardContent {
        var text: String?
        // Prefer 'TEXT' (universal Classic Mac), fall back to 'utf8' or 'utxt' if 'TEXT' is absent.
        if let textFlavor = flavors.first(where: { $0.type == MacScrapFlavor.typeTEXT }) {
            text = classicTextToHostUTF8(textFlavor.data)
        } else if let utf8Flavor = flavors.first(where: { $0.type == MacScrapFlavor.typeUtf8 }),
                  let decoded = String(data: utf8Flavor.data, encoding: .utf8) {
            text = normalizeLineEndingsToLF(decoded)
        } else if let utxtFlavor = flavors.first(where: { $0.type == MacScrapFlavor.typeUtxt }),
                  let decoded = String(data: utxtFlavor.data, encoding: .utf16BigEndian) {
            text = normalizeLineEndingsToLF(decoded)
        }

        var pngImage: Data?
        var jpegImage: Data?
        var width: Int?
        var height: Int?
        if let pict = flavors.first(where: { $0.type == MacScrapFlavor.typePICT })?.data {
            if let converted = classicPICTToHostPNG(pict) {
                (pngImage, width, height) = converted
            } else if let converted = classicPICTToHostJPEG(pict) {
                (jpegImage, width, height) = converted
            }
        }

        return MacClipboardContent(
            text: text,
            pngImage: pngImage,
            jpegImage: jpegImage,
            imageWidth: width,
            imageHeight: height,
            rawFlavors: flavors
        )
    }

    /// Converts a host ``MacClipboardContent`` into Classic Mac Scrap Manager flavors ready for
    /// Timbuktu Service 4 (`clipboard`) or Apple Event transmission.
    ///
    /// If `content.rawFlavors` is already populated and neither `text` nor `pngImage` is set,
    /// returns `rawFlavors` verbatim. Otherwise encodes `text` as `'TEXT'` (MacRoman + CR) and
    /// `pngImage` as `'PICT'` (QuickDraw Extended Version 2).
    public static func scrapFlavors(from content: MacClipboardContent) throws -> [MacScrapFlavor] {
        var flavors: [MacScrapFlavor] = []
        if let text = content.text {
            flavors.append(MacScrapFlavor(type: MacScrapFlavor.typeTEXT, data: hostUTF8ToClassicText(text)))
        }
        if let png = content.pngImage {
            let pict = try hostPNGToClassicPICT(png)
            flavors.append(MacScrapFlavor(type: MacScrapFlavor.typePICT, data: pict))
        }
        if flavors.isEmpty && !content.rawFlavors.isEmpty {
            return content.rawFlavors
        }
        return flavors
    }
}
