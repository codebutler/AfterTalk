// MacCommand.swift
// AfterTalkCLI
//
// Local Classic Mac archive, encoding, HFS disk image, resource fork, and icon
// inspection/conversion commands (`aft mac`):
// - `aft mac inspect <file>`
// - `aft mac encode <input> --output <path> --format <macbinary|binhex>`
// - `aft mac decode <input> [--output-dir <dir>]`
// - `aft mac diskimage list <image> [--path <dir>]`
// - `aft mac diskimage extract <image> <innerPath> [--output <path>]`
// - `aft mac resources <file> [--type <4cc>] [--id <int16>] [--disasm] [--export <path>]`
// - `aft mac disasm <file> [--type <4cc>] [--id <int16>] [--output <path>]`
// - `aft mac icon <file> [--size <16|32>] [--output <png>]`
// - `aft mac macpaint <file> [--output <png>]`
// - `aft mac hypercard <file> [--card <n>] [--scripts] [--export-png <png>] [--export-scripts <txt>]`

import ArgumentParser
import Foundation
import AfterTalkClient
import ClassicMacArchives
import Shared
import ClassicMacFormats
import Utilities

struct MacCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mac",
        abstract: "Inspect, encode, decode, and extract Classic Mac archives, HFS disk images, resources, and icons",
        subcommands: [
            Inspect.self,
            Encode.self,
            Decode.self,
            DiskImage.self,
            Resources.self,
            Disasm.self,
            Icon.self,
            MacPaint.self,
            HyperCard.self,
        ]
    )

    @OptionGroup var root: AFTCommand

    // MARK: - `aft mac inspect`

    struct Inspect: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "inspect",
            abstract: "Inspect a MacBinary (.bin), BinHex (.hqx), StuffIt (.sit), HFS disk image (.dsk/.img), or resource fork"
        )

        @OptionGroup var parent: MacCommand

        @Argument(help: "Path to a local Classic Mac archive, disk image, resource fork, or file")
        var file: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let url = MacCommandHelpers.expandURL(file)
            let data = try MacCommandHelpers.readFileData(at: url)

            // 1. BinHex 4.0 (.hqx, RFC 1741)
            if BinHex4.isBinHex(data) {
                let decoded = try BinHex4.decode(data)
                print("Format:        BinHex 4.0 (.hqx)")
                MacCommandHelpers.printClassicMacFileSummary(decoded)
                return
            }

            // 2. StuffIt Classic / StuffIt 5 (.sit)
            if StuffItArchive.isStuffIt(data) {
                let archive = try StuffItArchive.parse(data)
                printStuffIt(archive)
                return
            }

            // 2b. Lossless macOS ZIP (.zip, optionally with __MACOSX AppleDouble sidecars)
            if MacZipArchive.isZip(data) {
                let archive = try MacZipArchive.parse(data)
                printMacZip(archive)
                return
            }

            // 3. Classic HFS disk image (.dsk, .img, .smi, Disk Copy 4.2 and 6, APM)
            let resourceFork = MetadataPreserver.readResourceFork(at: url.path)
            if HFSVolume.isSupportedDiskImage(dataFork: data, resourceFork: resourceFork) {
                let volume = try HFSVolume.parse(dataFork: data, resourceFork: resourceFork)
                print("Format:        Classic HFS Disk Image (\(volume.containerFormat.rawValue))")
                MacCommandHelpers.printHFSVolumeHeader(volume)
                let rootItems = volume.contents(ofDirectoryID: HFSVolume.rootDirectoryID)
                print("Root Entries:  \(rootItems.count)")
                MacCommandHelpers.printHFSCatalogItems(rootItems, indent: "  ")
                return
            }

            // 4. MacBinary I / II / III (.bin)
            if let mbVersion = MacBinary.detectVersion(data) {
                let decoded = try MacBinary.decode(data)
                print("Format:        MacBinary \(MacCommandHelpers.romanVersion(mbVersion))")
                MacCommandHelpers.printClassicMacFileSummary(decoded)
                return
            }

            // 5. AppleDouble sidecar (._filename)
            if let ad = AppleDouble.parse(data) {
                printAppleDouble(ad)
                return
            }

            // 6. Raw Classic Mac resource fork file
            if let resources = ResourceFork.parse(data) {
                print("Format:        Classic Mac Resource Fork")
                print("Size:          \(data.count) bytes")
                MacCommandHelpers.printResourceSummary(resources)
                return
            }

            // 6b. HyperCard 1.x / 2.x Stack ('STAK')
            if HyperCardStackDecoder.looksLikeHyperCardStack(data),
               let stack = HyperCardStackDecoder.decode(data) {
                MacCommandHelpers.printHyperCardSummary(stack, name: url.lastPathComponent)
                return
            }

            // 6c. MacPaint ('PNTG') document
            if MacPaintDecoder.looksLikeMacPaint(data),
               let mp = MacPaintDecoder.decode(data) {
                MacCommandHelpers.printMacPaintSummary(mp, name: url.lastPathComponent)
                return
            }

            // 7. Plain local file (report FinderInfo xattr / AppleDouble + native resource fork if present)
            printLocalFile(data, at: url)
        }

        private func printStuffIt(_ archive: StuffItArchive) {
            let versionLabel: String
            switch archive.version {
            case .classic(let ver):
                versionLabel = "StuffIt Classic (format v\(ver))"
            case .stuffIt5:
                versionLabel = "StuffIt 5"
            }
            let fileCount = archive.entries.filter { !$0.isDirectory }.count
            let dirCount = archive.entries.filter(\.isDirectory).count
            print("Format:        \(versionLabel)")
            print("Entries:       \(archive.entries.count) (\(fileCount) file\(fileCount == 1 ? "" : "s"), \(dirCount) folder\(dirCount == 1 ? "" : "s"))")
            for entry in archive.entries {
                let path = entry.relativePath.sanitizedForDisplay()
                if entry.isDirectory {
                    print("  [DIR]  \(path)/")
                } else {
                    let typeStr = MacCommandHelpers.formatFourCC(entry.fileType)
                    let creatorStr = MacCommandHelpers.formatFourCC(entry.creator)
                    let encTag = entry.isEncrypted ? " [encrypted]" : ""
                    print("  [FILE] \(path)  \(typeStr)/\(creatorStr)  data=\(entry.dataUncompressedLength)B  rsrc=\(entry.resourceUncompressedLength)B\(encTag)")
                }
            }
            if let truncation = archive.truncation {
                print("Note:          \(truncation.localizedDescription)")
            }
        }

        private func printMacZip(_ archive: MacZipArchive) {
            let fileCount = archive.entries.filter { !$0.isDirectory }.count
            let dirCount = archive.entries.filter(\.isDirectory).count
            print("Format:        macOS ZIP (.zip)\(archive.hasMacOSXMetadata ? " [__MACOSX AppleDouble]" : "")")
            print("Entries:       \(archive.entries.count) (\(fileCount) file\(fileCount == 1 ? "" : "s"), \(dirCount) folder\(dirCount == 1 ? "" : "s"))")
            for entry in archive.entries {
                let path = entry.relativePath.sanitizedForDisplay()
                if entry.isDirectory {
                    print("  [DIR]  \(path)/")
                } else {
                    let typeStr = entry.finderInfo.map { MacCommandHelpers.formatFourCC($0.fileType) } ?? "----"
                    let creatorStr = entry.finderInfo.map { MacCommandHelpers.formatFourCC($0.creator) } ?? "----"
                    print("  [FILE] \(path)  \(typeStr)/\(creatorStr)  data=\(entry.dataFork.count)B  rsrc=\(entry.resourceFork.count)B")
                }
            }
        }

        private func printAppleDouble(_ ad: AppleDouble.ParsedData) {
            print("Format:        AppleDouble (RFC 1740)")
            if let fiData = ad.finderInfo, fiData.count >= 32 {
                let fi = FinderInfo(data: fiData)
                print("Type/Creator:  \(MacCommandHelpers.formatFourCC(fi.fileType)) / \(MacCommandHelpers.formatFourCC(fi.creator))")
                print("Finder Flags:  0x\(String(fi.finderFlags.rawValue, radix: 16, uppercase: true))")
            }
            if let rsrc = ad.resourceFork {
                let count = ResourceFork.parse(rsrc)?.count ?? 0
                print("Resource Fork: \(rsrc.count) bytes (\(count) resource\(count == 1 ? "" : "s"))")
            } else {
                print("Resource Fork: none")
            }
        }

        /// Describes a file of this computer, with the Mac details that the system keeps beside it.
        private func printLocalFile(_ data: Data, at url: URL) {
            let fi = MetadataPreserver.getFinderInfo(at: url.path)
            let rsrc = MetadataPreserver.readResourceFork(at: url.path)
            print("Format:        Local file")
            if HFSVolume.isDiskImage(dataFork: data, resourceFork: rsrc) {
                do {
                    _ = try HFSVolume.parse(dataFork: data, resourceFork: rsrc)
                } catch {
                    print("Disk Image:    Can't be read. \(error.localizedDescription)")
                }
            }
            print("Name:          \(url.lastPathComponent.sanitizedForDisplay())")
            print("Data Fork:     \(data.count) bytes (\(SizeFormatter.formatLong(Int64(data.count))))")
            if let rsrc {
                let resCount = ResourceFork.parse(rsrc)?.count ?? 0
                print("Resource Fork: \(rsrc.count) bytes (\(resCount) resource\(resCount == 1 ? "" : "s"))")
            } else {
                print("Resource Fork: 0 bytes")
            }
            if let fi {
                print("Type/Creator:  \(MacCommandHelpers.formatFourCC(fi.fileType)) / \(MacCommandHelpers.formatFourCC(fi.creator))")
                print("Finder Flags:  0x\(String(fi.finderFlags.rawValue, radix: 16, uppercase: true))")
            }
            if let detected = FileTypeDetector.detect(data: data, filename: url.lastPathComponent) {
                print("Detected Type: \(detected.type)/\(detected.creator) (\(detected.description))")
            }
        }
    }

    // MARK: - `aft mac encode`

    struct Encode: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "encode",
            abstract: "Encode a local file (preserving resource fork & FinderInfo) to MacBinary (.bin) or BinHex 4.0 (.hqx)"
        )

        @OptionGroup var parent: MacCommand

        @Argument(help: "Input local file path")
        var input: String

        @Option(name: [.short, .long], help: "Output archive file path")
        var output: String

        @Option(name: [.short, .long], help: "Output container format: macbinary, binhex, or maczip")
        var format: String

        @Option(name: .long, help: "MacBinary specification version when --format macbinary: 1, 2, or 3 (default: 3)")
        var macbinaryVersion: Int = 3

        @Option(name: .long, help: "Override 4-character HFS File Type (e.g. TEXT, APPL, PICT)")
        var type: String?

        @Option(name: .long, help: "Override 4-character HFS Creator code (e.g. ttxt, RSED)")
        var creator: String?

        func validate() throws {
            let fmt = format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if fmt != "macbinary" && fmt != "bin" && fmt != "binhex" && fmt != "hqx" && fmt != "maczip" && fmt != "zip" {
                throw ValidationError("Invalid --format '\(format)'. Expected 'macbinary', 'binhex', or 'maczip'.")
            }
            if MacBinaryVersion(rawValue: macbinaryVersion) == nil {
                throw ValidationError("Invalid --macbinary-version '\(macbinaryVersion)'. Expected 1, 2, or 3.")
            }
            if let type, type.count != 4 {
                throw ValidationError("--type must be exactly 4 characters (e.g. 'TEXT' or 'APPL').")
            }
            if let creator, creator.count != 4 {
                throw ValidationError("--creator must be exactly 4 characters (e.g. 'ttxt' or 'RSED').")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let inputURL = MacCommandHelpers.expandURL(input)
            let outputURL = MacCommandHelpers.expandURL(output)

            let dataFork = try MacCommandHelpers.readFileData(at: inputURL)
            let resourceFork = MetadataPreserver.readResourceFork(at: inputURL.path) ?? Data()
            let existingFI = MetadataPreserver.getFinderInfo(at: inputURL.path)
            let attrs = try? FileManager.default.attributesOfItem(atPath: inputURL.path)

            let resolvedType: ClassicMacFormats.FourCharCode
            if let type {
                resolvedType = ClassicMacFormats.FourCharCode(type)
            } else if let existingFI, existingFI.fileType.value != 0 {
                resolvedType = existingFI.fileType
            } else {
                resolvedType = ClassicMacFormats.FourCharCode(0)
            }

            let resolvedCreator: ClassicMacFormats.FourCharCode
            if let creator {
                resolvedCreator = ClassicMacFormats.FourCharCode(creator)
            } else if let existingFI, existingFI.creator.value != 0 {
                resolvedCreator = existingFI.creator
            } else {
                resolvedCreator = ClassicMacFormats.FourCharCode(0)
            }

            let macFile = ClassicMacFile(
                filename: inputURL.lastPathComponent,
                fileType: resolvedType,
                creator: resolvedCreator,
                finderFlags: existingFI?.finderFlags ?? FinderFlags(),
                location: existingFI?.location ?? (0, 0),
                folderID: existingFI?.reservedFolder ?? 0,
                scriptCode: existingFI?.scriptCode ?? 0,
                extendedFlags: existingFI?.extendedFlags ?? 0,
                creationDate: attrs?[.creationDate] as? Date,
                modificationDate: attrs?[.modificationDate] as? Date,
                dataFork: dataFork,
                resourceFork: resourceFork
            )

            let encoded: Data
            let formatLabel: String
            switch format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "macbinary", "bin":
                let mbVer = MacBinaryVersion(rawValue: macbinaryVersion) ?? .v3
                encoded = MacBinary.encode(macFile, version: mbVer)
                formatLabel = "MacBinary \(MacCommandHelpers.romanVersion(mbVer))"
            case "maczip", "zip":
                encoded = try MacZipArchive.encode(macFile, compress: true)
                formatLabel = "Mac .zip (__MACOSX AppleDouble)"
            default:
                encoded = BinHex4.encode(macFile)
                formatLabel = "BinHex 4.0"
            }

            let parentDir = outputURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
            try encoded.write(to: outputURL, options: .atomic)

            print("Encoded \(inputURL.lastPathComponent.sanitizedForDisplay()) -> \(outputURL.path) [\(formatLabel), \(encoded.count) bytes]")
            print("  Type/Creator: \(MacCommandHelpers.formatFourCC(macFile.fileType)) / \(MacCommandHelpers.formatFourCC(macFile.creator))  data=\(dataFork.count)B  rsrc=\(resourceFork.count)B")
        }
    }

    // MARK: - `aft mac decode`

    struct Decode: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "decode",
            abstract: "Decode a MacBinary (.bin), BinHex 4.0 (.hqx), StuffIt (.sit) or .zip archive, or a disk image, preserving forks and FinderInfo"
        )

        @OptionGroup var parent: MacCommand

        @Argument(help: "Input .bin, .hqx, .sit, .zip, or disk image archive file")
        var input: String

        @Option(name: [.short, .long], help: "Output directory (default: current directory). Items that are already there are kept, and new ones with the same name get a number")
        var outputDir: String?

        @Flag(name: [.short, .long], help: "Recursively peel all nested Classic Mac archive and disk-image layers")
        var recursive: Bool = false

        @Option(name: .long, help: "Maximum nested archive layers when using --recursive (default: 4)")
        var maxDepth: Int = 4

        @OptionGroup var sizeLimit: UnpackSizeOption

        /// Unpacks up to `maxDepth` layers of the file at `inputURL` into `folder`.
        private func unpack(_ inputURL: URL, maxDepth: Int, to folder: URL) throws {
            let options = ClassicMacUnpackOptions(
                maxDepth: maxDepth,
                maxTotalBytes: sizeLimit.totalBytes,
                maxSingleFileBytes: sizeLimit.singleFileBytes
            )
            let result = try ClassicMacUnpacker.unpack(fileURL: inputURL, options: options)
            let summary = try ClassicMacLocalUnpackWriter.write(result, to: folder, wrapMultipleRoots: true)
            printLine("Unpacked [\(result.layerChainSummary)] -> \(folder.path)")
            print("  Extracted \(summary.filesWritten) file\(summary.filesWritten == 1 ? "" : "s"), \(summary.directoriesCreated) folder\(summary.directoriesCreated == 1 ? "" : "s") (\(SizeFormatter.formatLong(summary.totalBytes)))")
            for warning in result.warnings {
                print("  Note: \(warning.sanitizedForDisplay())")
            }
            try result.failIfIncomplete()
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let inputURL = MacCommandHelpers.expandURL(input)

            let destDir: URL
            if let outputDir, !outputDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                destDir = MacCommandHelpers.expandURL(outputDir, isDirectory: true)
            } else {
                destDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            }
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

            if recursive {
                try unpack(inputURL, maxDepth: max(1, min(16, maxDepth)), to: destDir)
                return
            }

            let data = try MacCommandHelpers.readFileData(at: inputURL)

            // StuffIt archive (.sit)
            if StuffItArchive.isStuffIt(data) {
                let archive = try StuffItArchive.parse(data)
                try archive.checkUnpackedSize(maxTotalBytes: sizeLimit.givenBytes)
                var destination = try ExtractionFolder(destDir)
                var extractedFiles = 0
                for entry in archive.entries {
                    guard !entry.pathComponents.isEmpty else { continue }
                    let targetURL = try destination.url(for: entry.pathComponents, isDirectory: entry.isDirectory)

                    if entry.isDirectory {
                        try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
                    } else {
                        try FileManager.default.createDirectory(
                            at: targetURL.deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                        let file = try archive.extract(entry)
                        try MacCommandHelpers.writeClassicMacFile(file, to: targetURL)
                        extractedFiles += 1
                        print("Extracted \(destination.relativePath(of: targetURL).sanitizedForDisplay()) (\(file.dataFork.count)B data, \(file.resourceFork.count)B rsrc)")
                    }
                }
                printLine("Extracted \(extractedFiles) file\(extractedFiles == 1 ? "" : "s") to \(destDir.path)")
                // What could be read is written, but the command must not look complete.
                if let truncation = archive.truncation {
                    throw CLIError.commandFailed(truncation.localizedDescription)
                }
                return
            }

            // Lossless macOS ZIP (.zip)
            if MacZipArchive.isZip(data) {
                let archive = try MacZipArchive.parse(
                    data,
                    maxEntryBytes: sizeLimit.givenBytes.map { Int($0) } ?? MacZipArchive.defaultMaxEntryBytes,
                    maxTotalBytes: sizeLimit.givenBytes.map { Int($0) } ?? MacZipArchive.defaultMaxTotalBytes
                )
                // The parser lets each AppleDouble file be a little larger, for what is not part of a fork, so the
                // exact limit is checked here.
                let limit = sizeLimit.givenBytes ?? Int64(MacZipArchive.defaultMaxTotalBytes)
                let total = archive.entries.reduce(0) { $0 + $1.dataFork.count + $1.resourceFork.count }
                guard total <= limit else {
                    throw CLIError.commandFailed(
                        "The unpacked files are larger than \(limit / 1_048_576) MB. Set --max-size-mb to allow more."
                    )
                }
                var destination = try ExtractionFolder(destDir)
                var extractedFiles = 0
                for entry in archive.entries {
                    guard !entry.pathComponents.isEmpty else { continue }
                    let targetURL = try destination.url(for: entry.pathComponents, isDirectory: entry.isDirectory)
                    if entry.isDirectory {
                        try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
                    } else {
                        try FileManager.default.createDirectory(
                            at: targetURL.deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                        let file = entry.toClassicMacFile()
                        try MacCommandHelpers.writeClassicMacFile(file, to: targetURL)
                        extractedFiles += 1
                        print("Extracted \(destination.relativePath(of: targetURL).sanitizedForDisplay()) (\(file.dataFork.count)B data, \(file.resourceFork.count)B rsrc)")
                    }
                }
                printLine("Extracted \(extractedFiles) file\(extractedFiles == 1 ? "" : "s") to \(destDir.path)")
                return
            }

            // HFS disk image (.dsk, .img, .smi, Disk Copy 4.2 and 6, APM)
            let resourceFork = MetadataPreserver.readResourceFork(at: inputURL.path)
            if HFSVolume.isSupportedDiskImage(dataFork: data, resourceFork: resourceFork) {
                try unpack(inputURL, maxDepth: 1, to: destDir)
                return
            }

            // BinHex 4.0 (.hqx) or MacBinary (.bin)
            let decoded: ClassicMacFile
            let formatLabel: String
            if BinHex4.isBinHex(data) {
                // The decoder also counts the header (at most 83 bytes, with a 63-byte name) and three
                // 2-byte checksums (RFC 1741 Section 3). The size of the forks is checked below.
                decoded = try BinHex4.decode(
                    data, maxDecodedBytes: sizeLimit.givenBytes.map { Int($0) + 128 } ?? BinHex4.defaultMaxDecodedBytes
                )
                formatLabel = "BinHex 4.0"
            } else if let version = MacBinary.detectVersion(data) {
                decoded = try MacBinary.decode(data)
                formatLabel = "MacBinary \(MacCommandHelpers.romanVersion(version))"
            } else {
                if HFSVolume.isDiskImage(dataFork: data, resourceFork: resourceFork) {
                    // Says why the image can't be read.
                    _ = try HFSVolume.parse(dataFork: data, resourceFork: resourceFork)
                }
                throw ValidationError("Unsupported archive format in '\(inputURL.lastPathComponent)'. Expected MacBinary (.bin), BinHex 4.0 (.hqx), StuffIt (.sit), a macOS .zip, or an HFS disk image.")
            }

            if let limit = sizeLimit.givenBytes, decoded.dataFork.count + decoded.resourceFork.count > limit {
                throw CLIError.commandFailed("The file is larger than --max-size-mb allows.")
            }

            var destination = try ExtractionFolder(destDir)
            let targetURL = try destination.url(for: [decoded.filename], isDirectory: false)
            try MacCommandHelpers.writeClassicMacFile(decoded, to: targetURL)
            printLine("Decoded [\(formatLabel)] -> \(targetURL.path)")
            print("  Type/Creator: \(MacCommandHelpers.formatFourCC(decoded.fileType)) / \(MacCommandHelpers.formatFourCC(decoded.creator))  data=\(decoded.dataFork.count)B  rsrc=\(decoded.resourceFork.count)B")
        }
    }

    // MARK: - `aft mac diskimage`

    struct DiskImage: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "diskimage",
            abstract: "List or extract files from Classic Mac HFS disk images (.dsk, .img, Disk Copy 4.2, APM)",
            subcommands: [List.self, Extract.self]
        )

        @OptionGroup var parent: MacCommand

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "list",
                abstract: "List files and folders inside a Classic Mac HFS disk image"
            )

            @OptionGroup var parent: DiskImage

            @Argument(help: "Path to HFS disk image (.dsk, .img, .smi, Disk Copy 4.2 or 6, or MacBinary-wrapped)")
            var image: String

            @Option(name: [.short, .long], help: "Inner HFS directory path to list (default: root '/')")
            var path: String = "/"

            func run() async throws {
                parent.parent.root.globalOptions.configureLogging()
                let imageURL = MacCommandHelpers.expandURL(image)
                let volume = try MacCommandHelpers.openDiskImage(at: imageURL)

                let dirID = try volume.directoryID(at: AFPPath.names(inSlashOrColonPath: path, volumeName: volume.volumeName))
                let items = volume.contents(ofDirectoryID: dirID)

                MacCommandHelpers.printHFSVolumeHeader(volume)
                print("Path:          \(path)")
                print("Entries:       \(items.count)")
                MacCommandHelpers.printHFSCatalogItems(items, indent: "  ")
            }
        }

        struct Extract: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "extract",
                abstract: "Extract a file from a Classic Mac HFS disk image preserving forks and FinderInfo"
            )

            @OptionGroup var parent: DiskImage

            @Argument(help: "Path to HFS disk image (.dsk, .img, .smi, Disk Copy 4.2 or 6, or MacBinary-wrapped)")
            var image: String

            @Argument(help: "Inner path to the file inside the HFS volume (e.g. 'System Folder/Finder' or '/Read Me')")
            var innerPath: String

            @Option(name: [.short, .long], help: "Output local file path (default: ./<filename>, with a number when that is already there)")
            var output: String?

            func run() async throws {
                parent.parent.root.globalOptions.configureLogging()
                let imageURL = MacCommandHelpers.expandURL(image)
                let volume = try MacCommandHelpers.openDiskImage(at: imageURL)

                let item = try volume.item(at: AFPPath.names(inSlashOrColonPath: innerPath, volumeName: volume.volumeName))
                guard !item.isDirectory else {
                    throw ValidationError("'\(innerPath)' is a directory; specify a file path to extract.")
                }

                let file = try volume.extractFile(item)
                let destURL: URL
                if let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    destURL = MacCommandHelpers.expandURL(output)
                } else {
                    // The disk image chose this name, so it must not replace anything.
                    var destination = try ExtractionFolder(
                        URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                    )
                    destURL = try destination.url(for: [file.filename], isDirectory: false)
                }

                try FileManager.default.createDirectory(
                    at: destURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try MacCommandHelpers.writeClassicMacFile(file, to: destURL)
                printLine("Extracted '\(innerPath)' -> \(destURL.path)")
                print("  Type/Creator: \(MacCommandHelpers.formatFourCC(file.fileType)) / \(MacCommandHelpers.formatFourCC(file.creator))  data=\(file.dataFork.count)B  rsrc=\(file.resourceFork.count)B")
            }
        }
    }

    // MARK: - `aft mac resources`

    struct Resources: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "resources",
            abstract: "List, decode, disassemble, or export Classic Mac resources (DLOG/DITL, MENU, CURS, PAT , cicn, NFNT, clut, vers, SIZE, cfrg, CODE, PICT, snd , etc.)"
        )

        @OptionGroup var parent: MacCommand

        @Argument(help: "Path to a local file, raw resource fork, AppleDouble sidecar, MacBinary (.bin), or BinHex (.hqx)")
        var file: String

        @Option(name: [.short, .long], help: "Filter and decode resources of a specific 4-character type (e.g. 'DLOG', 'CODE', 'vers', 'PICT', 'snd ', 'cicn')")
        var type: String?

        @Option(name: .long, parsing: .unconditional, help: "Filter to a specific signed 16-bit resource ID")
        var id: Int16?

        @Flag(name: .long, help: "Force Motorola 68000 disassembly of the matching resource(s)")
        var disasm: Bool = false

        @Flag(name: .long, help: "Show raw hex dump instead of structured decoding")
        var hex: Bool = false

        @Option(name: [.short, .long], help: "Export the first matching resource (.wav for snd , .png for visual resources, .s for 68K code, .txt or raw .bin)")
        var export: String?

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let url = MacCommandHelpers.expandURL(file)
            let loaded = try MacCommandHelpers.loadForks(from: url)

            guard !loaded.resourceFork.isEmpty else {
                throw ValidationError("No resource fork found in '\(url.lastPathComponent)'.")
            }
            guard let allResources = ResourceFork.parse(loaded.resourceFork) else {
                throw ValidationError("Could not parse Classic Mac resource fork in '\(url.lastPathComponent)'.")
            }

            let filtered = allResources.filter { res in
                if let type, !type.isEmpty, res.type.stringValue != type {
                    return false
                }
                if let id, res.id != id {
                    return false
                }
                return true
            }

            if filtered.isEmpty {
                print("No matching resources found.")
                return
            }

            if let exportPath = export, !exportPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let first = filtered.first else { return }
                let outURL = MacCommandHelpers.expandURL(exportPath)
                let typeStr = first.type.stringValue
                let ext = outURL.pathExtension.lowercased()
                let decoded = MacResourceDecoder.decode(
                    type: typeStr,
                    id: first.id,
                    data: first.data,
                    allResources: allResources,
                    pairedDataFork: loaded.dataFork
                )

                let payload: Data
                let kindDesc: String
                if ext == "bin" || ext == "raw" {
                    payload = first.data
                    kindDesc = "raw bytes"
                } else if ext == "wav", case .sound(let snd) = decoded {
                    payload = snd.wavData()
                    kindDesc = "WAV audio"
                } else if ext == "png", let decoded, let png = MacResourceDecoder.exportPNG(for: decoded) {
                    payload = png
                    kindDesc = "PNG image"
                } else if ext == "s" || disasm {
                    let asm = Mac68KDisassembler.disassemble(first.data, resourceType: typeStr, resourceID: first.id).formattedAssembly()
                    payload = Data(asm.utf8)
                    kindDesc = "68K disassembly"
                } else if hex {
                    payload = Data(MacResourceDecoder.formatHexDump(first.data, limit: first.data.count).utf8)
                    kindDesc = "hex dump"
                } else if let decoded {
                    if case .sound(let snd) = decoded, ext.isEmpty {
                        payload = snd.wavData()
                        kindDesc = "WAV audio"
                    } else if let png = MacResourceDecoder.exportPNG(for: decoded), ext == "png" {
                        payload = png
                        kindDesc = "PNG image"
                    } else {
                        payload = Data(MacResourceDecoder.formatText(for: decoded).utf8)
                        kindDesc = "decoded text"
                    }
                } else {
                    payload = first.data
                    kindDesc = "raw bytes"
                }

                try FileManager.default.createDirectory(
                    at: outURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try payload.write(to: outURL, options: .atomic)
                printLine("Exported '\(typeStr)' ID \(first.id) (\(kindDesc), \(payload.count) bytes) -> \(outURL.path)")
                return
            }

            let dumpPayloads = (type != nil || id != nil || disasm || hex)
            if !dumpPayloads {
                print("Resources in \(loaded.displayName.sanitizedForDisplay()) (\(filtered.count) total):")
                MacCommandHelpers.printResourceSummary(filtered)
                return
            }

            for res in filtered {
                let typeStr = res.type.stringValue
                let nameSuffix = res.name.map { " \"\($0.sanitizedForDisplay())\"" } ?? ""
                print("=== '\(typeStr)' ID \(res.id)\(nameSuffix) (\(res.data.count) bytes) ===")
                if hex {
                    print(MacResourceDecoder.formatHexDump(res.data, limit: res.data.count))
                } else if disasm {
                    let d = Mac68KDisassembler.disassemble(res.data, resourceType: typeStr, resourceID: res.id)
                    print(d.formattedAssembly())
                } else {
                    MacCommandHelpers.printDecodedResource(
                        type: typeStr,
                        id: res.id,
                        data: res.data,
                        allResources: allResources,
                        pairedDataFork: loaded.dataFork
                    )
                }
            }
        }
    }

    // MARK: - `aft mac disasm`

    struct Disasm: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "disasm",
            abstract: "Disassemble Motorola 68000 code resources (CODE, DRVR, WDEF, CDEF, MDEF, LDEF, INIT, cdev) with Classic Mac A-line trap names"
        )

        @OptionGroup var parent: MacCommand

        @Argument(help: "Path to a local file, raw resource fork, AppleDouble sidecar, MacBinary (.bin), or BinHex (.hqx)")
        var file: String

        @Option(name: [.short, .long], help: "4-character code resource type (default: all 68K code resource types)")
        var type: String?

        @Option(name: .long, parsing: .unconditional, help: "Specific signed 16-bit resource ID")
        var id: Int16?

        @Option(name: .long, help: "Maximum number of decoded instructions per resource (default: 2000)")
        var maxInstructions: Int = 2000

        @Option(name: [.short, .long], help: "Optional output .s assembly file path")
        var output: String?

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let url = MacCommandHelpers.expandURL(file)
            let loaded = try MacCommandHelpers.loadForks(from: url)

            guard !loaded.resourceFork.isEmpty else {
                throw ValidationError("No resource fork found in '\(url.lastPathComponent)'.")
            }
            guard let allResources = ResourceFork.parse(loaded.resourceFork) else {
                throw ValidationError("Could not parse Classic Mac resource fork in '\(url.lastPathComponent)'.")
            }

            let matching = allResources.filter { res in
                let t = res.type.stringValue
                if let type, !type.isEmpty {
                    if t != type { return false }
                } else if !Mac68KDisassembler.isCodeResourceType(t) {
                    return false
                }
                if let id, res.id != id { return false }
                return true
            }.sorted { lhs, rhs in
                if lhs.type.stringValue != rhs.type.stringValue {
                    return lhs.type.stringValue < rhs.type.stringValue
                }
                return lhs.id < rhs.id
            }

            guard !matching.isEmpty else {
                throw ValidationError("No matching 68K code resources found in '\(url.lastPathComponent)'.")
            }

            var sections: [String] = []
            for res in matching {
                let disasm = Mac68KDisassembler.disassemble(
                    res.data,
                    resourceType: res.type.stringValue,
                    resourceID: res.id,
                    maxInstructions: max(1, maxInstructions)
                )
                sections.append(disasm.formattedAssembly())
            }
            let combined = sections.joined(separator: "\n\n")

            if let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let outURL = MacCommandHelpers.expandURL(output)
                try FileManager.default.createDirectory(
                    at: outURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(combined.utf8).write(to: outURL, options: .atomic)
                printLine("Disassembled \(matching.count) resource(s) -> \(outURL.path)")
            } else {
                print(combined)
            }
        }
    }

    // MARK: - `aft mac icon`

    struct Icon: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "icon",
            abstract: "Render a Classic Mac icon from a local file, resource fork, MacBinary (.bin), or BinHex (.hqx) to PNG"
        )

        @OptionGroup var parent: MacCommand

        @Argument(help: "Path to a local file, resource fork, AppleDouble sidecar, MacBinary (.bin), or BinHex (.hqx)")
        var file: String

        @Option(name: [.short, .long], help: "Preferred icon dimension in pixels: 16 or 32 (default: 32)")
        var size: Int = 32

        @Option(name: [.short, .long], help: "Output PNG file path (default: <filename>-icon.png)")
        var output: String?

        func validate() throws {
            if size != 16 && size != 32 {
                throw ValidationError("--size must be 16 or 32.")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let url = MacCommandHelpers.expandURL(file)
            let loaded = try MacCommandHelpers.loadForks(from: url)

            guard !loaded.resourceFork.isEmpty else {
                throw ValidationError("No resource fork found in '\(url.lastPathComponent)'.")
            }

            let fileTypeHint = loaded.fileType.flatMap { $0.value != 0 ? $0.stringValue : nil }
            guard let extracted = MacIconParser.extractIconWithMetadata(
                from: loaded.resourceFork,
                preferSmall: size == 16,
                fileType: fileTypeHint
            ) else {
                throw ValidationError("No Classic Mac icon resource (icl8/icl4/ICN#/ics8/ics4/ics#) found in '\(url.lastPathComponent)'.")
            }

            guard let pngData = extracted.icon.toPNG() else {
                throw ValidationError("Could not encode extracted icon to PNG.")
            }

            let outputURL: URL
            if let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                outputURL = MacCommandHelpers.expandURL(output)
            } else {
                let stem = url.deletingPathExtension().lastPathComponent
                let safeStem = MacCommandHelpers.sanitizePathComponent(stem.isEmpty ? "icon" : stem)
                outputURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
                    .appendingPathComponent("\(safeStem)-icon.png")
            }

            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try pngData.write(to: outputURL, options: .atomic)

            printLine("Rendered Classic Mac icon -> \(outputURL.path)")
            print("  Resource: '\(extracted.resourceType)' ID \(extracted.resourceID) (\(extracted.icon.width)x\(extracted.icon.height), \(pngData.count) bytes PNG)")
        }
    }

    // MARK: - `aft mac macpaint`

    struct MacPaint: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "macpaint",
            abstract: "Inspect a Classic MacPaint ('PNTG') document and optionally export it as PNG"
        )

        @OptionGroup var parent: MacCommand

        @Argument(help: "Path to a MacPaint ('PNTG') file (raw or MacBinary-wrapped)")
        var file: String

        @Option(name: [.short, .long], help: "Optional output PNG file path")
        var output: String?

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let url = MacCommandHelpers.expandURL(file)
            let data = try MacCommandHelpers.readFileData(at: url)

            guard let decoded = MacPaintDecoder.decode(data) else {
                throw ValidationError("Could not decode '\(url.lastPathComponent)' as a MacPaint ('PNTG') document.")
            }

            MacCommandHelpers.printMacPaintSummary(decoded, name: url.lastPathComponent)

            if let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let pngData = decoded.toPNG() else {
                    throw ValidationError("Could not encode MacPaint bitmap to PNG.")
                }
                let outputURL = MacCommandHelpers.expandURL(output)
                try FileManager.default.createDirectory(
                    at: outputURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try pngData.write(to: outputURL, options: .atomic)
                printLine("Exported PNG:  \(outputURL.path) (\(pngData.count) bytes)")
            }
        }
    }

    // MARK: - `aft mac hypercard`

    struct HyperCard: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "hypercard",
            abstract: "Inspect a Classic HyperCard 1.x/2.x ('STAK') stack, export a card PNG, or dump HyperTalk scripts"
        )

        @OptionGroup var parent: MacCommand

        @Argument(help: "Path to a HyperCard ('STAK') stack file (raw or MacBinary-wrapped)")
        var file: String

        @Option(name: [.short, .long], help: "1-based card number to inspect or render (default: 1)")
        var card: Int = 1

        @Flag(name: .long, help: "Print all HyperTalk scripts in the stack to stdout")
        var scripts: Bool = false

        @Option(name: .long, help: "Export the selected card as a PNG image")
        var exportPng: String?

        @Option(name: .long, help: "Export all HyperTalk scripts to a plain-text file")
        var exportScripts: String?

        @Flag(name: .long, help: "Omit field and button overlays when rendering card PNG")
        var noOverlays: Bool = false

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let url = MacCommandHelpers.expandURL(file)
            let data = try MacCommandHelpers.readFileData(at: url)

            guard let stack = HyperCardStackDecoder.decode(data) else {
                throw ValidationError("Could not decode '\(url.lastPathComponent)' as a HyperCard ('STAK') stack.")
            }

            MacCommandHelpers.printHyperCardSummary(stack, name: url.lastPathComponent)

            if !stack.cards.isEmpty {
                let cardIdx = card - 1
                guard cardIdx >= 0 && cardIdx < stack.cards.count else {
                    throw ValidationError("--card \(card) is out of range (stack has \(stack.cards.count) card\(stack.cards.count == 1 ? "" : "s")).")
                }
                let activeCard = stack.cards[cardIdx]
                let activeBg = stack.background(for: activeCard)
                let cardTitle = activeCard.name.isEmpty ? "" : " \"\(activeCard.name.sanitizedForDisplay())\""
                print("Selected Card: #\(card) (ID \(activeCard.id)\(cardTitle), background ID \(activeCard.backgroundID))")
                let allParts = (activeBg?.parts ?? []) + activeCard.parts
                for part in allParts {
                    let scope = part.isBackgroundPart ? "bkgnd" : "card"
                    let kind = part.kind.rawValue
                    let namePart = part.name.isEmpty ? "" : " \"\(part.name.sanitizedForDisplay())\""
                    let text = stack.resolvedText(for: part, on: activeCard, background: activeBg)
                    let textPreview = text.isEmpty ? "" : " -> \"\(text.replacingOccurrences(of: "\n", with: "\\n").prefix(60))\""
                    printLine("  [\(scope) \(kind) #\(part.id)]\(namePart) \(part.style.label) (\(part.rect.left),\(part.rect.top),\(part.rect.right),\(part.rect.bottom))\(textPreview)")
                }

                if let exportPng, !exportPng.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    guard let pngData = stack.renderCardPNG(cardIndex: cardIdx, includePartOverlays: !noOverlays) else {
                        throw ValidationError("Could not render HyperCard card #\(card) to PNG.")
                    }
                    let pngURL = MacCommandHelpers.expandURL(exportPng)
                    try FileManager.default.createDirectory(
                        at: pngURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try pngData.write(to: pngURL, options: .atomic)
                    printLine("Exported PNG:  \(pngURL.path) (\(pngData.count) bytes)")
                }
            }

            if scripts {
                print("")
                printText(stack.exportAllScriptsText(stackName: url.lastPathComponent))
            }

            if let exportScripts, !exportScripts.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let txtURL = MacCommandHelpers.expandURL(exportScripts)
                let txt = stack.exportAllScriptsText(stackName: url.lastPathComponent)
                try FileManager.default.createDirectory(
                    at: txtURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(txt.utf8).write(to: txtURL, options: .atomic)
                printLine("Exported Scripts: \(txtURL.path) (\(stack.allScripts().count) script(s))")
            }
        }
    }
}

// MARK: - Shared Helpers for `aft mac`

/// Gives the items of one archive their places in a folder, without replacing anything that is already there.
///
/// The archive chooses the names, and the folder is often the current one, so a file called `.profile` must not take
/// the place of the user's. Such an item gets a number, as in ``ClassicMacLocalUnpackWriter``.
struct ExtractionFolder {
    private let directory: URL
    /// The local path of each folder of the archive, by its path in the archive.
    private var folders: [[String]: [String]] = [[]: []]
    /// The names in use in each local folder. Folders made here start empty.
    private var usedNames: [[String]: Set<String>]

    /// - Parameter directory: A folder that exists.
    init(_ directory: URL) throws {
        self.directory = directory
        usedNames = [[]: try ClassicMacLocalUnpackWriter.lowercasedNames(in: directory)]
    }

    /// Where to write the item at `path` in the archive.
    mutating func url(for path: [String], isDirectory: Bool) throws -> URL {
        let components = path.map(MacCommandHelpers.sanitizePathComponent)
        // A link with the archive's own name is refused rather than avoided, so that the user gets to know about it.
        _ = try MacCommandHelpers.extractionURL(
            Array(components.prefix(1)), in: directory, isDirectory: isDirectory || components.count > 1
        )
        let local = isDirectory ? folder(path) : newItem(path, isFile: true)
        return try MacCommandHelpers.extractionURL(local, in: directory, isDirectory: isDirectory)
    }

    /// `url` as a path below the folder, for messages.
    func relativePath(of url: URL) -> String {
        url.pathComponents.dropFirst(directory.pathComponents.count).joined(separator: "/")
    }

    private mutating func folder(_ path: [String]) -> [String] {
        if let known = folders[path] { return known }
        let local = newItem(path, isFile: false)
        folders[path] = local
        return local
    }

    private mutating func newItem(_ path: [String], isFile: Bool) -> [String] {
        let parent = folder(Array(path.dropLast()))
        let name = ClassicMacLocalUnpackWriter.uniqueLocalName(
            base: MacCommandHelpers.sanitizePathComponent(path.last ?? "Untitled"),
            usedLowercased: &usedNames[parent, default: []],
            isFile: isFile
        )
        return parent + [name]
    }
}

/// Reads Mac files for the `aft mac` commands.
enum MacCommandHelpers {
    /// A Mac file, taken out of its archive or encoding.
    struct LoadedForks {
        let displayName: String
        let dataFork: Data
        let resourceFork: Data
        let fileType: ClassicMacFormats.FourCharCode?
    }

    static func expandURL(_ path: String, isDirectory: Bool = false) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: isDirectory)
    }

    static func readFileData(at url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch {
            throw ValidationError("Could not read '\(url.path)': \(error.localizedDescription)")
        }
    }

    /// The HFS volume in the disk image at `url`. A Disk Copy 6 (NDIF) image has its chunk map in the
    /// resource fork (docs/reverse-engineering/08-archives-media.md, section 3.2), so both forks are read.
    static func openDiskImage(at url: URL) throws -> HFSVolume {
        try HFSVolume.parse(
            dataFork: readFileData(at: url),
            resourceFork: MetadataPreserver.readResourceFork(at: url.path)
        )
    }

    /// Load data fork, resource fork, and optional HFS File Type from a local file,
    /// transparently unwrapping BinHex (.hqx), MacBinary (.bin), AppleDouble (._*),
    /// raw resource fork files, or native macOS/Linux resource forks.
    static func loadForks(from url: URL) throws -> LoadedForks {
        let raw = try readFileData(at: url)

        if BinHex4.isBinHex(raw), let decoded = try? BinHex4.decode(raw) {
            return LoadedForks(
                displayName: decoded.filename,
                dataFork: decoded.dataFork,
                resourceFork: decoded.resourceFork,
                fileType: decoded.fileType
            )
        }
        if MacBinary.detectVersion(raw) != nil, let decoded = try? MacBinary.decode(raw) {
            return LoadedForks(
                displayName: decoded.filename,
                dataFork: decoded.dataFork,
                resourceFork: decoded.resourceFork,
                fileType: decoded.fileType
            )
        }
        if let ad = AppleDouble.parse(raw), let rsrc = ad.resourceFork, !rsrc.isEmpty {
            let fi = ad.finderInfo.flatMap { $0.count >= 32 ? FinderInfo(data: $0) : nil }
            return LoadedForks(
                displayName: url.lastPathComponent,
                dataFork: Data(),
                resourceFork: rsrc,
                fileType: fi?.fileType
            )
        }
        if let nativeRsrc = MetadataPreserver.readResourceFork(at: url.path), !nativeRsrc.isEmpty {
            let fi = MetadataPreserver.getFinderInfo(at: url.path)
            return LoadedForks(
                displayName: url.lastPathComponent,
                dataFork: raw,
                resourceFork: nativeRsrc,
                fileType: fi?.fileType
            )
        }
        if ResourceFork.parse(raw) != nil {
            return LoadedForks(
                displayName: url.lastPathComponent,
                dataFork: Data(),
                resourceFork: raw,
                fileType: nil
            )
        }
        let fi = MetadataPreserver.getFinderInfo(at: url.path)
        return LoadedForks(
            displayName: url.lastPathComponent,
            dataFork: raw,
            resourceFork: Data(),
            fileType: fi?.fileType
        )
    }

    static func writeClassicMacFile(_ file: ClassicMacFile, to url: URL) throws {
        try file.dataFork.write(to: url, options: .atomic)
        #if !os(macOS)
        // On macOS the resource fork went with the file that was replaced. Here it is in a file of its own.
        try MetadataPreserver.removeSidecar(at: url.path)
        #endif
        if !file.resourceFork.isEmpty {
            try MetadataWriter.writeResourceFork(file.resourceFork, to: url)
        }
        let fi = file.finderInfo
        if fi.fileType.value != 0 || fi.creator.value != 0 || fi.finderFlags.rawValue != 0 {
            try? MetadataWriter.writeFinderInfo(fi.data, to: url)
        }
        if let modDate = file.modificationDate {
            try? MetadataWriter.writeModificationDate(modDate, to: url)
        }
    }

    static func sanitizePathComponent(_ raw: String) -> String {
        let cleaned = raw
            .replacingScalars {
                switch $0.value {
                case 0x2F, 0x5C: "-"
                // Control characters would reach the terminal whenever the folder is listed.
                case 0..<0x20, 0x7F...0x9F: nil
                default: $0
                }
            }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "Untitled"
        }
        return cleaned
    }

    /// Where an archive entry goes below `directory`, or an error when it could end up elsewhere.
    ///
    /// `directory` itself may be a link, because the user chose it. A link below it is refused: the
    /// archive picks the names there, so writing through one could change a file the user did not expect.
    static func extractionURL(_ components: [String], in directory: URL, isDirectory: Bool = false) throws -> URL {
        var url = directory
        for component in components {
            url.appendPathComponent(component)
            try refuseLink(at: url)
        }
        #if !canImport(Darwin)
        // Here the resource fork and Finder info go to an AppleDouble file next to the file (RFC 1740).
        if !isDirectory { try refuseLink(at: MetadataWriter.appleDoubleURL(for: url)) }
        #endif
        guard isInsideDirectory(url, directory: directory) else {
            throw ValidationError("Refusing to extract unsafe archive path '\(components.joined(separator: "/").sanitizedForDisplay())'.")
        }
        return url
    }

    private static func refuseLink(at url: URL) throws {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw ValidationError("Refusing to write through the link '\(url.path.sanitizedForDisplay())'.")
        }
    }

    /// True when `fileURL` is `directory` or something below it. Both must start from the same base path.
    ///
    /// This compares the paths as written. `standardizedFileURL` is no help: on macOS it shortens
    /// `/private/var` to `/var` only for a path that exists, so a file that is still to be written
    /// looked as if it were outside its folder.
    static func isInsideDirectory(_ fileURL: URL, directory: URL) -> Bool {
        let base = directory.pathComponents
        let path = fileURL.pathComponents
        return path.starts(with: base) && !path.dropFirst(base.count).contains("..")
    }

    static func romanVersion(_ version: MacBinaryVersion) -> String {
        switch version {
        case .v1: return "I"
        case .v2: return "II"
        case .v3: return "III"
        }
    }

    static func formatFourCC(_ code: ClassicMacFormats.FourCharCode) -> String {
        code.value == 0 ? "----" : code.stringValue.sanitizedForDisplay()
    }

    static func printClassicMacFileSummary(_ file: ClassicMacFile) {
        print("Filename:      \(file.filename.sanitizedForDisplay())")
        print("Type/Creator:  \(formatFourCC(file.fileType)) / \(formatFourCC(file.creator))")
        print("Finder Flags:  0x\(String(file.finderFlags.rawValue, radix: 16, uppercase: true))")
        print("Data Fork:     \(file.dataFork.count) bytes (\(SizeFormatter.formatLong(Int64(file.dataFork.count))))")
        let rsrcCount = file.resourceFork.isEmpty ? 0 : (ResourceFork.parse(file.resourceFork)?.count ?? 0)
        print("Resource Fork: \(file.resourceFork.count) bytes (\(rsrcCount) resource\(rsrcCount == 1 ? "" : "s"))")
        if let created = file.creationDate {
            print("Created:       \(Utilities.DateFormatter.formatCompact(created))")
        }
        if let modified = file.modificationDate {
            print("Modified:      \(Utilities.DateFormatter.formatCompact(modified))")
        }
        if let comment = file.comment, !comment.isEmpty {
            print("Comment:       \(comment.sanitizedForDisplay())")
        }
    }

    static func printHFSVolumeHeader(_ volume: HFSVolume) {
        print("Volume Name:   \(volume.volumeName.sanitizedForDisplay())")
        print("Container:     \(volume.containerFormat.rawValue)")
        print("Capacity:      \(SizeFormatter.formatLong(volume.totalBytes)) (\(SizeFormatter.formatLong(volume.freeBytes)) free, \(volume.allocationBlockSize)B blocks)")
        if let valid = volume.diskCopyChecksumValid {
            print("DC42 Checksum: \(valid ? "valid" : "invalid")")
        }
        if let modified = volume.modificationDate {
            print("Modified:      \(Utilities.DateFormatter.formatCompact(modified))")
        }
    }

    static func printHFSCatalogItems(_ items: [HFSCatalogItem], indent: String) {
        let sorted = items.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        for item in sorted {
            let safeName = item.name.sanitizedForDisplay()
            if item.isDirectory {
                print("\(indent)[DIR]  \(safeName)/  (\(item.offspringCount) item\(item.offspringCount == 1 ? "" : "s"))")
            } else {
                let typeStr = formatFourCC(item.finderInfo.fileType)
                let creatorStr = formatFourCC(item.finderInfo.creator)
                print("\(indent)[FILE] \(safeName)  \(typeStr)/\(creatorStr)  data=\(item.dataForkLength)B  rsrc=\(item.resourceForkLength)B")
            }
        }
    }

    static func printResourceSummary(_ resources: [ResourceFork.Resource]) {
        var byType: [String: [ResourceFork.Resource]] = [:]
        for res in resources {
            byType[res.type.stringValue, default: []].append(res)
        }
        for typeStr in byType.keys.sorted() {
            guard let list = byType[typeStr] else { continue }
            let sorted = list.sorted { $0.id < $1.id }
            print("  '\(typeStr)' (\(sorted.count)):")
            for res in sorted {
                let namePart = res.name.map { " \"\($0.sanitizedForDisplay())\"" } ?? ""
                print("    ID \(res.id)\(namePart)  (\(res.data.count) bytes)")
            }
        }
    }

    static func printDecodedResource(
        type: String,
        id: Int16,
        data: Data,
        allResources: [ResourceFork.Resource],
        pairedDataFork: Data
    ) {
        if let decoded = MacResourceDecoder.decode(
            type: type,
            id: id,
            data: data,
            allResources: allResources,
            pairedDataFork: pairedDataFork
        ) {
            printText(MacResourceDecoder.formatText(for: decoded))
            return
        }
        print(MacResourceDecoder.formatHexDump(data, limit: data.count))
    }

    static func printMacPaintSummary(_ decoded: DecodedMacPaint, name: String) {
        print("Format:        Classic MacPaint ('PNTG')\(decoded.hadMacBinaryHeader ? " [MacBinary-wrapped]" : "")")
        print("Name:          \(name.sanitizedForDisplay())")
        print("Dimensions:    \(decoded.width) x \(decoded.height) pixels (1-bit monochrome, \(decoded.decodedScanlines)/720 scanlines)")
        print("Header Ver:    \(decoded.version) (\(decoded.hasCustomPatterns ? "\(decoded.patterns.count) custom patterns" : "default patterns"))")
    }

    static func printHyperCardSummary(_ stack: HyperCardStack, name: String) {
        let genLabel = stack.isHyperCard2 ? "HyperCard 2.x" : "HyperCard 1.x"
        print("Format:        \(genLabel) Stack ('STAK', format v\(stack.formatVersion))\(stack.hadMacBinaryHeader ? " [MacBinary-wrapped]" : "")")
        print("Name:          \(name.sanitizedForDisplay())")
        print("Created By:    HyperCard \(stack.createdByVersion) (modified by \(stack.modifiedByVersion))")
        print("Card Size:     \(stack.cardWidth) x \(stack.cardHeight) pixels")
        print("Contents:      \(stack.cards.count) card\(stack.cards.count == 1 ? "" : "s"), \(stack.backgrounds.count) background\(stack.backgrounds.count == 1 ? "" : "s"), \(stack.bitmaps.count) bitmap\(stack.bitmaps.count == 1 ? "" : "s"), \(stack.allScripts().count) script\(stack.allScripts().count == 1 ? "" : "s")")
        print("User Level:    \(stack.userLevelLabel)")
        let blocksSummary = stack.blockCounts
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        print("Blocks:        \(blocksSummary)")
    }
}
