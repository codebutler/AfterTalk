// Formatters.swift
// AfterTalkGUI
//
// Formatting utilities for file sizes, dates, and kind strings

import Foundation
import AFPProtocol
import ClassicMacFormats
import Utilities

/// Turns file sizes, dates and kinds into text.
@MainActor
enum Formatters {
    private static let decimalFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    private static let fullDateFormatter: Foundation.DateFormatter = {
        let f = Foundation.DateFormatter()
        f.dateFormat = "EEE, MMM d, yyyy, h:mm a"
        return f
    }()

    private static let shortDateFormatter: Foundation.DateFormatter = {
        let f = Foundation.DateFormatter()
        f.dateFormat = "M/d/yy h:mm a"
        return f
    }()

    /// Format byte count in human-readable form (Mac OS 9 style)
    static func formatSize(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        if clamped < 1024 {
            return "\(clamped) bytes"
        } else if clamped < 1024 * 1024 {
            let kb = Double(clamped) / 1024.0
            return String(format: "%.1f KB", kb)
        } else if clamped < 1024 * 1024 * 1024 {
            let mb = Double(clamped) / (1024.0 * 1024.0)
            return String(format: "%.1f MB", mb)
        } else {
            let gb = Double(clamped) / (1024.0 * 1024.0 * 1024.0)
            return String(format: "%.1f GB", gb)
        }
    }

    /// Format byte count as disk allocation (Mac OS 9 "on disk" style: "8 K on disk")
    static func formatSizeDisk(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        let kb = max(1, clamped / 1024 + (clamped % 1024 == 0 ? 0 : 1))
        if kb < 1024 {
            return "\(kb) K on disk"
        } else if kb < 1024 * 1024 {
            let mb = Double(kb) / 1024.0
            return String(format: "%.1f MB on disk", mb)
        } else {
            let gb = Double(kb) / (1024.0 * 1024.0)
            return String(format: "%.1f GB on disk", gb)
        }
    }

    /// Format a number with comma separators
    static func formatNumber(_ value: Int64) -> String {
        return decimalFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// Format date in Mac OS 9 style
    static func formatDate(_ date: Date?) -> String {
        guard let date = date else { return "--" }
        return fullDateFormatter.string(from: date)
    }

    /// Short date format for table columns
    static func formatDateShort(_ date: Date?) -> String {
        guard let date = date else { return "--" }
        return shortDateFormatter.string(from: date)
    }

    /// Get kind string from file info
    static func kindString(for item: AFPFileInfo) -> String {
        if item.isDirectory {
            return "Folder"
        }

        // Try to use type/creator codes
        if let fi = item.finderInfo,
           fi.fileType.value != 0,
           fi.fileType.value != 0x3F3F3F3F { // '????'
            let typeStr = fi.fileType.stringValue
            let creatorStr = fi.creator.value != 0 ? fi.creator.stringValue : ""
            switch typeStr {
            case "APPL": return "Application"
            case "TEXT", "ttro": return "Text Document"
            case "PICT": return "Picture"
            case "PNTG": return "MacPaint Document"
            case "STAK": return "HyperCard Stack"
            case "PNGf": return "PNG Image"
            case "JPEG": return "JPEG Image"
            case "GIFf": return "GIF Image"
            case "BMPf": return "BMP Image"
            case "TIFF": return "TIFF Image"
            case "PDF ": return "PDF Document"
            case "snd ": return "Sound"
            case "SITD", "SIT!", "SIT5", "SIT2", "SIT ": return "StuffIt Archive"
            case "dImg", "ROhd", "rohd", "UDIF", "ndif": return "Disk Copy Image"
            case "disk":
                return ["SIT!", "SITx", "SIT2", "STi0"].contains(creatorStr)
                    ? "StuffIt Archive"
                    : "Disk Copy Image"
            case "ZSYS", "zsys": return "System File"
            case "INIT": return "Extension"
            case "cdev": return "Control Panel"
            case "DFIL": return "Desk Accessory"
            case "FFIL": return "Font Suitcase"
            case "sfil": return creatorStr == "DMOV" ? "Font" : "System 7 Sound"
            case "PREF": return "Preferences"
            case "clpp": return "Clipping"
            case "ALIAS", "adrp": return "Alias"
            default:
                if !typeStr.trimmingCharacters(in: .whitespaces).isEmpty {
                    return "\(typeStr) Document"
                }
            }
        }

        // Fallback: guess from name extension
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "txt": return "Text Document"
        case "pict", "pct": return "Picture"
        case "pntg", "mpnt", "mac": return "MacPaint Document"
        case "stak", "hc", "stack": return "HyperCard Stack"
        case "jpg", "jpeg", "png", "gif", "bmp", "tiff": return "Image"
        case "pdf": return "PDF Document"
        case "html", "htm": return "HTML Document"
        case "sit", "sea": return "StuffIt Archive"
        case "img", "dsk", "smi": return "Disk Copy Image"
        case "hqx": return "BinHex Archive"
        case "bin": return "MacBinary"
        default: return "Document"
        }
    }
}
