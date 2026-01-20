// TerminalProgress.swift
// ClassicShareCLI
//
// Terminal output helpers with ANSI sequences and progress bars

import Foundation

// Wrapper to safely flush stdout in Swift concurrency
// FileHandle.standardOutput is concurrency-safe
@inline(__always)
private func flushStdout() {
    try? FileHandle.standardOutput.synchronize()
}

/// Terminal output helper for clean progress display
enum TerminalProgress {
    // MARK: - Nerd Font Symbols

    static let iconFolder = "\u{f07b}"      //
    static let iconFolderOpen = "\u{f07c}"  //
    static let iconFile = "\u{f15b}"        //
    static let iconDownload = "\u{f019}"    //
    static let iconUpload = "\u{f093}"      //
    static let iconCheck = "\u{f00c}"       //
    static let iconCross = "\u{f00d}"       //
    static let iconWarning = "\u{f071}"     //
    static let iconSpinner = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    // Progress bar characters (using box-drawing)
    static let barFilled = "━"
    static let barEmpty = "─"
    static let barStart = "╸"
    static let barEnd = "╺"

    // MARK: - ANSI Escape Sequences

    static let clearLine = "\u{1b}[K"       // Clear from cursor to end of line
    static let cursorUp = "\u{1b}[A"        // Move cursor up one line
    static let cursorDown = "\u{1b}[B"      // Move cursor down one line
    static let cursorStart = "\r"           // Carriage return
    static let hideCursor = "\u{1b}[?25l"   // Hide cursor
    static let showCursor = "\u{1b}[?25h"   // Show cursor
    static let saveCursor = "\u{1b}[s"      // Save cursor position
    static let restoreCursor = "\u{1b}[u"   // Restore cursor position

    // Colors
    static let colorReset = "\u{1b}[0m"
    static let colorDim = "\u{1b}[2m"
    static let colorBold = "\u{1b}[1m"
    static let colorGreen = "\u{1b}[32m"
    static let colorYellow = "\u{1b}[33m"
    static let colorRed = "\u{1b}[31m"
    static let colorCyan = "\u{1b}[36m"
    static let colorBlue = "\u{1b}[34m"
    static let colorMagenta = "\u{1b}[35m"

    // MARK: - Progress Bar

    /// Threshold for showing progress bar (100KB)
    static let progressBarThreshold: Int64 = 100 * 1024

    /// Width of progress bar in characters
    static let progressBarWidth = 20

    /// Generate a progress bar string
    static func progressBar(current: Int64, total: Int64, width: Int = progressBarWidth) -> String {
        guard total > 0 else { return String(repeating: barEmpty, count: width) }

        let fraction = Double(current) / Double(total)
        let filled = Int(fraction * Double(width))
        let empty = width - filled

        let filledStr = String(repeating: barFilled, count: max(0, filled))
        let emptyStr = String(repeating: barEmpty, count: max(0, empty))

        return filledStr + emptyStr
    }

    /// Format a progress percentage
    static func percentage(_ current: Int64, of total: Int64) -> String {
        guard total > 0 else { return "  0%" }
        let pct = Int((Double(current) / Double(total)) * 100)
        return String(format: "%3d%%", min(pct, 100))
    }

    // MARK: - Size Formatting

    /// Format a byte size in human-readable form
    static func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes)"
        } else if bytes < 1024 * 1024 {
            return String(format: "%.1fK", Double(bytes) / 1024.0)
        } else if bytes < 1024 * 1024 * 1024 {
            return String(format: "%.1fM", Double(bytes) / (1024.0 * 1024.0))
        } else {
            return String(format: "%.1fG", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
        }
    }

    // MARK: - Output Helpers

    /// Print a line that can be overwritten (no newline, clears to end)
    static func printProgress(_ message: String) {
        print("\(cursorStart)\(clearLine)\(message)", terminator: "")
        flushStdout()
    }

    /// Finalize the current line (add newline)
    static func finishLine() {
        print("")
    }

    /// Print a line and move to next
    static func printLine(_ message: String) {
        print("\(cursorStart)\(clearLine)\(message)")
    }

    // MARK: - File Download Progress

    /// Show file download progress (single line, updates in place)
    static func showFileProgress(
        name: String,
        current: Int64,
        total: Int64,
        isResourceFork: Bool = false
    ) {
        let sizeInfo = "\(formatSize(current))/\(formatSize(total))"
        let pct = percentage(current, of: total)
        let bar = progressBar(current: current, total: total)

        // Truncate name if too long (keep last 30 chars with ellipsis)
        let maxNameLen = 30
        let displayName: String
        if name.count > maxNameLen {
            displayName = "…" + String(name.suffix(maxNameLen - 1))
        } else {
            displayName = name
        }

        let line = "\(colorCyan)\(iconDownload)\(colorReset) \(displayName) [\(colorBlue)\(bar)\(colorReset)] \(pct) \(colorDim)\(sizeInfo)\(colorReset)"
        printProgress(line)
    }

    /// Show file download starting (for small files without progress)
    static func showFileStart(name: String) {
        let maxNameLen = 40
        let displayName: String
        if name.count > maxNameLen {
            displayName = "…" + String(name.suffix(maxNameLen - 1))
        } else {
            displayName = name
        }

        let line = "\(colorCyan)\(iconDownload)\(colorReset) \(displayName) \(colorDim)...\(colorReset)"
        printProgress(line)
    }

    /// Show file download complete
    static func showFileComplete(
        name: String,
        typeCreator: String?,
        dataSize: Int64,
        rsrcSize: Int64
    ) {
        let maxNameLen = 35
        let displayName: String
        if name.count > maxNameLen {
            displayName = "…" + String(name.suffix(maxNameLen - 1))
        } else {
            displayName = name
        }

        var info = "[\(formatSize(dataSize))"
        if rsrcSize > 0 {
            info += " +\(formatSize(rsrcSize)) rsrc"
        }
        info += "]"

        let typeInfo = typeCreator.map { " \(colorDim)(\($0))\(colorReset)" } ?? ""

        let line = "\(colorGreen)\(iconCheck)\(colorReset) \(displayName)\(typeInfo) \(colorDim)\(info)\(colorReset)"
        printLine(line)
    }

    // MARK: - File Upload Progress

    /// Show file upload progress (single line, updates in place)
    static func showUploadProgress(
        name: String,
        current: Int64,
        total: Int64,
        isResourceFork: Bool = false
    ) {
        let sizeInfo = "\(formatSize(current))/\(formatSize(total))"
        let pct = percentage(current, of: total)
        let bar = progressBar(current: current, total: total)

        // Truncate name if too long (keep last 30 chars with ellipsis)
        let maxNameLen = 30
        let displayName: String
        if name.count > maxNameLen {
            displayName = "…" + String(name.suffix(maxNameLen - 1))
        } else {
            displayName = name
        }

        let forkIndicator = isResourceFork ? " \(colorDim)(rsrc)\(colorReset)" : ""
        let line = "\(colorMagenta)\(iconUpload)\(colorReset) \(displayName)\(forkIndicator) [\(colorMagenta)\(bar)\(colorReset)] \(pct) \(colorDim)\(sizeInfo)\(colorReset)"
        printProgress(line)
    }

    /// Show file upload starting (for small files without progress)
    static func showUploadStart(name: String) {
        let maxNameLen = 40
        let displayName: String
        if name.count > maxNameLen {
            displayName = "…" + String(name.suffix(maxNameLen - 1))
        } else {
            displayName = name
        }

        let line = "\(colorMagenta)\(iconUpload)\(colorReset) \(displayName) \(colorDim)...\(colorReset)"
        printProgress(line)
    }

    /// Show file upload complete
    static func showUploadComplete(
        name: String,
        typeCreator: String?,
        dataSize: Int64,
        rsrcSize: Int64
    ) {
        let maxNameLen = 35
        let displayName: String
        if name.count > maxNameLen {
            displayName = "…" + String(name.suffix(maxNameLen - 1))
        } else {
            displayName = name
        }

        var info = "[\(formatSize(dataSize))"
        if rsrcSize > 0 {
            info += " +\(formatSize(rsrcSize)) rsrc"
        }
        info += "]"

        let typeInfo = typeCreator.map { " \(colorDim)(\($0))\(colorReset)" } ?? ""

        let line = "\(colorGreen)\(iconCheck)\(colorReset) \(displayName)\(typeInfo) \(colorDim)\(info)\(colorReset)"
        printLine(line)
    }

    // MARK: - Directory Progress

    /// Show directory download starting
    static func showDirectoryStart(name: String) {
        let line = "\(colorYellow)\(iconFolderOpen)\(colorReset) \(name)/"
        printLine(line)
    }

    /// Show directory download complete
    static func showDirectoryComplete(name: String, itemCount: Int, errorCount: Int) {
        if errorCount > 0 {
            let line = "\(colorYellow)\(iconWarning)\(colorReset) \(name)/ \(colorDim)(\(itemCount) items, \(errorCount) failed)\(colorReset)"
            printLine(line)
        }
        // Don't print anything for successful directories - cleaner output
    }

    /// Show summary at end of download
    static func showSummary(totalFiles: Int, totalDirs: Int, totalBytes: Int64, errors: Int, duration: TimeInterval) {
        let sizeStr = formatSize(totalBytes)
        let timeStr = String(format: "%.1fs", duration)

        print("")
        if errors > 0 {
            print("\(colorYellow)\(iconWarning)\(colorReset) Downloaded \(totalFiles) files, \(totalDirs) directories (\(sizeStr)) in \(timeStr)")
            print("\(colorRed)\(iconCross)\(colorReset) \(errors) item(s) failed")
        } else {
            print("\(colorGreen)\(iconCheck)\(colorReset) Downloaded \(totalFiles) files, \(totalDirs) directories (\(sizeStr)) in \(timeStr)")
        }
    }

    // MARK: - Two-Level Progress Display (for directory downloads)

    static let iconSearch = "\u{f002}"  //

    /// Show scanning progress (Phase 1)
    static func showScanning(name: String, fileCount: Int, totalBytes: Int64) {
        let sizeStr = formatSize(totalBytes)
        let line = "\(colorCyan)\(iconSearch)\(colorReset) Scanning \(name)/... \(colorDim)\(fileCount) files (\(sizeStr))\(colorReset)"
        printProgress(line)
    }

    // MARK: - Two-Line Progress Display
    // Line 1: Current file with spinner
    // Line 2: Overall progress bar with speed

    nonisolated(unsafe) private static var spinnerFrame = 0

    /// Format speed in bytes per second
    static func formatSpeed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond < 1024 {
            return String(format: "%.0f B/s", bytesPerSecond)
        } else if bytesPerSecond < 1024 * 1024 {
            return String(format: "%.1f K/s", bytesPerSecond / 1024)
        } else {
            return String(format: "%.1f M/s", bytesPerSecond / (1024 * 1024))
        }
    }

    /// Show current file being downloaded (line 1) with spinner
    static func showCurrentFile(name: String) {
        let maxNameLen = 40
        let displayName: String
        if name.count > maxNameLen {
            displayName = "…" + String(name.suffix(maxNameLen - 1))
        } else {
            displayName = name
        }

        spinnerFrame = (spinnerFrame + 1) % iconSpinner.count
        let spinner = iconSpinner[spinnerFrame]

        let line = "\(cursorStart)\(clearLine)  \(colorCyan)\(spinner)\(colorReset) \(displayName)"
        print(line, terminator: "")
        flushStdout()
    }

    /// Show overall progress bar (line 2) with speed
    static func showProgressBar(
        currentFile: Int,
        totalFiles: Int,
        currentBytes: Int64,
        totalBytes: Int64,
        speed: Double = 0
    ) {
        let bar = progressBar(current: currentBytes, total: totalBytes, width: 20)
        let pct = percentage(currentBytes, of: totalBytes)
        let sizeInfo = "\(formatSize(currentBytes))/\(formatSize(totalBytes))"
        let speedInfo = speed > 0 ? " \(formatSpeed(speed))" : ""

        // Move to line 2, print progress, move back to line 1
        let line = "\n\(clearLine)\(colorBlue)\(iconDownload)\(colorReset) [\(colorBlue)\(bar)\(colorReset)] \(pct) \(currentFile)/\(totalFiles) \(colorDim)(\(sizeInfo))\(colorReset)\(colorGreen)\(speedInfo)\(colorReset)\(cursorUp)"
        print(line, terminator: "")
        flushStdout()
    }

    /// Show file completion - replaces spinner line with checkmark
    static func showFileCompleted(
        name: String,
        typeCreator: String?,
        dataSize: Int64,
        rsrcSize: Int64
    ) {
        let maxNameLen = 35
        let displayName: String
        if name.count > maxNameLen {
            displayName = "…" + String(name.suffix(maxNameLen - 1))
        } else {
            displayName = name
        }

        var info = "[\(formatSize(dataSize))"
        if rsrcSize > 0 {
            info += "+\(formatSize(rsrcSize))r"
        }
        info += "]"

        let typeInfo = typeCreator.map { " \(colorDim)(\($0))\(colorReset)" } ?? ""

        // Replace current line (spinner) with completion, stay on same line
        print("\(cursorStart)\(clearLine)  \(colorGreen)\(iconCheck)\(colorReset) \(displayName)\(typeInfo) \(colorDim)\(info)\(colorReset)")
        flushStdout()
    }

    /// Show file error - replaces spinner line with error
    static func showFileError(name: String, error: String) {
        let maxNameLen = 35
        let displayName: String
        if name.count > maxNameLen {
            displayName = "…" + String(name.suffix(maxNameLen - 1))
        } else {
            displayName = name
        }

        // Replace current line (spinner) with error
        print("\(cursorStart)\(clearLine)  \(colorRed)\(iconCross)\(colorReset) \(displayName) \(colorDim)\(error)\(colorReset)")
        flushStdout()
    }

    /// Finalize progress display (clear the progress bar line)
    static func finishProgressDisplay() {
        // Move to progress bar line and clear it
        print("\n\(clearLine)\(cursorUp)", terminator: "")
        flushStdout()
    }

    /// Show scan error (item that couldn't be scanned)
    static func showScanError(name: String) {
        let line = "  \(colorYellow)\(iconWarning)\(colorReset) \(colorDim)skipped: \(name)\(colorReset)"
        printLine(line)
    }
}
