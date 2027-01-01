// DfCommand.swift
// AfterTalkCLI
//
// Show volume/disk statistics command (like Unix df)

import ArgumentParser
import AFPProtocol
import Foundation

struct Df: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "df", abstract: "Show volume statistics")

    func run() async throws {
        let state = REPLCommands.state
        let info = try await state.getVolumeStats()

        // The sizes are whatever the server sent (AFP 2.2 extended bytes, FPGetVolParms bits 9 and 10):
        // they can be too large for Int64, and the free space can be larger than the total.
        let usedBytes = info.totalBytes > info.freeBytes ? info.totalBytes - info.freeBytes : 0

        print("Volume Statistics:")
        printLine("  Name:          \(await state.volumeName)")
        print("  Total:         \(REPLHelpers.formatSize(Int64(clamping: info.totalBytes)))")
        print("  Free:          \(REPLHelpers.formatSize(Int64(clamping: info.freeBytes)))")
        print("  Used:          \(REPLHelpers.formatSize(Int64(clamping: usedBytes)))")

        if info.totalBytes > 0 {
            let usedPercent = Double(usedBytes) / Double(info.totalBytes) * 100
            print("  Usage:         \(String(format: "%.1f", usedPercent))%")
        }

        if info.blockSize > 0 {
            print("  Block size:    \(info.blockSize) bytes")
        }
        if let created = info.creationDate {
            print("  Created:       \(REPLHelpers.formatDate(created))")
        }
        if let modified = info.modificationDate {
            print("  Modified:      \(REPLHelpers.formatDate(modified))")
        }

        // Show attributes
        var attrs: [String] = []
        if info.attributes.contains(.readOnly) { attrs.append("read-only") }
        if info.attributes.contains(.hasVolumePassword) { attrs.append("password-protected") }
        if info.attributes.contains(.supportsFileIDs) { attrs.append("file-ids") }
        if info.attributes.contains(.supportsCatSearch) { attrs.append("cat-search") }
        if info.attributes.contains(.supportsBlankAccessPrivs) { attrs.append("blank-privs") }
        if !attrs.isEmpty {
            print("  Attributes:    \(attrs.joined(separator: ", "))")
        }
    }
}
