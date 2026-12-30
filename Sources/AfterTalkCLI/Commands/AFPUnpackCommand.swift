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

    @Flag(name: [.long, .customLong("inspect")], help: "Unpack in memory and print the unwrapped layer chain and file tree without writing or connecting")
    var dryRun: Bool = false

    @Option(name: [.short, .long], help: "Extract all unpacked layers into a local directory instead of uploading to AFP")
    var outputDir: String?

    // MARK: - Unpacker Safety & Format Options

    @Option(name: .long, help: "Maximum nested archive layers to peel (default: 4)")
    var maxDepth: Int = 4

    @Option(name: .long, help: "Maximum total unpacked size in MiB (default: 256)")
    var maxSizeMB: Int = 256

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

    @Flag(name: .long, help: "Clear kHasBeenInited on uploaded APPL files so Classic Finder auto-registers BNDL icons")
    var clearHasBeenInited: Bool = false

    // MARK: - AFP Connection Options

    @Option(
        name: [.customShort("H"), .long],
        help: "AFP server hostname/IP (tcp) or AppleTalk net.node.socket (ethertalk/ltoudp/aurp)"
    )
    var host: String?

    @Option(name: .shortAndLong, help: "Port number (default: 548)")
    var port: UInt16 = 548

    @Option(name: .long, help: "Transport: tcp, ethertalk, ltoudp, tashtalk, or aurp (auto-detected from host format)")
    var transport: String?

    @Flag(name: .long, help: "Shortcut for --transport ltoudp (LocalTalk over UDP 239.192.76.84:1954)")
    var ltoudp: Bool = false

    @Option(name: .long, help: "LToUDP multicast group (default: 239.192.76.84)")
    var ltoudpGroup: String = LToUDPConstants.defaultMulticastGroup

    @Option(name: .long, help: "LToUDP multicast port (default: 1954)")
    var ltoudpPort: UInt16 = LToUDPConstants.defaultPort

    @Option(name: .long, help: "TashTalk USB serial device path (implies --transport tashtalk)")
    var serialDevice: String?

    @Option(name: .long, help: "AURP tunnel peer host[:port] (implies --transport aurp, default port 387)")
    var aurp: String?

    @Option(name: .long, help: "Local UDP port for AURP peering (default: 387)")
    var aurpLocalPort: UInt16 = AURPConstants.defaultPort

    @Option(name: [.short, .long], help: "Ethernet interface for EtherTalk (default: auto)")
    var interface: String?

    @Option(name: .long, help: "Local AppleTalk node ID for ethertalk/ltoudp (default: auto)")
    var localNode: UInt8?

    @Option(name: .shortAndLong, help: "Username for AFP authentication")
    var user: String?

    @Option(name: [.customShort("P"), .long], help: "Password (prefer --password-stdin or AFTERTALK_PASSWORD env var)")
    var pass: String?

    @Flag(name: .long, help: "Read password from stdin")
    var passwordStdin: Bool = false

    @Flag(name: .shortAndLong, help: "Connect as guest")
    var guest: Bool = false

    @Option(name: .long, help: "Explicit UAM (guest, cleartext, randnum, 2way, dhcast128, dhx2)")
    var uam: String?

    @Option(name: .shortAndLong, help: "Volume name to open")
    var volume: String?

    @Option(name: .long, help: "Volume password for password-protected AFP volumes. Visible in the process list, prefer AFTERTALK_VOLUME_PASSWORD")
    var volumePassword: String?

    func validate() throws {
        guard maxDepth >= 1 && maxDepth <= 16 else {
            throw ValidationError("--max-depth must be between 1 and 16.")
        }
        guard maxSizeMB >= 1 && maxSizeMB <= 2048 else {
            throw ValidationError("--max-size-mb must be between 1 and 2048.")
        }
        guard maxFiles >= 1 else {
            throw ValidationError("--max-files must be at least 1.")
        }
        if !dryRun && outputDir == nil && host == nil {
            throw ValidationError("Specify --host <server> to upload to AFP, --output-dir <dir> to extract locally, or --dry-run to inspect.")
        }
        if let t = transport?.lowercased(),
           t != "tcp" && t != "ethertalk" && t != "ltoudp" && t != "tashtalk" && t != "aurp" {
            throw ValidationError("Invalid transport. Use 'tcp', 'ethertalk', 'ltoudp', 'tashtalk', or 'aurp'.")
        }
        if transport?.lowercased() == "ethertalk" && interface == nil {
            throw ValidationError("--interface is required when using --transport ethertalk.")
        }
        if transport?.lowercased() == "aurp" && aurp == nil {
            throw ValidationError("--aurp <peer-host[:387]> is required when using --transport aurp.")
        }
        if let rawUAM = uam {
            guard let parsed = Self.parseLoginMethod(rawUAM) else {
                throw ValidationError("Invalid --uam '\(rawUAM)'. Use 'guest', 'cleartext', 'randnum', '2way', 'dhcast128', or 'dhx2'.")
            }
            if parsed != .guest && user == nil {
                throw ValidationError("--user is required when specifying --uam '\(rawUAM)'.")
            }
        }
    }

    func run() async throws {
        parent.root.globalOptions.configureLogging()

        let inputURL = MacCommandHelpers.expandURL(archive)
        let options = ClassicMacUnpackOptions(
            maxDepth: maxDepth,
            maxTotalBytes: Int64(maxSizeMB) * 1024 * 1024,
            maxSingleFileBytes: min(Int64(maxSizeMB) * 1024 * 1024, Int64(ClassicMacUnpackOptions.defaultOptions.maxSingleFileBytes)),
            maxFileCount: maxFiles,
            unpackDiskImages: !noDiskImages,
            unpackMacZip: !noZip,
            depthLimitPolicy: strictDepth ? .fail : .keepAsLeaf
        )

        let result = try ClassicMacUnpacker.unpack(fileURL: inputURL, options: options)
        printSummaryHeader(result)

        if dryRun {
            printTree(result)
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
            return
        }

        guard let host else {
            throw ValidationError("--host is required for remote AFP upload.")
        }
        try await uploadToAFP(result: result, host: host)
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
        let transportMode: String
        if aurp != nil {
            transportMode = "aurp"
        } else if serialDevice != nil || (interface.map { TashTalkConstants.isTashTalkInterface($0) } ?? false) {
            transportMode = "tashtalk"
        } else if ltoudp {
            transportMode = "ltoudp"
        } else if transport == nil && (interface.map { UDPEthernetSpec.isUDPEthernetInterface($0) } ?? false) {
            transportMode = "ethertalk"
        } else {
            transportMode = transport?.lowercased() ?? NetworkInterfaces.detectTransport(from: host)
        }

        let factory = try parent.root.globalOptions.makeServiceFactory()
        let networkTransport: NetworkTransport
        let serverAddress: AppleTalkAddress?
        let node: UInt8?

        switch transportMode {
        case "ethertalk":
            let interfaceName = interface ?? NetworkInterfaces.defaultEthernetInterface()
            networkTransport = .etherTalk(interface: interfaceName)
            serverAddress = try AddressParser.parseAddress(host)
            node = localNode ?? 1
        case "ltoudp":
            networkTransport = .ltoUDP(group: ltoudpGroup, port: ltoudpPort)
            serverAddress = try AddressParser.parseAddress(host)
            node = localNode
        case "tashtalk":
            let rawDev = serialDevice ?? interface ?? SerialPortDiscovery.availableDevices().first?.path ?? ""
            let devPath = TashTalkConstants.parseSpec(rawDev) ?? rawDev.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !devPath.isEmpty else {
                throw ValidationError("--serial-device <path> is required for --transport tashtalk.")
            }
            networkTransport = .tashTalk(device: devPath)
            serverAddress = try AddressParser.parseAddress(host)
            node = localNode
        case "aurp":
            guard let aurpSpec = aurp, let parsed = AURPConstants.parseSpec(aurpSpec) else {
                throw ValidationError("Invalid --aurp peer specification.")
            }
            networkTransport = .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: aurpLocalPort)
            serverAddress = try AddressParser.parseAddress(host)
            node = localNode ?? 1
        default:
            networkTransport = .tcp(host: host, port: port)
            serverAddress = nil
            node = nil
        }

        let afpTransport = factory.createTransport(
            transport: networkTransport,
            serverAddress: serverAddress,
            localNode: node
        )
        let session = AFPSession(
            config: AFPSessionConfig(transport: networkTransport),
            transport: afpTransport
        )
        try await session.connect()

        do {
            let explicitMethod = uam.flatMap(Self.parseLoginMethod)
            if guest || explicitMethod == .guest {
                try await session.loginGuest()
            } else if let username = user {
                let password: String
                if passwordStdin {
                    guard let stdinPass = await TerminalHelpers.readPasswordFromStdinAsync() else {
                        throw ValidationError("Failed to read password from stdin")
                    }
                    password = stdinPass
                } else if let p = pass {
                    password = p
                } else if let envPass = ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] {
                    password = envPass
                } else {
                    print("Password: ", terminator: "")
                    fflush(nil)
                    guard let prompted = await TerminalHelpers.readPasswordAsync() else {
                        await session.disconnect()
                        return
                    }
                    password = prompted
                }
                if let method = explicitMethod {
                    let userBytes = Array(MacRomanCodec.encodeWithReplacement(username))
                    let passBytes = Array(MacRomanCodec.encodeWithReplacement(password))
                    try await session.login(method: method, user: userBytes, password: passBytes)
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
                password: volumePassword ?? AFPVolumePasswordEnvironment.value(ifNeeded: needsVolumePassword)
            )
            guard let volumeID = await session.currentVolumeID else {
                throw ValidationError("Failed to open AFP volume '\(selectedVolume)'.")
            }

            // Navigate to or create destination remote directory path segments.
            let cleanedRemote = (remoteDir ?? "/")
                .split(whereSeparator: { $0 == "/" || $0 == ":" })
                .map(String.init)
                .filter { !$0.isEmpty && $0 != "." }

            try await session.changeDirectory("/")
            for seg in cleanedRemote {
                do {
                    try await session.changeDirectory(seg)
                } catch {
                    try await session.createDirectory(seg)
                    try await session.changeDirectory(seg)
                }
            }

            let targetDirID = await session.directoryID
            let client = await session.afpClient
            let summary = try await ClassicMacAFPUnpackUploader.upload(
                result,
                client: client,
                volumeID: volumeID,
                directoryID: targetDirID,
                wrapMultipleRoots: !noWrap,
                clearHasBeenInitedOnAPPL: clearHasBeenInited
            )

            let destLabel = cleanedRemote.isEmpty ? "/\(selectedVolume)" : "/\(selectedVolume)/\(cleanedRemote.joined(separator: "/"))"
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

    private static func parseLoginMethod(_ raw: String) -> AFPLoginMethod? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "guest", "no user authent", "nouserauthent":
            return .guest
        case "cleartext", "cleartxt", "cleartxt passwrd", "cleartext password":
            return .cleartext
        case "randnum", "randnum exchange":
            return .randnum
        case "2way", "2-way", "twoway", "2-way randnum", "2-way randnum exchange":
            return .twoWayRandnum
        case "dhcast128", "dhx":
            return .dhcast128
        case "dhx2":
            return .dhx2
        default:
            return nil
        }
    }
}
