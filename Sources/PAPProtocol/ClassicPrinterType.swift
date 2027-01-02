// ClassicPrinterType.swift
// PAPProtocol
//
// Classic AppleTalk printer profiles, NBP entity type mappings, and default
// PAP Session Listening Socket (SLS) assignments.
//
// Specification references:
// - Inside AppleTalk, Second Edition (1990), Chapter 7: Name Binding Protocol (NBP),
//   "Entity Names" (pp. 7-4–7-5): object:type@zone fields (<= 32 MacRoman bytes,
//   case-insensitive matching).
// - Inside AppleTalk, Second Edition (1990), Chapter 10: Printer Access Protocol (PAP),
//   "PAP Services" (p. 10-4), "The Protocol" (pp. 10-5–10-6), `SLInit` (p. 10-19):
//   PAP is NBP-type-agnostic and allows multiple PAP servers on one node, each bound
//   to a distinct SLS socket.
// - Inside AppleTalk, Second Edition (1990), Chapter 14: Print Spooling Architecture
//   (pp. 14-7–14-12): `"LaserWriter"` NBP type and distinction between PostScript DSC
//   printers (`LaserWriter`) and non-PostScript AppleTalk printers (ImageWriter, etc.).
// - Apple ImageWriter II Technical Reference Manual (Addison-Wesley, 1986) &
//   `AppleTalk ImageWriter` v7.0.1 (`PRER`/`IWRX`, `STR -4096`, `PDEF 5` `FUN_0000137a`):
//   NBP type `"ImageWriter"`, 2-byte binary PAP status bitmask tested via `_BitTst` (`0xA85D`).
// - Apple ImageWriter LQ Reference Manual (Addison-Wesley, 1988, ISBN 0-201-17751-X) &
//   `LQ AppleTalk ImageWriter` v7.0.1 (`PRER`/`BWRX`, `STR -4096`, `PDEF 5` `0x1710..0x173e`,
//   `FUN_00001820`/`0x1dac`/`0x1ce6`): NBP type `"LQ"`, 2-byte binary PAP status bitmask,
//   interactive `ESC ?` -> `"LQ[C][E/Fn][P]\r"` device ID query.
// - HP DeskWriter Series Mac OS Chooser Driver (`DW 3.1 (AppleTalk)`, `PRER`/`ZAM `,
//   `STR -4096`, `PDEF 100` `FUN_00000b3c`/`0d48`/`0dfc`): NBP type `"DeskWriter"`,
//   CR-terminated PAP status `"status:idle\r"` / `"status:busy\r"` with no space after `:`.
// - Apple Color StyleWriter / GrayShare (`Printer Share` v1.1.3 `INIT`/`pbc2` `CODE 12`/`13`,
//   `StyleWriter 1200` v2.1.1 / `Color SW 1500` & `2500` v2.2.1 `STR -9001`,
//   `Color SW Pro` v1.5.2 `PSEL -8192`): ADSP transport (NOT PAP!) with spaceless NBP types
//   `"StyleWriter1200"`, `"ColorStyleWriter2400"`, `"ColorStyleWriterPro"`.

// - EPSON Stylus with the LocalTalk card: NBP type `"EPSONLQ2"` (*AXIS OfficeBasic User's Manual*,
//   "Choosing a Printer": the value for Epson inkjets, next to `DeskWriter` for HP inkjets), ESC/P 2 data
//   (*EPSON ESC/P Reference Manual*, December 1997).

import AppleTalkCore
public import Foundation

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

/// Transport protocol spoken by a ``ClassicPrinterType`` on AppleTalk networks.
///
/// LaserWriter, ImageWriter II/LQ, and DeskWriter use PAP (ATP/DDP type 3; *Inside AppleTalk*
/// Ch. 10), whereas Apple's authentic Color StyleWriter / GrayShare (`Printer Share` v1.1.3
/// `CODE 13` `dspCLInit`/`dspCLListen`/`ocAccept`) runs exclusively over ADSP (DDP type 7;
/// *Inside AppleTalk* Ch. 12).
public enum ClassicPrinterTransport: String, Sendable, Equatable {
    /// Printer Access Protocol (ATP/DDP type 3; *Inside AppleTalk* Ch. 10).
    case pap
    /// AppleTalk Data Stream Protocol (DDP type 7; *Inside AppleTalk* Ch. 12) carrying
    /// Apple `Printer Share` v1.1.3 12-opcode GrayShare RPC (`0x00..0x17`).
    case adspGrayShare
    /// `BJ Backgrounder` on a Mac that shares a Canon printer, over ADSP (§4.6 of the printer notes).
    case canonADSP
    /// SC 880 sharing, direct ATP transactions (§4.7 of the printer notes).
    case epsonATP
}

/// Classic AppleTalk printer emulation and client target types supported over PAP, ADSP and ATP
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 10 pp. 10-4–10-6; Ch. 12; Ch. 14 pp. 14-7–14-12).
///
/// Each case encapsulates the printer's canonical NBP entity type string (Ch. 7 p. 7-4),
/// any secondary NBP alias types advertised or matched during discovery, default SLS/listener
/// socket for standalone multi-printer hosting, transport protocol (PAP, ADSP GrayShare or direct ATP),
/// binary or ASCII PAP status payload, and whether the printer speaks PostScript DSC 2.0 or
/// ImageWriter LQ interactive device queries.
public enum ClassicPrinterType: String, CaseIterable, Codable, Sendable, Hashable {
    /// PostScript LaserWriter (`"LaserWriter"` NBP type; *Inside AppleTalk* Ch. 10 p. 10-21, Ch. 14 p. 14-7).
    case laserWriter = "laserwriter"
    /// Apple ImageWriter II 9-pin (8-pin graphics) dot-matrix printer (`"ImageWriter"` NBP type).
    case imageWriterII = "imagewriter"
    /// Apple ImageWriter LQ 27-pin (24-pin 216 dpi graphics) dot-matrix printer (`"LQ"` NBP type).
    case imageWriterLQ = "lq"
    /// HP DeskWriter inkjet printer speaking HP PCL3 over PAP (`"DeskWriter"` NBP type).
    case deskWriter = "deskwriter"
    /// Apple Color StyleWriter / GrayShare network-shared QuickDraw inkjet (`"ColorStyleWriter2400"`
    /// / `"StyleWriter1200"` / `"ColorStyleWriterPro"` NBP types over ADSP).
    case styleWriter = "stylewriter"
    /// EPSON Stylus inkjet printer with a LocalTalk card or behind a print server (`"EPSONLQ2"` NBP type), which
    /// takes ESC/P 2 over PAP. AfterTalk prints to it, but doesn't pretend to be one (``canBeHosted``).
    case epsonStylus = "epson"
    /// SC 880 6.40E shared by EPSON Printer Server on Mac OS 9 (§4.7).
    case epsonShared = "sc880"
    /// Canon BJC-4550 shared by a Mac with Canon's own driver (`"BJC-4550.Backgrounder"` NBP type, §4.6 of the printer
    /// notes). AfterTalk prints to it, but doesn't pretend to be one (``canBeHosted``).
    case canonShared = "bjc4550"
    /// Apple Color StyleWriter 6500, a renamed HP DeskJet with its own LocalTalk port (`"ColorStyleWriter6000"` NBP
    /// type), which takes PCL 3 over PAP. AfterTalk prints to it, but doesn't pretend to be one (``canBeHosted``).
    case colorStyleWriter6500 = "csw6500"
    /// Apple Color StyleWriter 4100 and 4500, renamed HP DeskJets of the 600 series with their own LocalTalk port. Both
    /// have the NBP type `"ColorStyleWriter4000"` (§3.5 of the printer notes) and take PCL 3 over PAP. AfterTalk prints
    /// to them, but doesn't pretend to be one (``canBeHosted``).
    case colorStyleWriter4500 = "csw4500"
    /// Personal LaserWriter LS and 300 and LaserWriter Select 300, shared by a Mac (`"LWSelect300"` NBP type, from
    /// `LaserWriter 300` 1.2 on System 7.5.5). They don't know PostScript, and the Mac takes a print file for them
    /// over ADSP, as for a StyleWriter. AfterTalk prints to them, but doesn't pretend to be one (``canBeHosted``).
    case laserWriter300 = "lw300"

    /// Whether AfterTalk can also pretend to be such a printer. It can't read ESC/P 2, and what EPSON's Mac driver
    /// asks the printer before it prints is unknown.
    public var canBeHosted: Bool {
        switch self {
        case .laserWriter, .imageWriterII, .imageWriterLQ, .deskWriter, .styleWriter: true
        case .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .colorStyleWriter6500, .laserWriter300: false
        }
    }

    /// The printers that AfterTalk can pretend to be (``canBeHosted``).
    public static let hostable = allCases.filter(\.canBeHosted)

    /// Whether the printer describes its status in words. ImageWriters send two bytes of flags instead, and their
    /// drivers would read the letters of a text as faults (``ImageWriterStatusBitmask``).
    var hasTextStatus: Bool {
        self != .imageWriterII && self != .imageWriterLQ
    }

    /// Canonical NBP entity type string registered on the server's listening socket
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 7 pp. 7-4–7-5; Ch. 10 p. 10-19).
    ///
    /// Verified from Classic Mac OS driver resources:
    /// - `LaserWriter 8` v8.5.1 `STR -4096`: `"LaserWriter"`
    /// - `AppleTalk ImageWriter` v7.0.1 `STR -4096`: `"ImageWriter"`
    /// - `LQ AppleTalk ImageWriter` v7.0.1 `STR -4096`: `"LQ"`
    /// - `DW 3.1 (AppleTalk)` `STR -4096`: `"DeskWriter"`
    /// - `Color SW 2500` v2.2.1 `STR -9001` (`CODE -8224 Chooser` `0x10f2`): `"ColorStyleWriter2400"` (no spaces)
    public var nbpType: String {
        switch self {
        case .laserWriter: return "LaserWriter"
        case .imageWriterII: return "ImageWriter"
        case .imageWriterLQ: return "LQ"
        case .deskWriter: return "DeskWriter"
        case .styleWriter: return "ColorStyleWriter2400"
        case .epsonShared: return "EPSON Stylus COLOR 880"
        case .canonShared: return "BJC-4550.Backgrounder"
        case .epsonStylus: return "EPSONLQ2"
        case .colorStyleWriter4500: return "ColorStyleWriter4000"
        case .colorStyleWriter6500: return "ColorStyleWriter6000"
        case .laserWriter300: return "LWSelect300"
        }
    }

    /// Additional NBP alias types associated with this printer family (Ch. 7 p. 7-6, Ch. 10 p. 10-20 `PAPRegName`).
    ///
    /// For `.styleWriter`, verified from authentic Mac OS 8.0 Chooser drivers (`STR -9001` /
    /// `PSEL -8192` and `Printer Share` v1.1.3 `CODE 13`):
    /// - `StyleWriter 1200` v2.1.1 & `Color SW 1500` v2.2.1: `"StyleWriter1200"`
    /// - `Color SW 2200/2400/2500`: `"ColorStyleWriter2400"` (canonical `nbpType`)
    /// - `Color SW Pro` v1.5.2: `"ColorStyleWriterPro"`
    public var aliasNBPTypes: [String] {
        switch self {
        case .styleWriter:
            return ["StyleWriter1200", "ColorStyleWriterPro"]
        default:
            return []
        }
    }

    /// All NBP entity types recognized during discovery for this printer type (canonical first).
    ///
    /// `"StyleWriterII"` (seen on the network, from `Printer Share` 1.1.1 on System 7.5.5) is only for finding
    /// printers. AfterTalk's own virtual StyleWriter does not register it: Apple's `StyleWriter II` 1.2 would show
    /// that printer in the Chooser, but fails to print to it.
    public var allNBPTypes: [String] {
        [nbpType] + aliasNBPTypes + (self == .styleWriter ? ["StyleWriterII"] : [])
    }

    /// Every canonical and alias NBP entity type across all supported classic AppleTalk printers.
    public static let allSupportedNBPTypes: [String] = [
        "LaserWriter",
        "ImageWriter",
        "LQ",
        "DeskWriter",
        "ColorStyleWriter2400",
        "StyleWriter1200",
        "ColorStyleWriterPro",
        "StyleWriterII",
        "EPSONLQ2",
        "EPSON Stylus COLOR 880",
        "BJC-4550.Backgrounder",
        "ColorStyleWriter4000",
        "ColorStyleWriter6000",
        "LWSelect300",
    ]

    /// AppleTalk transport layer spoken by this printer family (PAP, ADSP GrayShare or direct ATP).
    public var transport: ClassicPrinterTransport {
        switch self {
        case .epsonShared: return .epsonATP
        case .canonShared: return .canonADSP
        case .styleWriter, .laserWriter300: return .adspGrayShare
        case .laserWriter, .imageWriterII, .imageWriterLQ, .deskWriter, .epsonStylus, .colorStyleWriter4500, .colorStyleWriter6500:
            return .pap
        }
    }

    /// Human-readable display name for UI labels, job logs, and CLI output.
    public var displayName: String {
        switch self {
        case .laserWriter: return "LaserWriter"
        case .imageWriterII: return "ImageWriter II"
        case .imageWriterLQ: return "ImageWriter LQ"
        case .deskWriter: return "DeskWriter"
        case .styleWriter: return "Color StyleWriter"
        case .epsonShared: return "Shared EPSON SC 880"
        case .canonShared: return "Shared Canon BJC-4550"
        case .epsonStylus: return "EPSON Stylus"
        case .colorStyleWriter4500: return "Color StyleWriter 4100/4500"
        case .colorStyleWriter6500: return "Color StyleWriter 6500"
        case .laserWriter300: return "LaserWriter 300"
        }
    }

    /// Default virtual printer NBP object name (must fit within 32 MacRoman bytes per Ch. 7 p. 7-4).
    public var defaultPrinterName: String {
        switch self {
        case .laserWriter: return "AfterTalk LaserWriter"
        case .imageWriterII: return "AfterTalk ImageWriter II"
        case .imageWriterLQ: return "AfterTalk ImageWriter LQ"
        case .deskWriter: return "AfterTalk DeskWriter"
        case .styleWriter: return "AfterTalk StyleWriter"
        case .epsonShared: return "AfterTalk Shared EPSON SC 880"
        case .canonShared: return "AfterTalk Shared BJC-4550"
        case .epsonStylus: return "AfterTalk EPSON Stylus"
        case .colorStyleWriter4500: return "AfterTalk StyleWriter 4500"
        case .colorStyleWriter6500: return "AfterTalk StyleWriter 6500"
        case .laserWriter300: return "AfterTalk LaserWriter 300"
        }
    }

    /// Default standalone listening socket number in the dynamic/experimental range.
    ///
    /// Distinct per printer type so multiple virtual printers hosted simultaneously on one
    /// AppleTalk node never collide on DDP socket number (*Inside AppleTalk*, Ch. 10 p. 10-4).
    public var defaultSLSSocket: UInt8 {
        switch self {
        case .laserWriter: return 251 // 0xFB (PAPConstants.defaultSLSSocket)
        case .imageWriterII: return 250 // 0xFA
        case .imageWriterLQ: return 249 // 0xF9
        case .deskWriter: return 248 // 0xF8
        case .styleWriter: return 247 // 0xF7 (ADSP Connection Listener for GrayShare)
        case .epsonShared: return 243 // Unused (send only)
        case .canonShared: return 241 // 0xF1, unused (``canBeHosted``)
        case .epsonStylus: return 246 // 0xF6, unused (``canBeHosted``)
        case .colorStyleWriter6500: return 245 // 0xF5, unused (``canBeHosted``)
        case .laserWriter300: return 244 // 0xF4, unused (``canBeHosted``)
        case .colorStyleWriter4500: return 242 // 0xF2, unused (``canBeHosted``)
        }
    }

    /// Whether this printer type uses a raw 2-byte binary PAP status bitmask rather than an
    /// ASCII status string (`AppleTalk ImageWriter` / `LQ AppleTalk ImageWriter` v7.0.1
    /// `PDEF 5` `FUN_0000137a` `_BitTst`).
    public var usesBinaryPAPStatus: Bool {
        self == .imageWriterII || self == .imageWriterLQ
    }

    /// Default PAP idle status string for text-status printers (*Inside AppleTalk*, Ch. 10 p. 10-12).
    ///
    /// - `.laserWriter` (`PrintingLib` `STR# 1013`, `PPDLib.pef`): `"status: idle"`
    /// - `.deskWriter` (`DW 3.1` `PDEF 100` `FUN_00000b3c`/`0d48`/`0dfc`): `"status:idle\r"`
    ///   (CR-terminated with NO space after `:`, because `FUN_00000b3c` scans until `'\r'` and
    ///   `FUN_00000dfc` does not skip whitespace before checking `'i'`/`'b'`).
    /// - `.imageWriterII` / `.imageWriterLQ`: real drivers read binary bytes from
    ///   ``defaultIdleStatusBytes`` (`[0x80, 0x00]`), not this human-readable string.
    public var defaultIdleStatus: String {
        switch self {
        case .laserWriter: return "status: idle"
        case .imageWriterII: return "status: idle"
        case .imageWriterLQ: return "status: idle"
        case .deskWriter: return "status:idle\r"
        case .styleWriter, .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .laserWriter300: return "status: idle"
        case .colorStyleWriter6500: return "status:idle;"
        }
    }

    /// Default PAP busy status string for text-status printers (*Inside AppleTalk*, Ch. 10 p. 10-12).
    ///
    /// - `.laserWriter` (`PrintingLib` `STR# 1013`): `"status: busy; source: AppleTalk"`
    /// - `.deskWriter` (`DW 3.1` `PDEF 100` `FUN_00000d48`): `"status:busy\r"` (CR-terminated, no space)
    /// - `.imageWriterII` / `.imageWriterLQ`: real drivers read binary bytes from
    ///   ``defaultBusyStatusBytes`` (`[0x80, 0x80]`), not this human-readable string.
    public var defaultBusyStatus: String {
        switch self {
        case .laserWriter: return "status: busy; source: AppleTalk"
        case .imageWriterII: return "status: busy"
        case .imageWriterLQ: return "status: busy"
        case .deskWriter: return "status:busy\r"
        case .styleWriter, .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .laserWriter300: return "status: busy"
        case .colorStyleWriter6500: return "status:busy;"
        }
    }

    /// Authentic wire-level PAP idle status bytes returned in `Status` and `OpenConnReply`
    /// (placed immediately after the 1-byte Pascal length prefix; *Inside AppleTalk* Ch. 10 p. 10-12).
    ///
    /// - `.imageWriterII` / `.imageWriterLQ`: `[0x80, 0x00]` (color ribbon installed, no faults, idle;
    ///   `PDEF 5` `FUN_0000137a` `_BitTst` bit `0x28`).
    /// - `.deskWriter`: `"status:idle\r"` (`PDEF 100` `FUN_00000b3c`/`0d48`/`0dfc`).
    /// - `.laserWriter`: `"status: idle"` (`PPDLib.pef`, `STR# 1013`).
    public var defaultIdleStatusBytes: Data {
        switch self {
        case .imageWriterII, .imageWriterLQ:
            return ImageWriterStatusBitmask.idleColor
        case .deskWriter, .colorStyleWriter6500:
            return Data(defaultIdleStatus.utf8)
        case .laserWriter:
            return Data("status: idle".utf8)
        case .styleWriter, .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .laserWriter300:
            return Data("status: idle".utf8)
        }
    }

    /// Authentic wire-level PAP busy status bytes returned in `Status` and `OpenConnReply`
    /// while a job is active.
    ///
    /// - `.imageWriterII` / `.imageWriterLQ`: `[0x80, 0x80]` (color ribbon + busy bit `0x30`;
    ///   `PDEF 5` `FUN_0000137a`).
    /// - `.deskWriter`: `"status:busy\r"` (`PDEF 100` `FUN_00000d48`).
    /// - `.laserWriter`: `"status: busy; source: AppleTalk"` (`STR# 1013`).
    public var defaultBusyStatusBytes: Data {
        switch self {
        case .imageWriterII, .imageWriterLQ:
            return ImageWriterStatusBitmask.busyColor
        case .deskWriter, .colorStyleWriter6500:
            return Data(defaultBusyStatus.utf8)
        case .laserWriter:
            return Data("status: busy; source: AppleTalk".utf8)
        case .styleWriter, .epsonStylus, .epsonShared, .canonShared, .colorStyleWriter4500, .laserWriter300:
            return Data("status: busy".utf8)
        }
    }

    /// Default raw spool file extension when saving undecoded printer streams.
    public var rawFileExtension: String {
        switch self {
        case .laserWriter: return "ps"
        case .imageWriterII: return "iw2"
        case .imageWriterLQ: return "iwlq"
        case .deskWriter, .colorStyleWriter4500, .colorStyleWriter6500: return "pcl"
        case .styleWriter, .epsonShared, .canonShared, .laserWriter300: return "swraw"
        case .epsonStylus: return "escp2"
        }
    }

    /// Whether this printer type participates in PostScript DSC 2.0/3.0 interactive queries
    /// (`%%?BeginQuery:` / `%%?EndQuery:`).
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 14 p. 14-12, PostScript DSC query blocks are
    /// specific to PostScript printers (`LaserWriter`); binary dot-matrix/PCL3/StyleWriter
    /// streams must never be intercepted as PostScript queries.
    public var supportsPostScriptDSCQueries: Bool {
        self == .laserWriter
    }

    /// Whether this printer type responds to the ImageWriter LQ interactive `ESC ?` (`0x1B 0x3F`)
    /// bidirectional device identification query with `"LQ[C][E/Fn][P]\r"`.
    ///
    /// Verified from `LQ AppleTalk ImageWriter` v7.0.1 `PDEF 5` (`FUN_00001820`, `FUN_00001dac`
    /// at job start, and `FUN_00001ce6` at job end): without a CR-terminated `"LQ..."` reply,
    /// the driver aborts with Alert `-8136` (`0xE038`).
    public var supportsImageWriterLQDeviceQuery: Bool {
        self == .imageWriterLQ
    }

    /// Whether this printer type responds to HP DeskWriter 3.1+ bidirectional PCL3 status/model
    /// queries over PAP (`ESC * r 0 K`, `ESC * r + 2 K`, `ESC * r + 3 K`).
    ///
    /// Verified from `DW 3.1 (AppleTalk)` (`PRER/ZAM `, SHA-256 `e033ad2f...`) `PDEF 100`
    /// (`entry_0`, `FUN_000010e0`, `FUN_00001140`, `FUN_000015ba`) and `CODE 8157` (`FUN_00000590`,
    /// `FUN_000008a2`, `FUN_00000c10`, model table `0xeaa..0xeb9`): after opening a PAP job and
    /// posting an async `PAPRead`, the driver sends `ESC * r 0 K` (model ID), `ESC * r + 2 K`
    /// (cartridge/pen status), and `ESC * r + 3 K` (50-nozzle test), stalling on
    /// `"Waiting for DeskWriter ...; status: printing."` until answered with CR-terminated
    /// `ESC \ <id> k <len> K <payload>\r` frames.
    public var supportsDeskWriterDeviceQuery: Bool {
        self == .deskWriter
    }
    /// Parse a CLI token (case-insensitive) into a ``ClassicPrinterType``.
    ///
    /// Accepts canonical names, authentic spaceless NBP types, and backwards-compatible shorthands:
    /// - `laserwriter`, `lw`, `postscript`, `ps`
    /// - `imagewriter`, `imagewriter2`, `imagewriterii`, `iw`, `iw2`
    /// - `lq`, `imagewriterlq`, `iwlq`
    /// - `deskwriter`, `dw`, `pcl`, `pcl3`
    /// - `stylewriter`, `stylewriter1200`, `colorstylewriter`, `colorstylewriter2400`,
    ///   `colorstylewriter2500`, `colorstylewriter1500`, `colorstylewriterpro`, `grayshare`,
    ///   `sw`, `sw1200`, `csw2400`, `cswpro`
    /// - `sc880` (EPSON Printer Server)
    /// - `bjc4550` (Canon BJ Backgrounder)
    /// - `epson`, `epsonstylus`, `epsonlq2`, `escp2`
    /// - `csw4500`, `csw4100`, `colorstylewriter4100`, `colorstylewriter4500`, `colorstylewriter4000`
    /// - `csw6500`, `colorstylewriter6500`, `colorstylewriter6000`
    /// - `lw300`, `laserwriter300`, `laserwriterls`, `laserwriterselect300`, `lwselect300`
    public static func from(cliToken raw: String) -> ClassicPrinterType? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: " ", with: "")
        switch normalized {
        case "laserwriter", "lw", "postscript", "ps":
            return .laserWriter
        case "imagewriter", "imagewriter2", "imagewriterii", "iw", "iw2":
            return .imageWriterII
        case "lq", "imagewriterlq", "iwlq":
            return .imageWriterLQ
        case "deskwriter", "dw", "pcl", "pcl3":
            return .deskWriter
        case "stylewriter", "stylewriter1200", "stylewriterii",
             "colorstylewriter", "colorstylewriter1500", "colorstylewriter2200",
             "colorstylewriter2400", "colorstylewriter2500", "colorstylewriterpro",
             "grayshare", "printershare", "sw", "sw1200", "csw2400", "cswpro":
            return .styleWriter
        case "sc880": return .epsonShared
        case "bjc4550", "bjc-4550": return .canonShared
        case "epson", "epsonstylus", "epsonlq2", "escp2":
            return .epsonStylus
        case "csw4500", "csw4100", "colorstylewriter4100", "colorstylewriter4500", "colorstylewriter4000":
            return .colorStyleWriter4500
        case "csw6500", "colorstylewriter6500", "colorstylewriter6000":
            return .colorStyleWriter6500
        case "lw300", "laserwriter300", "laserwriterls", "laserwriterselect300", "lwselect300",
             "personallaserwriter300", "personallaserwriterls":
            return .laserWriter300
        default:
            return nil
        }
    }

    /// Match an AppleTalk NBP entity type string (case-insensitive per *Inside AppleTalk* Ch. 7 p. 7-4)
    /// to a ``ClassicPrinterType``.
    ///
    /// Recognizes both authentic Classic Mac OS spaceless GrayShare NBP types (`"StyleWriter1200"`,
    /// `"ColorStyleWriter2400"`, `"ColorStyleWriterPro"`) and legacy spaced aliases.
    public static func from(nbpType raw: String) -> ClassicPrinterType? {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "laserwriter", "laserwriter_cscp":
            return .laserWriter
        case "imagewriter", "imagewriter ii":
            return .imageWriterII
        case "lq", "imagewriter lq":
            return .imageWriterLQ
        case "deskwriter":
            return .deskWriter
        case "stylewriter1200", "stylewriterii", "colorstylewriter2400", "colorstylewriterpro",
             "colorstylewriter1500", "colorstylewriter2200", "colorstylewriter2500",
             "color stylewriter", "color stylewriter pro", "stylewriter", "grayshare":
            return .styleWriter
        case "epson stylus color 880": return .epsonShared
        case "bjc-4550.backgrounder": return .canonShared
        case "epsonlq2":
            return .epsonStylus
        case "colorstylewriter4000":
            return .colorStyleWriter4500
        case "colorstylewriter6000":
            return .colorStyleWriter6500
        case "lwselect300":
            return .laserWriter300
        default:
            return nil
        }
    }

    /// Derive a concrete per-printer NBP name from a shared base name (e.g., `"AfterTalk"` or
    /// `"AfterTalk LaserWriter"`), avoiding redundant suffixes like `"AfterTalk LaserWriter ImageWriter II"`.
    public func derivedPrinterName(fromBaseName baseName: String) -> String {
        let trimmed = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultPrinterName }
        // Strip a known trailing printer family suffix so a single base name produces clean peer names.
        let suffixes = [
            " Color StyleWriter 4100/4500",
            " Color StyleWriter 6500",
            " LaserWriter 300",
            " LaserWriter",
            " ImageWriter II",
            " ImageWriter LQ",
            " ImageWriter",
            " DeskWriter",
            " Color StyleWriter",
            " StyleWriter",
            " EPSON Stylus",
        ]
        var stem = trimmed
        for suffix in suffixes {
            if stem.count > suffix.count && stem.lowercased().hasSuffix(suffix.lowercased()) {
                stem = String(stem.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        if stem.isEmpty {
            return defaultPrinterName
        }
        return ComputerName.adding(displayName, to: stem, maxBytes: NBPConstants.maxNameLength)
    }
}
