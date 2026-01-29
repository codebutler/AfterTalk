// PutCommand.swift
// AfterTalkCLI
//
// Upload file command

import ArgumentParser
import Foundation
import AFPProtocol
import Shared
import Utilities

struct Put: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "put", abstract: "Upload file")
    @Argument(help: "Local file path") var localPath: String
    @Argument(help: "Remote name") var remotePath: String?

    func run() async throws {
        let state = REPLCommands.state
        let url = URL(fileURLWithPath: localPath)
        // Convert local filename to Mac: replace : with / (macOS swaps these)
        let remoteName = url.lastPathComponent.replacingOccurrences(of: ":", with: "/")
        let targetName = remotePath ?? remoteName

        // Validate file exists
        guard FileManager.default.fileExists(atPath: localPath) else {
            throw CLIError.fileNotFound(localPath)
        }

        // Read data fork
        let data = try Data(contentsOf: url)

        // Read resource fork (macOS stores at path/..namedfork/rsrc)
        let rsrcPath = REPLHelpers.resourceForkPath(for: localPath)
        let resourceFork = (try? Data(contentsOf: URL(fileURLWithPath: rsrcPath))) ?? Data()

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

        // Check if we should show progress (interactive mode + large file)
        let totalSize = Int64(data.count + resourceFork.count)
        let isInteractive = REPLHelpers.isInteractiveMode()
        let showProgress = isInteractive && totalSize >= TerminalProgress.progressBarThreshold

        if showProgress {
            try await state.uploadFileWithProgress(
                localPath,
                remoteName: targetName,
                data: data,
                resourceFork: resourceFork,
                finderInfo: finderInfo
            ) { current, total, isResourceFork in
                TerminalProgress.showUploadProgress(
                    name: targetName,
                    current: current,
                    total: total,
                    isResourceFork: isResourceFork
                )
            }
        } else {
            if isInteractive {
                TerminalProgress.showUploadStart(name: targetName)
            } else {
                print("Uploading: \(localPath)")
            }
            try await state.uploadFile(
                localPath,
                remoteName: targetName,
                data: data,
                resourceFork: resourceFork,
                finderInfo: finderInfo
            )
        }

        // Show completion
        let typeCreator = finderInfo.map { "\($0.fileType.stringValue)/\($0.creator.stringValue)" }
        if isInteractive {
            TerminalProgress.showUploadComplete(
                name: targetName,
                typeCreator: typeCreator,
                dataSize: Int64(data.count),
                rsrcSize: Int64(resourceFork.count)
            )
        } else {
            let rsrcInfo = resourceFork.isEmpty ? "" : " +\(REPLHelpers.formatSize(Int64(resourceFork.count))) rsrc"
            if let tc = typeCreator {
                print("Uploaded: \(targetName) (\(tc)) [\(REPLHelpers.formatSize(Int64(data.count)))\(rsrcInfo)]")
            } else {
                print("Uploaded: \(targetName) [\(REPLHelpers.formatSize(Int64(data.count)))\(rsrcInfo)]")
            }
        }
    }
}
