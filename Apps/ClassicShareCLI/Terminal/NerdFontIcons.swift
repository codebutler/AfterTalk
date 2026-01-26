// NerdFontIcons.swift
// ClassicShareCLI
//
// Nerd Font icon mappings for file type display

import Foundation
import Utilities

/// Nerd Font icon mappings for common file types
/// https://www.nerdfonts.com/cheat-sheet
public enum NerdFontIcons {

    // MARK: - Icon Characters (from Nerd Fonts)

    /// Folder icon (nf-fa-folder)
    public static let folder = "\u{f07b}"

    /// Open folder icon (nf-fa-folder_open)
    public static let folderOpen = "\u{f07c}"

    /// Generic file icon (nf-fa-file)
    public static let file = "\u{f15b}"

    /// Text file icon (nf-fa-file_text)
    public static let fileText = "\u{f15c}"

    /// Application icon (nf-fa-rocket)
    public static let application = "\u{f135}"

    /// Image file icon (nf-fa-file_image)
    public static let fileImage = "\u{f1c5}"

    /// PDF file icon (nf-fa-file_pdf)
    public static let filePdf = "\u{f1c1}"

    /// Video/movie icon (nf-fa-film)
    public static let fileVideo = "\u{f008}"

    /// Audio/music icon (nf-fa-music)
    public static let fileAudio = "\u{f001}"

    /// Archive file icon (nf-fa-file_archive)
    public static let fileArchive = "\u{f1c6}"

    /// Code file icon (nf-fa-file_code)
    public static let fileCode = "\u{f1c9}"

    /// System file icon (nf-fa-cog)
    public static let fileSystem = "\u{f013}"

    /// Font file icon (nf-fa-font)
    public static let fileFont = "\u{f031}"

    /// Document icon (nf-fa-file_word)
    public static let fileDocument = "\u{f1c2}"

    /// Spreadsheet icon (nf-fa-file_excel)
    public static let fileSpreadsheet = "\u{f1c3}"

    /// Database icon (nf-fa-database)
    public static let fileDatabase = "\u{f1c0}"

    /// Disk/volume icon (nf-fa-hdd)
    public static let disk = "\u{f0a0}"

    /// Alias/link icon (nf-fa-share)
    public static let alias = "\u{f064}"

    /// Unknown file icon (nf-fa-question_circle)
    public static let unknown = "\u{f059}"

    // MARK: - Icon Selection

    /// Get the appropriate icon for a file type and creator
    /// - Parameters:
    ///   - type: HFS file type code (e.g., "TEXT", "APPL")
    ///   - creator: HFS creator code (e.g., "ttxt", "MACS")
    ///   - isDirectory: Whether the item is a directory
    /// - Returns: Nerd Font icon string
    public static func iconFor(type: Utilities.FourCharCode?, creator: Utilities.FourCharCode?, isDirectory: Bool) -> String {
        if isDirectory {
            return folder
        }

        guard let type = type else {
            return file
        }

        return iconFor(typeString: type.stringValue)
    }

    /// Get icon for a type string
    public static func iconFor(typeString: String) -> String {
        let normalized = typeString.trimmingCharacters(in: .whitespaces).uppercased()

        switch normalized {
        // Directories and special items
        case "FOLD", "FLDR":
            return folder
        case "DISK":
            return disk
        case "ALIS":
            return alias

        // Applications
        case "APPL", "APPC":
            return application

        // Text files
        case "TEXT", "TTRO", "UTXT":
            return fileText

        // Source code
        case "CWIE", "MMM3", "MMCC":  // CodeWarrior
            return fileCode
        case "MPWT":  // MPW Tool
            return fileCode

        // Images
        case "JPEG", "JFIF", "8BIM":  // JPEG
            return fileImage
        case "PNGF", "PNG ":  // PNG
            return fileImage
        case "GIFF", "GIF ":  // GIF
            return fileImage
        case "TIFF", "TIF ":  // TIFF
            return fileImage
        case "PICT", "PIC ":  // PICT
            return fileImage
        case "BMP ", "BMPP":  // BMP
            return fileImage
        case "ICNS":  // Mac icon
            return fileImage

        // PDF
        case "PDF ":
            return filePdf

        // Video/Movie
        case "MOOV", "MPGV", "MPGA":  // QuickTime, MPEG
            return fileVideo
        case "AVI ":
            return fileVideo

        // Audio
        case "AIFF", "AIFC":  // AIFF
            return fileAudio
        case "WAVE", "WAV ":  // WAV
            return fileAudio
        case "MP3 ", "MPGA", "MPG3":  // MP3
            return fileAudio
        case "MIDI", "SMID":  // MIDI
            return fileAudio
        case "SFIL":  // Sound file
            return fileAudio

        // Archives
        case "ZIP ", "ZIPL", "PKZI":  // ZIP
            return fileArchive
        case "SIT!", "SITD", "SITX":  // StuffIt
            return fileArchive
        case "BINA":  // Binary archive
            return fileArchive
        case "DSKS", "IMGD":  // Disk images
            return fileArchive

        // Documents
        case "CWWP":  // ClarisWorks word processor
            return fileDocument
        case "WDBN":  // Word
            return fileDocument
        case "MSWD":  // MS Word
            return fileDocument

        // Spreadsheets
        case "CWSS":  // ClarisWorks spreadsheet
            return fileSpreadsheet
        case "XLS ":  // Excel
            return fileSpreadsheet

        // Fonts
        case "FFIL", "TFIL", "SUIT":  // Font files
            return fileFont
        case "FOND":  // Font family
            return fileFont

        // System files
        case "INIT", "CDEV", "RDEV", "ADEV":  // Extensions, control panels
            return fileSystem
        case "DRVR":  // Driver
            return fileSystem
        case "RSRC":  // Resource file
            return fileSystem
        case "PREF":  // Preferences
            return fileSystem
        case "SYSZ":  // System file
            return fileSystem

        // Database
        case "FPST", "FPFL":  // FileMaker
            return fileDatabase

        default:
            return file
        }
    }

    /// Get icon for a file based on its extension (fallback when no type code available)
    public static func iconFor(extension ext: String) -> String {
        let normalized = ext.lowercased()

        switch normalized {
        // Text
        case "txt", "text", "md", "markdown", "rtf":
            return fileText

        // Code
        case "c", "h", "cpp", "hpp", "m", "mm", "swift", "py", "rb", "js", "ts", "java", "rs", "go":
            return fileCode
        case "html", "htm", "css", "xml", "json", "yaml", "yml":
            return fileCode

        // Images
        case "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "ico", "icns", "psd", "ai":
            return fileImage

        // PDF
        case "pdf":
            return filePdf

        // Video
        case "mov", "mp4", "m4v", "avi", "mkv", "wmv", "flv", "webm":
            return fileVideo

        // Audio
        case "mp3", "aiff", "aif", "wav", "m4a", "flac", "ogg", "wma", "mid", "midi":
            return fileAudio

        // Archives
        case "zip", "gz", "tar", "rar", "7z", "sit", "sitx", "dmg", "iso", "img":
            return fileArchive

        // Documents
        case "doc", "docx", "odt", "pages":
            return fileDocument

        // Spreadsheets
        case "xls", "xlsx", "ods", "numbers", "csv":
            return fileSpreadsheet

        // Fonts
        case "ttf", "otf", "woff", "woff2", "eot":
            return fileFont

        // Application
        case "app", "exe", "bin":
            return application

        default:
            return file
        }
    }
}
