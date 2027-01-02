// ImageWriterPrinters.swift
// PAPProtocol
//
// The ImageWriter II and LQ, as printers and as virtual ones.
//
// References:
// - `AppleTalk ImageWriter` v7.0.1 (`PRER`/`IWRX`, `STR -4096`, `PDEF 5`) and *Apple ImageWriter II Technical
//   Reference Manual* (Addison-Wesley, 1986).
// - `LQ AppleTalk ImageWriter` v7.0.1 (`PRER`/`BWRX`, `STR -4096`, `PDEF 5`) and *Apple ImageWriter LQ Reference
//   Manual* (Addison-Wesley, 1988).
// - `docs/reverse-engineering/05-printers.md`.

public import Foundation

extension ClassicPrinterType {
    /// Apple ImageWriter II, a dot matrix printer with 9 pins, of which graphics use 8.
    public static let imageWriterII = ClassicPrinterType(
        token: "imagewriter", otherTokens: ["imagewriter2", "imagewriterii", "iw", "iw2"],
        displayName: "ImageWriter II",
        nbpType: "ImageWriter", recognizedNBPTypes: ["ImageWriter II"],
        kind: .dotMatrix, pagesPerMinute: 2, usesBinaryPAPStatus: true,
        // `ESC n`: 72 dpi, 8 inches wide. The form feed after the last band has to start on the same sheet, else it
        // ejects the next one. So one band of 8 rows stays free.
        jobFormat: .raster(RasterPrinterFormat(
            width: 576, height: 720, dpi: 72, sheetEdges: { _ in 8 },
            text: { VintagePrinterEncoder.encodeTextForImageWriterII($0) },
            page: { VintagePrinterEncoder.encodeImageForImageWriterII($0, colorMode: $1, pitch: .extended72, paper: $2) }
        )),
        virtual: VirtualPrinter(
            name: "AfterTalk ImageWriter II", socket: 250, fileExtension: "iw2",
            idleStatusBytes: ImageWriterStatusBitmask.idleColor, busyStatusBytes: ImageWriterStatusBitmask.busyColor,
            decode: { data, options, onPage in
                let options = ImageWriterDecoderOptions(model: .imageWriterII, greenBarPaper: options.greenBarPaper)
                return (try ImageWriterDecoder(options: options).decode(data, limits: .streaming, onPage: onPage).isTruncated, nil)
            }
        )
    )

    /// Apple ImageWriter LQ, a dot matrix printer with 27 pins, of which graphics use 24.
    public static let imageWriterLQ = ClassicPrinterType(
        token: "lq", otherTokens: ["imagewriterlq", "iwlq"],
        displayName: "ImageWriter LQ",
        nbpType: "LQ", recognizedNBPTypes: ["ImageWriter LQ"],
        kind: .dotMatrix, pagesPerMinute: 2, usesBinaryPAPStatus: true,
        // `ESC C`: 216 dpi, 6.67 inches wide. One band stays free, as on the ImageWriter II.
        jobFormat: .raster(RasterPrinterFormat(
            width: 1440, height: 2160, dpi: 216, sheetEdges: { _ in 24 },
            text: { VintagePrinterEncoder.encodeTextForImageWriterLQ($0) },
            page: { VintagePrinterEncoder.encodeImageForImageWriterLQ($0, colorMode: $1, paper: $2) }
        )),
        virtual: VirtualPrinter(
            name: "AfterTalk ImageWriter LQ", socket: 249, fileExtension: "iwlq",
            idleStatusBytes: ImageWriterStatusBitmask.idleColor, busyStatusBytes: ImageWriterStatusBitmask.busyColor,
            queries: .imageWriterLQ,
            decode: { data, options, onPage in
                let options = ImageWriterDecoderOptions(model: .imageWriterLQ, greenBarPaper: options.greenBarPaper)
                return (try ImageWriterDecoder(options: options).decode(data, limits: .streaming, onPage: onPage).isTruncated, nil)
            }
        )
    )
}

/// The two status bytes that an ImageWriter sends to a Mac, one bit for each condition.
///
/// From the driver `AppleTalk ImageWriter` v7.0.1 (`PDEF 5` `FUN_0000137a`, `0x137a..0x150e`) and `LQ
/// AppleTalk ImageWriter` v7.0.1 (`PDEF 5`, `0x1710..0x173e`).
///
/// Unlike PostScript LaserWriters (which return ASCII `"status: idle"`), ImageWriter II
/// and LQ AppleTalk drivers test individual MSB-first bits of the PAP `Status` /
/// `OpenConnReply` payload via QuickDraw `_BitTst` (`0xA85D`) relative to the 4-byte ATP
/// unused header + 1-byte Pascal length:
/// - **Byte 0 (`A4 + 5`, `_BitTst` bits `0x28..0x2D`):**
///   - `0x80` (bit `0x28`): Color ribbon installed
///   - `0x40` (bit `0x29`): Sheet feeder installed
///   - `0x20` (bit `0x2A`): Out of paper -> Alert `-8178` (`0xE00E`)
///   - `0x10` (bit `0x2B`): Cover open -> Alert `-8177` (`0xE00F`)
///   - `0x08` (bit `0x2C`): Printer off-line / deselected -> Alert `-8175` (`0xE011`)
///   - `0x04` (bit `0x2D`): Paper jam / sheet feeder empty -> Alert `-8176` (`0xE010`)
/// - **Byte 1 (`A4 + 6`, `_BitTst` bit `0x30`):**
///   - `0x80` (bit `0x30`): Printer busy / waiting -> Dialog `-8171` (`0xE015`)
///
/// Sending ASCII `"status: idle"` sets Byte 0 to `'s'` (`0x73 = 0b0111_0011`), asserting
/// Sheet Feeder + Out of Paper + Cover Open and causing real Classic Mac drivers to abort.
public enum ImageWriterStatusBitmask {
    /// Byte 0 bit 7 (`0x80`, `_BitTst` bit `0x28`): 4-color CMYK ribbon installed.
    public static let colorRibbonBit: UInt8 = 0x80
    /// Byte 0 bit 6 (`0x40`, `_BitTst` bit `0x29`): Cut-sheet feeder installed.
    public static let sheetFeederBit: UInt8 = 0x40
    /// Byte 0 bit 5 (`0x20`, `_BitTst` bit `0x2A`): Out of paper fault (Alert `-8178`).
    public static let outOfPaperBit: UInt8 = 0x20
    /// Byte 0 bit 4 (`0x10`, `_BitTst` bit `0x2B`): Cover open fault (Alert `-8177`).
    public static let coverOpenBit: UInt8 = 0x10
    /// Byte 0 bit 3 (`0x08`, `_BitTst` bit `0x2C`): Printer off-line / deselected (Alert `-8175`).
    public static let offlineBit: UInt8 = 0x08
    /// Byte 0 bit 2 (`0x04`, `_BitTst` bit `0x2D`): Paper jam / sheet feeder empty (Alert `-8176`).
    public static let paperJamBit: UInt8 = 0x04
    /// Byte 1 bit 7 (`0x80`, `_BitTst` bit `0x30`): Printer busy / waiting (Dialog `-8171`).
    public static let busyBit: UInt8 = 0x80

    /// Idle ImageWriter II / LQ with 4-color ribbon installed (`[0x80, 0x00]`).
    public static let idleColor = Data([colorRibbonBit, 0x00])
    /// Idle ImageWriter II / LQ with monochrome black ribbon (`[0x00, 0x00]`).
    public static let idleMonochrome = Data([0x00, 0x00])
    /// Busy ImageWriter II / LQ with 4-color ribbon installed (`[0x80, 0x80]`).
    public static let busyColor = Data([colorRibbonBit, busyBit])
    /// Busy ImageWriter II / LQ with monochrome black ribbon (`[0x00, 0x80]`).
    public static let busyMonochrome = Data([0x00, busyBit])

    /// What keeps the printer from printing, according to byte 0 of its status.
    public static func faults(in byte0: UInt8) -> [String] {
        [
            (outOfPaperBit, "Out of Paper"), (coverOpenBit, "Cover Open"), (offlineBit, "Offline"), (paperJamBit, "Paper Jam"),
        ].filter { byte0 & $0.0 != 0 }.map(\.1)
    }

    /// The flags in words, such as "Ready", "Busy" or "Out of Paper, Cover Open".
    ///
    /// `nil` for anything else, such as a status that is a text: flags are two bytes, and leave all bits that have no
    /// meaning at 0.
    public static func describe(_ status: Data) -> String? {
        let bytes = Array(status)
        guard bytes.count == 2, bytes[0] & 0x03 == 0, bytes[1] & ~busyBit == 0 else { return nil }
        let faults = faults(in: bytes[0])
        guard faults.isEmpty else { return faults.joined(separator: ", ") }
        return bytes[1] & busyBit != 0 ? "Busy" : "Ready"
    }

    /// Construct a 2-byte binary PAP status payload from hardware state flags
    /// (`AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_0000137a`).
    public static func encode(
        colorRibbon: Bool = true,
        sheetFeeder: Bool = false,
        outOfPaper: Bool = false,
        coverOpen: Bool = false,
        offline: Bool = false,
        paperJam: Bool = false,
        busy: Bool = false
    ) -> Data {
        var byte0: UInt8 = 0
        if colorRibbon { byte0 |= colorRibbonBit }
        if sheetFeeder { byte0 |= sheetFeederBit }
        if outOfPaper { byte0 |= outOfPaperBit }
        if coverOpen { byte0 |= coverOpenBit }
        if offline { byte0 |= offlineBit }
        if paperJam { byte0 |= paperJamBit }
        let byte1: UInt8 = busy ? busyBit : 0x00
        return Data([byte0, byte1])
    }
}
