// AFPUnpackCommand.swift
// AfterTalkCLI
//
// `aft afp unpack <local-archive> [remote-dir]`
// Recursively unpacks nested Classic Mac archives (.hqx -> .bin -> .sit -> .zip ->
// .dsk/.img/.smi) on the modern host CPU and either inspects them (--dry-run),
// extracts them locally (--output-dir), or uploads the unpacked Classic Mac files
// and folders straight onto a remote AFP volume preserving both forks, 32-byte
// FinderInfo, lock bits, and timestamps.

import ArgumentParser
import Foundation
import AFPProtocol
import AFPSession
import AfterTalkClient
import AppleTalkCore
import ClassicMacArchives
import Shared
import Utilities

struct AFPUnpackCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unpack",
        abstract: "Recursively unpack a local Classic Mac archive (.hqx/.bin/.sit/.zip/.dsk/.img/.smi) onto an AFP volume or inspect locally"
    )

    @OptionGroup var parent: AFPCommand

    @Argument(help: "Path to a local Classic Mac archive or HFS/NDIF disk image")
    var archive: String

    @Argument(help: "Destination directory on the remote AFP volume (e.g. '/' or 'Software/Games'); omit with --dry-run or --output-dir")
    var remoteDir: String?

    // MARK: - Local Dry-Run / Extraction Modes

    @Flag(name: .long, help: "Unpack in memory and print the unwrapped layer chain and file tree without writing or connecting")
    var dryRun: Bool = false

    @Option(name: [.short, .long], help: "Extract all unpacked layers into a local directory instead of uploading to AFP")
    var outputDir: String?

    // MARK: - Unpacker Safety & Format Options

    @Option(name: .long, help: "Maximum nested archive layers to peel (default: 4)")
    var maxDepth: Int = 4

    @OptionGroup var sizeLimit: UnpackSizeOption

    @Option(name: .long, help: "Maximum total file and directory entries (default: 4096)")
    var maxFiles: Int = 4096

    @Flag(name: .long, help: "Do not unpack embedded HFS/DC42/NDIF/APM disk images (.dsk/.img/.smi)")
    var noDiskImages: Bool = false

    @Flag(name: .long, help: "Do not unpack embedded .zip archives")
    var noZip: Bool = false

    @Flag(name: .long, help: "Fail if archive nesting exceeds --max-depth instead of keeping inner archives as files")
    var strictDepth: Bool = false

    @Flag(name: .long, help: "Do not wrap multi-root unpacked results in a '<Archive> Folder' directory")
    var noWrap: Bool = false

    // MARK: - AFP Connection Options

    @Option(
        name: [.customShort("H"), .long],
        help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk/ltoudp/aurp)"
    )
    var host: String?

    @OptionGroup var connection: AFPConnectionOptions
    @OptionGroup var login: AFPLoginOptions

    @Option(name: .long, help: "Explicit UAM (guest, cleartext, randnum, 2way, dhcast128, dhx2)")
    var uam: String?

    @Option(name: .shortAndLong, help: "Volume name to open")
    var volume: String?

    func validate() throws {
        guard maxDepth >= 1 && maxDepth <= 16 else {
            throw ValidationError("--max-depth must be between 1 and 16.")
        }
        guard maxFiles >= 1 else {
            throw ValidationError("--max-files must be at least 1.")
        }
        if !dryRun && outputDir == nil && host == nil {
            throw ValidationError("Specify --host <server> to upload to AFP, --output-dir <dir> to extract locally, or --dry-run to inspect.")
        }
        try AFPLoginMethod.validate(uam: uam, user: login.user)
    }

    func run() async throws {
        parent.root.globalOptions.configureLogging()

        let inputURL = MacCommandHelpers.expandURL(archive)
        let options = ClassicMacUnpackOptions(
            maxDepth: maxDepth,
            maxTotalBytes: sizeLimit.totalBytes,
            maxSingleFileBytes: sizeLimit.singleFileBytes,
            maxFileCount: maxFiles,
            unpackDiskImages: !noDiskImages,
            unpackMacZip: !noZip,
            depthLimitPolicy: strictDepth ? .fail : .keepAsLeaf
        )

        let result = try ClassicMacUnpacker.unpack(fileURL: inputURL, options: options)
        printSummaryHeader(result)

        if dryRun {
            printTree(result)
            try result.failIfIncomplete()
            return
        }

        if let outputDir {
            let destURL = MacCommandHelpers.expandURL(outputDir, isDirectory: true)
            let summary = try ClassicMacLocalUnpackWriter.write(
                result,
                to: destURL,
                wrapMultipleRoots: !noWrap
            )
            print("Extracted \(summary.filesWritten) file\(summary.filesWritten == 1 ? "" : "s"), \(summary.directoriesCreated) folder\(summary.directoriesCreated == 1 ? "" : "s") (\(SizeFormatter.formatLong(summary.totalBytes))) to \(destURL.path)")
            try result.failIfIncomplete()
            return
        }

        guard let host else {
            throw ValidationError("--host is required for remote AFP upload.")
        }
        try await uploadToAFP(result: result, host: host)
        try result.failIfIncomplete()
    }

    private func printSummaryHeader(_ result: ClassicMacUnpackResult) {
        print("Archive:       \(result.sourceName.sanitizedForDisplay())")
        print("Layers:        \(result.layerChainSummary) (\(result.layers.count) layer\(result.layers.count == 1 ? "" : "s"), max depth \(result.maxDepthReached))")
        print("Contents:      \(result.fileCount) file\(result.fileCount == 1 ? "" : "s"), \(result.directoryCount) folder\(result.directoryCount == 1 ? "" : "s") (\(SizeFormatter.formatLong(result.totalDataForkBytes)) data, \(SizeFormatter.formatLong(result.totalResourceForkBytes)) rsrc)")
        if !result.warnings.isEmpty {
            print("Notes:")
            for warning in result.warnings {
                print("  - \(warning.sanitizedForDisplay())")
            }
        }
    }

    private func printTree(_ result: ClassicMacUnpackResult) {
        for entry in result.flattenedEntries {
            let path = entry.relativePath.sanitizedForDisplay()
            if entry.isDirectory {
                print("  [DIR]  \(path)/")
            } else if let file = entry.file {
                let typeStr = MacCommandHelpers.formatFourCC(file.fileType)
                let creatorStr = MacCommandHelpers.formatFourCC(file.creator)
                print("  [FILE] \(path)  \(typeStr)/\(creatorStr)  data=\(file.dataFork.count)B  rsrc=\(file.resourceFork.count)B")
            }
        }
    }

    private func uploadToAFP(result: ClassicMacUnpackResult, host: String) async throws {
        let (network, afpTransport) = try connection.makeTransport(host: host, options: parent.root.globalOptions)
        let session = AFPSession(
            config: AFPSessionConfig(transport: network),
            transport: afpTransport
        )
        try await session.connect()

        do {
            let explicitMethod = uam.flatMap(AFPLoginMethod.init(name:))
            if login.guest || explicitMethod == .guest {
                try await session.loginGuest()
            } else if let username = login.user {
                let password = try await login.password()
                if let method = explicitMethod {
                    try await session.login(method: method, username: username, password: password)
                } else {
                    try await explainingCleartextRefusal(repeatWith: "--uam cleartext") {
                        try await session.login(username: username, password: password)
                    }
                }
            } else {
                try await session.loginGuest()
            }

            let volumes = try await session.listVolumes()
            guard !volumes.isEmpty else {
                throw ValidationError("Server advertises no AFP volumes.")
            }
            let selectedVolume: String
            if let vol = volume {
                guard volumes.contains(where: { $0.name == vol }) else {
                    throw ValidationError("Volume '\(vol)' not found. Available: \(volumes.map { $0.name.sanitizedForDisplay() }.joined(separator: ", "))")
                }
                selectedVolume = vol
            } else if volumes.count == 1 {
                selectedVolume = volumes[0].name
            } else {
                throw ValidationError("Multiple volumes available (\(volumes.map { $0.name.sanitizedForDisplay() }.joined(separator: ", "))). Specify --volume <name>.")
            }

            let needsVolumePassword = volumes.first { $0.name == selectedVolume }?.hasPassword ?? false
            try await session.openVolume(
                selectedVolume,
                password: try await AFPVolumePassword.resolve(ifNeeded: needsVolumePassword)
            )
            guard let volumeID = await session.currentVolumeID else {
                throw ValidationError("Could not open AFP volume '\(selectedVolume)'.")
            }

            // Navigate to or create destination remote directory path segments.
            let destination = AFPPath("/" + (remoteDir ?? ""))

            try await session.changeDirectory("/")
            for seg in destination.components {
                do {
                    try await session.changeDirectory(named: seg)
                } catch {
                    try await session.createDirectory(seg)
                    try await session.changeDirectory(named: seg)
                }
            }

            let targetDirID = await session.directoryID
            let client = await session.afpClient
            let summary = try await ClassicMacAFPUnpackUploader.upload(
                result,
                client: client,
                volumeID: volumeID,
                directoryID: targetDirID,
                wrapMultipleRoots: !noWrap
            )

            let destLabel = destination.isEmpty ? "/\(selectedVolume)" : "/\(selectedVolume)\(destination.string)"
            print("Uploaded \(summary.filesWritten) file\(summary.filesWritten == 1 ? "" : "s"), \(summary.directoriesCreated) folder\(summary.directoriesCreated == 1 ? "" : "s") (\(SizeFormatter.formatLong(summary.totalBytes))) to \(destLabel.sanitizedForDisplay())")
            if !summary.rootNames.isEmpty {
                print("Created:       \(summary.rootNames.joined(separator: ", ").sanitizedForDisplay())")
            }

            try? await session.closeVolume(selectedVolume)
            await session.disconnect()
        } catch {
            await session.disconnect()
            throw error
        }
    }
}

/// `--max-size-mb` of the commands that unpack archives layer by layer.
struct UnpackSizeOption: ParsableArguments {
    @Option(name: .long, help: "Maximum unpacked size in MiB, in total and of any one file (default: 256 in total, 128 for one file)")
    var maxSizeMB: Int?

    func validate() throws {
        if let maxSizeMB, !(1...2048).contains(maxSizeMB) {
            throw ValidationError("--max-size-mb must be between 1 and 2048.")
        }
    }

    /// The limit that the user gave.
    var givenBytes: Int64? { maxSizeMB.map { Int64($0) * 1024 * 1024 } }

    var totalBytes: Int64 {
        givenBytes ?? ClassicMacUnpackOptions.defaultOptions.maxTotalBytes
    }

    /// Someone who allows more allows it for one large file too, such as the image of a CD.
    var singleFileBytes: Int64 {
        maxSizeMB == nil ? ClassicMacUnpackOptions.defaultOptions.maxSingleFileBytes : totalBytes
    }
}

extension ClassicMacUnpackResult {
    /// What could be read is written by now, but the command must not look complete.
    func failIfIncomplete() throws {
        guard skippedEntryCount > 0 else { return }
        throw CLIError.commandFailed(
            "The archive could not be unpacked completely. \(skippedEntryCount) part\(skippedEntryCount == 1 ? " was" : "s were") left out, see the notes above."
        )
    }
}
