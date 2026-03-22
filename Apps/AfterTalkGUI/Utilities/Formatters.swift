// Formatters.swift
// AfterTalkGUI
//
// Formatting utilities for file sizes, dates, and kind strings

import Foundation
import AFPProtocol

enum Formatters {
    /// Format byte count in human-readable form (Mac OS 9 style)
    static func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes) bytes"
        } else if bytes < 1024 * 1024 {
            let kb = Double(bytes) / 1024.0
            return String(format: "%.1f KB", kb)
        } else if bytes < 1024 * 1024 * 1024 {
            let mb = Double(bytes) / (1024.0 * 1024.0)
            return String(format: "%.1f MB", mb)
        } else {
            let gb = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
            return String(format: "%.1f GB", gb)
        }
    }

    /// Format byte count as disk allocation (Mac OS 9 "on disk" style: "8 K on disk")
    static func formatSizeDisk(_ bytes: Int64) -> String {
        // Round up to nearest KB (Mac OS 9 used 512-byte allocation blocks,
        // but displayed in K)
        let kb = max(1, (bytes + 1023) / 1024)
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
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// Format date in Mac OS 9 style
    static func formatDate(_ date: Date?) -> String {
        guard let date = date else { return "--" }
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, MMM d, yyyy, h:mm a"
        return formatter.string(from: date)
    }

    /// Short date format for table columns
    static func formatDateShort(_ date: Date?) -> String {
        guard let date = date else { return "--" }
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d/yy h:mm a"
        return formatter.string(from: date)
    }

    /// Get kind string from file info
    static func kindString(for item: AFPFileInfo) -> String {
        if item.isDirectory {
            return "Folder"
        }

        // Try to use type/creator codes
        if let fi = item.finderInfo {
            let typeStr = fi.fileType.stringValue
            switch typeStr {
            case "APPL": return "Application"
            case "TEXT": return "Text Document"
            case "PICT": return "Picture"
            case "snd ": return "Sound"
            case "SITD", "SIT!": return "StuffIt Archive"
            case "ZSYS", "zsys": return "System File"
            case "INIT": return "Extension"
            case "cdev": return "Control Panel"
            case "DFIL": return "Desk Accessory"
            case "FFIL": return "Font Suitcase"
            case "sfil": return "Font"
            case "PREF": return "Preferences"
            case "clpp": return "Clipping"
            case "ALIAS", "adrp": return "Alias"
            default:
                if !typeStr.trimmingCharacters(in: .whitespaces).isEmpty
                    && typeStr != "\0\0\0\0" {
                    return "\(typeStr) Document"
                }
            }
        }

        // Fallback: guess from name extension
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "txt": return "Text Document"
        case "jpg", "jpeg", "png", "gif", "bmp", "tiff": return "Image"
        case "pdf": return "PDF Document"
        case "html", "htm": return "HTML Document"
        case "sit": return "StuffIt Archive"
        case "hqx": return "BinHex Archive"
        case "bin": return "MacBinary"
        default: return "Document"
        }
    }
}
