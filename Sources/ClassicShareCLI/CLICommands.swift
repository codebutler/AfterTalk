// CLICommands.swift
// ClassicShareCLI
//
// Command implementations for AFP CLI client

import Foundation
import AFPProtocol
import Utilities

enum CLICommands {

    // MARK: - ls

    static func ls(state: CLIState, path: String?) async throws {
        let items = try await state.listDirectory(path: path)

        if items.isEmpty {
            print("(empty directory)")
            return
        }

        // Print header
        print("Type     Creator      Size  Name")
        print("----     -------      ----  ----")

        // Sort: directories first, then by name
        let sorted = items.sorted { a, b in
            if a.isDirectory != b.isDirectory {
                return a.isDirectory
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        for item in sorted {
            let typeStr: String
            let creatorStr: String
            let sizeStr: String

            if item.isDirectory {
                typeStr = "<dir>"
                creatorStr = ""
                sizeStr = "-"
            } else {
                if let finderInfo = item.finderInfo {
                    typeStr = finderInfo.fileType.stringValue
                    creatorStr = finderInfo.creator.stringValue
                } else {
                    typeStr = "????"
                    creatorStr = "????"
                }
                sizeStr = formatSize(item.dataForkLength)
            }

            // Use Swift string padding instead of C format strings
            let typePad = typeStr.padding(toLength: 8, withPad: " ", startingAt: 0)
            let creatorPad = creatorStr.padding(toLength: 8, withPad: " ", startingAt: 0)
            let sizePad = sizeStr.leftPadding(toLength: 9, withPad: " ")
            print("\(typePad) \(creatorPad) \(sizePad)  \(item.name)")
        }
    }

    // MARK: - cd

    static func cd(state: CLIState, path: String) async throws {
        try await state.changeDirectory(path)
    }

    // MARK: - cat

    static func cat(state: CLIState, path: String) async throws {
        let result = try await state.downloadFile(path)

        // Print file contents as text
        if let text = String(data: result.data, encoding: .utf8) {
            print(text, terminator: text.hasSuffix("\n") ? "" : "\n")
        } else if let text = String(data: result.data, encoding: .macOSRoman) {
            // Try MacRoman encoding for Classic Mac files
            print(text, terminator: text.hasSuffix("\n") ? "" : "\n")
        } else {
            print("(binary file, \(result.data.count) bytes)")
        }
    }

    // MARK: - get

    static func get(state: CLIState, remotePath: String, localPath: String?) async throws {
        let targetPath = localPath ?? URL(fileURLWithPath: remotePath).lastPathComponent

        print("Downloading: \(remotePath)")

        let result = try await state.downloadFile(remotePath)

        // Write data to local file
        let url = URL(fileURLWithPath: targetPath)
        try result.data.write(to: url)

        // Save FinderInfo as extended attribute
        if let finderInfo = result.finderInfo {
            MetadataPreserver.setFinderInfo(finderInfo, at: url.path)

            let typeStr = finderInfo.fileType.stringValue
            let creatorStr = finderInfo.creator.stringValue
            print("Downloaded: \(targetPath) (\(typeStr)/\(creatorStr)) [\(formatSize(Int64(result.data.count)))]")
        } else {
            print("Downloaded: \(targetPath) [\(formatSize(Int64(result.data.count)))]")
        }
    }

    // MARK: - put

    static func put(state: CLIState, localPath: String, remotePath: String?) async throws {
        let url = URL(fileURLWithPath: localPath)
        let targetName = remotePath ?? url.lastPathComponent

        // Validate file exists
        guard FileManager.default.fileExists(atPath: localPath) else {
            throw CLIError.fileNotFound(localPath)
        }

        print("Uploading: \(localPath)")

        // Read local file
        let data = try Data(contentsOf: url)

        // Get FinderInfo from xattr or infer from extension
        var finderInfo = MetadataPreserver.getFinderInfo(at: url.path)

        if finderInfo == nil {
            // Infer type/creator from extension, or use TEXT/ttxt as default
            var info = FinderInfo()
            let ext = url.pathExtension
            if !ext.isEmpty {
                info.fileType = FourCharCode.fromExtension(ext)
            } else {
                info.fileType = FourCharCode.text  // Default to TEXT for unknown files
            }
            info.creator = FourCharCode.simpleText
            finderInfo = info
        }

        try await state.uploadFile(
            localPath,
            remoteName: targetName,
            data: data,
            finderInfo: finderInfo
        )

        if let info = finderInfo {
            let typeStr = info.fileType.stringValue
            let creatorStr = info.creator.stringValue
            print("Uploaded: \(targetName) (\(typeStr)/\(creatorStr)) [\(formatSize(Int64(data.count)))]")
        } else {
            print("Uploaded: \(targetName) [\(formatSize(Int64(data.count)))]")
        }
    }

    // MARK: - rm

    static func rm(state: CLIState, path: String) async throws {
        try await state.deleteFile(path)
        print("Deleted: \(path)")
    }

    // MARK: - mkdir

    static func mkdir(state: CLIState, name: String) async throws {
        try await state.createDirectory(name)
        print("Created: \(name)")
    }

    // MARK: - mv

    static func mv(state: CLIState, oldName: String, newName: String) async throws {
        try await state.renameFile(oldName, to: newName)
        print("Renamed: \(oldName) -> \(newName)")
    }

    // MARK: - settype

    static func settype(state: CLIState, path: String, type: String, creator: String) async throws {
        try await state.setFileType(path, type: type, creator: creator)
        print("Set type/creator: \(path) -> \(type)/\(creator)")
    }

    // MARK: - Helpers

    private static func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 {
            return "\(bytes)"
        } else if bytes < 1024 * 1024 {
            return String(format: "%.1fK", Double(bytes) / 1024)
        } else if bytes < 1024 * 1024 * 1024 {
            return String(format: "%.1fM", Double(bytes) / (1024 * 1024))
        } else {
            return String(format: "%.1fG", Double(bytes) / (1024 * 1024 * 1024))
        }
    }
}

// MARK: - String Extension

extension String {
    func leftPadding(toLength length: Int, withPad pad: String) -> String {
        let toPad = length - self.count
        if toPad <= 0 {
            return self
        }
        return String(repeating: pad, count: toPad) + self
    }
}
