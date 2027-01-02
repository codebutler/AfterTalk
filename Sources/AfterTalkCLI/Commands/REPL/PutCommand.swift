// PutCommand.swift
// AfterTalkCLI
//
// Upload file command

import ArgumentParser
import Dispatch
import Foundation
import AFPProtocol
import AfterTalkClient
import ClassicMacArchives
import Shared
import ClassicMacFormats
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
        try await Self.endingCleanlyOnInterrupt(state) {
            if unzip {
                try await state.inParent(of: target ?? AFPPath("")) { root in
                    try await uploadMacZip(state: state, localURL: url, remoteRootName: root.filename)
                }
            } else {
                try await state.inParent(of: target ?? AFPPath(url.lastPathComponent)) { name in
                    try await uploadFile(state: state, url: url, targetName: name.filename)
                }
            }
        }
    }

    /// Runs an upload so that Ctrl-C cancels it, which deletes the unfinished file on the server, and then ends `aft`.
    /// A second Ctrl-C ends it at once. The exit status is 128 + SIGINT, as without a handler.
    private static func endingCleanlyOnInterrupt(
        _ state: CLIState, _ upload: @escaping @Sendable () async throws -> Void
    ) async throws {
        let running = Task { try await upload() }
        let isInterrupted = Locked(false)
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInitiated))
        interrupt.setEventHandler {
            signal(SIGINT, SIG_DFL)
            isInterrupted.withLock { $0 = true }
            running.cancel()
        }
        interrupt.resume()
        defer {
            interrupt.cancel()
            signal(SIGINT, SIG_DFL)
        }
        let result = await running.result
        if isInterrupted.withLock({ $0 }) {
            await state.disconnect()
            Foundation.exit(130)
        }
        try result.get()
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
            ) { current, total in
                TerminalProgress.showUploadProgress(
                    name: targetName,
                    current: current,
                    total: total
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
        guard MacZipArchive.isZip(rawData) else {
            throw ValidationError("'\(localURL.lastPathComponent)' is not a .zip archive.")
        }
        let archive = try ClassicMacUnpacker.unpack(
            dataFork: rawData, filename: localURL.lastPathComponent, options: .outerArchiveOnly
        )
        // Nothing is uploaded unless everything can be.
        if archive.skippedEntryCount > 0 { throw ValidationError(archive.warnings.joined(separator: "\n")) }
        guard !archive.nodes.isEmpty else {
            print("ZIP archive '\(localURL.lastPathComponent)' is empty.")
            return
        }

        guard let volumeID = await state.currentVolumeID else {
            throw ValidationError("No AFP volume is currently open.")
        }
        let folderName = remoteRootName.trimmingWhitespace()
        let written = try await ClassicMacAFPUnpackUploader.upload(
            archive,
            client: state.afpClient,
            volumeID: volumeID,
            directoryID: state.currentDirectoryID,
            wrapMultipleRoots: false,
            folderName: folderName.isEmpty ? nil : folderName,
            mergesFolders: true
        )

        func count(_ number: Int, _ noun: String) -> String { "\(number) \(noun)\(number == 1 ? "" : "s")" }
        let rsrcInfo = written.resourceForkBytes > 0 ? " +\(REPLHelpers.formatSize(written.resourceForkBytes)) rsrc" : ""
        let adNote = MacZipArchive.containsMacOSXMetadata(rawData) ? " [__MACOSX AppleDouble restored]" : ""
        print("Unpacked Mac .zip: \(localURL.lastPathComponent) (\(count(written.filesWritten, "file")), "
            + "\(count(written.directoriesCreated, "folder")), \(REPLHelpers.formatSize(written.dataForkBytes))\(rsrcInfo))\(adNote)")
    }
}
