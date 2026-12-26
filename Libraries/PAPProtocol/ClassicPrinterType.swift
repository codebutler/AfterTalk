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
//   AppleTalk ImageWriter driver: NBP type `"ImageWriter"`.
// - Apple ImageWriter LQ Reference Manual (Addison-Wesley, 1988, ISBN 0-201-17751-X) &
//   AppleTalk ImageWriter LQ driver: NBP type `"LQ"`.
// - HP DeskWriter Series Mac OS Chooser Driver (PCL3 over AppleTalk PAP):
//   NBP type `"DeskWriter"`.
// - Apple Color StyleWriter / GrayShare / PrinterShare over AppleTalk PAP:
//   NBP types `"Color StyleWriter"`, `"StyleWriter"`, `"GrayShare"`.

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

/// Classic AppleTalk printer emulation and client target types supported over PAP
/// (*Inside AppleTalk, 2nd Ed.*, Ch. 10 pp. 10-4–10-6; Ch. 14 pp. 14-7–14-12).
///
/// Each case encapsulates the printer's canonical NBP entity type string (Ch. 7 p. 7-4),
/// any secondary NBP alias types advertised or matched during discovery, default SLS socket
/// for standalone multi-printer hosting, and whether the printer speaks PostScript DSC 2.0
/// interactive queries (Ch. 14 p. 14-12).
public enum ClassicPrinterType: String, CaseIterable, Codable, Sendable, Hashable {
    /// PostScript LaserWriter (`"LaserWriter"` NBP type; *Inside AppleTalk* Ch. 10 p. 10-21, Ch. 14 p. 14-7).
    case laserWriter = "laserwriter"
    /// Apple ImageWriter II 9-pin (8-pin graphics) dot-matrix printer (`"ImageWriter"` NBP type).
    case imageWriterII = "imagewriter"
    /// Apple ImageWriter LQ 27-pin (24-pin 216 dpi graphics) dot-matrix printer (`"LQ"` NBP type).
    case imageWriterLQ = "lq"
    /// HP DeskWriter inkjet printer speaking HP PCL3 over PAP (`"DeskWriter"` NBP type).
    case deskWriter = "deskwriter"
    /// Apple Color StyleWriter / GrayShare network-shared QuickDraw inkjet (`"Color StyleWriter"` NBP type).
    case styleWriter = "stylewriter"

    /// Canonical NBP entity type string registered on the server's SLS
    /// (*Inside AppleTalk, 2nd Ed.*, Ch. 7 pp. 7-4–7-5; Ch. 10 p. 10-19).
    public var nbpType: String {
        switch self {
        case .laserWriter: return "LaserWriter"
        case .imageWriterII: return "ImageWriter"
        case .imageWriterLQ: return "LQ"
        case .deskWriter: return "DeskWriter"
        case .styleWriter: return "Color StyleWriter"
        }
    }

    /// Additional NBP alias types associated with this printer family (Ch. 7 p. 7-6, Ch. 10 p. 10-20 `PAPRegName`).
    ///
    /// For `.styleWriter`, Apple shipped drivers advertising `"Color StyleWriter"`, `"StyleWriter"`,
    /// `"GrayShare"`, and `"Color StyleWriter Pro"` depending on the model and System 7/Mac OS 8 release.
    public var aliasNBPTypes: [String] {
        switch self {
        case .styleWriter:
            return ["StyleWriter", "GrayShare"]
        default:
            return []
        }
    }

    /// All NBP entity types recognized during discovery for this printer type (canonical first).
    public var allNBPTypes: [String] {
        [nbpType] + aliasNBPTypes
    }

    /// Every canonical and alias NBP entity type across all supported classic AppleTalk printers.
    public static let allSupportedNBPTypes: [String] = [
        "LaserWriter",
        "ImageWriter",
        "LQ",
        "DeskWriter",
        "Color StyleWriter",
        "StyleWriter",
        "GrayShare",
    ]

    /// Human-readable display name for UI labels, job logs, and CLI output.
    public var displayName: String {
        switch self {
        case .laserWriter: return "LaserWriter"
        case .imageWriterII: return "ImageWriter II"
        case .imageWriterLQ: return "ImageWriter LQ"
        case .deskWriter: return "DeskWriter"
        case .styleWriter: return "Color StyleWriter"
        }
    }

    /// Concise technology subtitle suitable for Platinum settings checkboxes.
    public var shortTechnologyLabel: String {
        switch self {
        case .laserWriter: return "PostScript"
        case .imageWriterII: return "8-pin dot matrix"
        case .imageWriterLQ: return "24-pin 216 dpi"
        case .deskWriter: return "HP PCL3"
        case .styleWriter: return "GrayShare"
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
        }
    }

    /// Default standalone PAP Session Listening Socket (SLS) number in the dynamic/experimental range.
    ///
    /// Distinct per printer type so multiple virtual printers hosted simultaneously on one
    /// AppleTalk node never collide on DDP socket number (*Inside AppleTalk*, Ch. 10 p. 10-4).
    public var defaultSLSSocket: UInt8 {
        switch self {
        case .laserWriter: return 251 // 0xFB (PAPConstants.defaultSLSSocket)
        case .imageWriterII: return 250 // 0xFA
        case .imageWriterLQ: return 249 // 0xF9
        case .deskWriter: return 248 // 0xF8
        case .styleWriter: return 247 // 0xF7
        }
    }

    /// Default PAP idle status string returned by `SendStatus`/`Status` and `OpenConnReply`
    /// (*Inside AppleTalk*, Ch. 10 p. 10-12).
    public var defaultIdleStatus: String {
        switch self {
        case .laserWriter: return "status: idle"
        case .imageWriterII: return "status: idle"
        case .imageWriterLQ: return "status: idle"
        case .deskWriter: return "status: idle"
        case .styleWriter: return "status: idle"
        }
    }

    /// Default PAP busy status string returned while a job is active (*Inside AppleTalk*, Ch. 10 p. 10-12).
    public var defaultBusyStatus: String {
        switch self {
        case .laserWriter: return "status: busy; source: AppleTalk"
        case .imageWriterII: return "status: busy"
        case .imageWriterLQ: return "status: busy"
        case .deskWriter: return "status: busy"
        case .styleWriter: return "status: busy"
        }
    }

    /// Default raw spool file extension when saving undecoded printer streams.
    public var rawFileExtension: String {
        switch self {
        case .laserWriter: return "ps"
        case .imageWriterII: return "iw2"
        case .imageWriterLQ: return "iwlq"
        case .deskWriter: return "pcl"
        case .styleWriter: return "swraw"
        }
    }

    /// Whether this printer type participates in PostScript DSC 2.0 interactive queries
    /// (`%%?BeginQuery:` / `%%?EndQuery:`).
    ///
    /// Per *Inside AppleTalk, 2nd Ed.*, Ch. 14 p. 14-12, PostScript DSC query blocks are
    /// specific to PostScript printers (`LaserWriter`); binary dot-matrix/PCL3/StyleWriter
    /// streams must never be intercepted as PostScript queries.
    public var supportsPostScriptDSCQueries: Bool {
        self == .laserWriter
    }

    /// Parse a CLI token (case-insensitive) into a ``ClassicPrinterType``.
    ///
    /// Accepts canonical names and common shorthands:
    /// - `laserwriter`, `lw`, `postscript`, `ps`
    /// - `imagewriter`, `imagewriter2`, `imagewriterii`, `iw`, `iw2`
    /// - `lq`, `imagewriterlq`, `iwlq`
    /// - `deskwriter`, `dw`, `pcl`, `pcl3`
    /// - `stylewriter`, `colorstylewriter`, `grayshare`, `sw`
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
        case "stylewriter", "colorstylewriter", "colorstylewriterpro", "grayshare", "sw":
            return .styleWriter
        default:
            return nil
        }
    }

    /// Match an AppleTalk NBP entity type string (case-insensitive per *Inside AppleTalk* Ch. 7 p. 7-4)
    /// to a ``ClassicPrinterType``.
    public static func from(nbpType raw: String) -> ClassicPrinterType? {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "laserwriter":
            return .laserWriter
        case "imagewriter":
            return .imageWriterII
        case "lq", "imagewriter lq":
            return .imageWriterLQ
        case "deskwriter":
            return .deskWriter
        case "color stylewriter", "color stylewriter pro", "stylewriter", "grayshare":
            return .styleWriter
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
            " LaserWriter",
            " ImageWriter II",
            " ImageWriter LQ",
            " ImageWriter",
            " DeskWriter",
            " Color StyleWriter",
            " StyleWriter",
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
        return "\(stem) \(displayName)"
    }
}
