// PutCommand.swift
// AfterTalkCLI
//
// Upload file command

import ArgumentParser
import Foundation
import AFPProtocol
import AfterTalkClient
import ClassicMacArchives
import Shared
import Utilities

struct Put: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "put", abstract: "Upload file")
    @Flag(name: .long, help: "Unpack a lossless macOS .zip (__MACOSX AppleDouble) archive onto the AFP volume")
    var unzip: Bool = false
    @Argument(help: "Local file path") var localPath: String
    @Argument(help: "Remote name") var remotePath: String?

    func run() async throws {
        let state = REPLCommands.state
        let url = MacCommandHelpers.expandURL(localPath)

        // Validate file exists
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CLIError.fileNotFound(localPath)
        }

        // Without a remote path, the local name: on disk ":" stands for "/", as in a typed path.
        let target = remotePath.map { AFPPath($0) }
        if unzip {
            try await state.inParent(of: target ?? AFPPath("")) { root in
                try await uploadMacZip(state: state, localURL: url, remoteRootName: root.filename)
            }
            return
        }
        try await state.inParent(of: target ?? AFPPath(url.lastPathComponent)) { name in
            try await uploadFile(state: state, url: url, targetName: name.filename)
        }
    }

    /// Upload one file into the current directory as `targetName`.
    private func uploadFile(state: CLIState, url: URL, targetName: String) async throws {
        // Read data fork
        let data = try Data(contentsOf: url)

        // Read resource fork (macOS named fork or Linux AppleDouble sidecar)
        let resourceFork = MetadataPreserver.readResourceFork(at: url.path) ?? Data()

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
                url.path,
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
                url.path,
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
                printLine("Uploaded: \(targetName) (\(tc)) [\(REPLHelpers.formatSize(Int64(data.count)))\(rsrcInfo)]")
            } else {
                printLine("Uploaded: \(targetName) [\(REPLHelpers.formatSize(Int64(data.count)))\(rsrcInfo)]")
            }
        }
    }

    /// Unpack a lossless macOS `.zip` (`__MACOSX` AppleDouble) archive directly onto the AFP volume,
    /// restoring data forks, resource forks, 32-byte FinderInfo, folder structure, and timestamps.
    private func uploadMacZip(state: CLIState, localURL: URL, remoteRootName: String) async throws {
        let rawData = try Data(contentsOf: localURL)
        let archive = try MacZipArchive.parse(rawData)
        guard !archive.entries.isEmpty else {
            print("ZIP archive '\(localURL.lastPathComponent)' is empty.")
            return
        }

        guard let volumeID = await state.currentVolumeID else {
            throw ValidationError("No AFP volume is currently open.")
        }
        let upload = try await MacZipUpload(
            client: state.afpClient,
            volumeID: volumeID,
            directoryID: state.currentDirectoryID,
            rootName: remoteRootName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        for entry in archive.entries {
            try await upload.add(entry)
        }
        try await upload.restoreFolderInfo()

        let adNote = archive.hasMacOSXMetadata ? " [__MACOSX AppleDouble restored]" : ""
        print("Unpacked Mac .zip: \(localURL.lastPathComponent) (\(upload.summary))\(adNote)")
    }
}
