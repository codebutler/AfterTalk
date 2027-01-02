// StatCommand.swift
// AfterTalkCLI
//
// Show detailed file/directory information (like Unix stat)

import ArgumentParser
import AFPProtocol
import Shared
import ClassicMacFormats
import Utilities

struct Stat: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "stat", abstract: "Show file/directory information")
    @Argument(help: "Path to file or directory") var path: String

    func run() async throws {
        let state = REPLCommands.state
        let info = try await state.getFileInfo(AFPPath(path))

        // File name
        printLine("  File: \(info.name)")

        // Size info
        if info.isDirectory {
            print("  Type: directory")
        } else {
            let totalSize = info.dataForkLength.saturatingAdd(info.resourceForkLength)
            print("  Size: \(totalSize) bytes (\(REPLHelpers.formatSize(totalSize)))")
            print("  Data fork: \(info.dataForkLength) bytes")
            print("  Resource fork: \(info.resourceForkLength) bytes")

            // Type/Creator
            if let finderInfo = info.finderInfo {
                printLine("  Type: \(finderInfo.fileType.stringValue)")
                printLine("  Creator: \(finderInfo.creator.stringValue)")
            }
        }

        // Node ID
        print("  Node ID: \(info.nodeID)")

        // Timestamps
        if let created = info.creationDate {
            print("  Created: \(REPLHelpers.formatDate(created))")
        }
        if let modified = info.modificationDate {
            print("  Modified: \(REPLHelpers.formatDate(modified))")
        }
        // The server sends this date for a file that was never backed up.
        if let backup = info.backupDate, backup.afpTimestamp != AFPDateConverter.zeroTimestamp {
            print("  Backup: \(REPLHelpers.formatDate(backup))")
        }

        // Attributes
        var attrs: [String] = []
        if info.attributes.contains(.invisible) { attrs.append("invisible") }
        if info.attributes.contains(.isMultiUser) { attrs.append("multi-user") }
        if info.attributes.contains(.isSystem) { attrs.append("system") }
        if info.attributes.contains(.dAlreadyOpen) { attrs.append("already-open") }
        if info.attributes.contains(.rAlreadyOpen) { attrs.append("rsrc-open") }
        if info.attributes.contains(.writeInhibit) { attrs.append("write-inhibit") }
        if info.attributes.contains(.backupNeeded) { attrs.append("backup-needed") }
        if info.attributes.contains(.renameInhibit) { attrs.append("rename-inhibit") }
        if info.attributes.contains(.deleteInhibit) { attrs.append("delete-inhibit") }
        if info.attributes.contains(.copyProtect) { attrs.append("copy-protect") }

        if !attrs.isEmpty {
            print("  Attributes: \(attrs.joined(separator: ", "))")
        }

        // Finder flags
        if let finderInfo = info.finderInfo {
            var flags: [String] = []
            let ff = finderInfo.finderFlags
            if ff.contains(.isOnDesk) { flags.append("on-desk") }
            if ff.contains(.isInvisible) { flags.append("invisible") }
            if ff.contains(.hasBundle) { flags.append("has-bundle") }
            if ff.contains(.nameLocked) { flags.append("name-locked") }
            if ff.contains(.hasCustomIcon) { flags.append("custom-icon") }
            if ff.contains(.isStationery) { flags.append("stationery") }
            if ff.contains(.isAlias) { flags.append("alias") }
            if !flags.isEmpty {
                print("  Finder flags: \(flags.joined(separator: ", "))")
            }
        }
    }
}
