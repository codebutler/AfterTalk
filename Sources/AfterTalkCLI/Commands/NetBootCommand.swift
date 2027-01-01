// NetBootCommand.swift
// AfterTalkCLI
//
// Classic Mac & Apple II NetBoot Server CLI (`aft netboot serve`, `aft netboot list`, `aft netboot shadows`):
// - PowerPC New World Macs: Read-only TFTP (`Mac OS ROM`), safe ProxyDHCP BSDP (`AAPLBSDPC`),
//   optional filtered NetBoot 1.0 BOOTP (`macnc`), and integrated AFP-over-TCP (DSI 548)
// - Apple IIgs & Apple IIe: `a2boot` AppleTalk NBP/ATP Stage 0–2 boot-block responder
//   (`Apple //gs`, `Apple //e Boot`, `ProDOS16 Image`) paired with AppleTalk AFP 1.1/2.0 + ProDOS metadata.

import ArgumentParser
import Dispatch
import Foundation
import NetBootServer
import Utilities
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct NetBootCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "netboot",
        abstract: "Vintage Mac (BOOTP/BSDP + TFTP) and Apple IIgs/IIe (a2boot ATP + AFP) NetBoot server",
        subcommands: [Serve.self, List.self, Shadows.self]
    )

    @OptionGroup var root: AFTCommand

    // MARK: - aft netboot list

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "Scan a NetBoot directory for PowerPC .nbi bundles and Apple IIgs/IIe a2boot files"
        )

        @OptionGroup var parent: NetBootCommand

        @Option(name: .long, help: "Directory containing .nbi bundles, Mac OS ROM + .img sets, and/or Apple II a2boot files")
        var imagesDir: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let url = URL(fileURLWithPath: expandNetBootUserPath(imagesDir), isDirectory: true)
            let manager = NetBootImageManager(imagesDirectory: url)
            let images = await manager.discoverImages()
            let a2Store = A2BootBlockStore.load(fromDirectory: url)

            if images.isEmpty && a2Store.metadata.isEmpty {
                print("No PowerPC NetBoot images or Apple II a2boot files found in \(url.path).")
                print("Place a .nbi bundle (Mac OS ROM + system .img) or Apple II boot files ('ProDOS16 Boot Blocks', 'Apple //e Boot Blocks', 'ProDOS16 Image').")
                return
            }

            if !images.isEmpty {
                print("Discovered \(images.count) PowerPC NetBoot image(s) in \(url.path):")
                for img in images {
                    let defTag = img.isDefault ? " [default]" : ""
                    let enTag = img.isEnabled ? "" : " [disabled]"
                    print("  • \(img.name)\(defTag)\(enTag)")
                    print("      ID:     \(img.id) (0x\(String(img.id.rawValue, radix: 16, uppercase: true)))  Arch: \(img.architecture)")
                    print("      Booter: \(img.booterRelativePath) (\(img.booterSizeBytes) bytes)")
                    print("      System: \(img.systemImageRelativePath) (\(img.systemImageSizeBytes) bytes)")
                    if let tmpl = img.shadowTemplateRelativePath {
                        print("      Shadow: template \(tmpl)")
                    }
                }
            }

            if !a2Store.metadata.isEmpty {
                print("Discovered \(a2Store.metadata.count) Apple II a2boot file(s) in \(url.path):")
                for file in a2Store.metadata {
                    print("  • \(file.kind.displayName) [NBP: \(file.nbpType)]")
                    print("      File:   \(file.relativePath) (\(file.sizeBytes) bytes, \(file.blockCount) blocks)")
                }
            }
        }
    }

    // MARK: - aft netboot shadows

    struct Shadows: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "shadows",
            abstract: "Inspect per-client writable NetBoot shadow images and sizes"
        )

        @OptionGroup var parent: NetBootCommand

        @Option(name: .long, help: "Directory containing per-client writable NetBoot shadow images (e.g. NetBootClients)")
        var clientsDir: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let expanded = expandNetBootUserPath(clientsDir)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
                throw ValidationError("--clients-dir does not exist or is not a directory: \(expanded)")
            }
            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            let shadows = NetBootClientShadowInfo.scan(clientsDirectory: url)
            if shadows.isEmpty {
                print("No NetBoot client shadow images found in \(url.path).")
                return
            }

            let totalBytes = shadows.reduce(UInt64(0)) { $0 &+ $1.sizeBytes }
            print("NetBoot client shadow images in \(url.path) (\(shadows.count) file\(shadows.count == 1 ? "" : "s"), \(SizeFormatter.formatLong(Int64(clamping: totalBytes)))):")
            for shadow in shadows {
                let sizeStr = SizeFormatter.formatLong(Int64(clamping: shadow.sizeBytes))
                let modStr = shadow.modifiedAt.map { Utilities.DateFormatter.formatCompact($0) } ?? "—"
                print("  • \(shadow.relativePath)  \(sizeStr) (\(shadow.sizeBytes) B)  modified \(modStr)")
            }
        }
    }

    // MARK: - aft netboot serve

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "serve",
            abstract: "Start vintage Mac (TFTP + BSDP + AFP-TCP) and/or Apple IIgs/IIe (a2boot ATP + AFP 1.1/2.0) NetBoot server"
        )

        @OptionGroup var parent: NetBootCommand

        @Option(name: .long, help: "Directory containing .nbi bundles or Mac OS ROM + system .img sets (required unless --apple2 is used standalone)")
        var imagesDir: String?

        @Option(name: .long, help: "Directory for per-client writable shadow .img files (default: <images-dir>/NetBootClients)")
        var clientsDir: String?

        @Option(name: .long, help: "Server IPv4 advertised to booting Macs (default: auto-detect local LAN IP)")
        var serverIP: String?

        @Option(name: .long, help: "Local bind host for TFTP, BSDP, and AFP (default: 0.0.0.0)")
        var bindHost: String = NetBootServerConfiguration.Defaults.bindHost

        @Option(name: .long, help: "UDP port for TFTP server (default: 69)")
        var tftpPort: UInt16 = NetBootServerConfiguration.Defaults.tftpPort

        @Option(name: .long, help: "UDP port for BSDP/BOOTP responder (default: 67)")
        var bsdpPort: UInt16 = NetBootServerConfiguration.Defaults.bsdpPort

        @Flag(inversion: .prefixedNo, help: "Start integrated AFPServer over TCP/DSI for NetBootImages and one NetBootClients-<mac> volume per Mac, each with its own random login (default: enabled)")
        var afp: Bool = NetBootServerConfiguration.Defaults.startAFPServer

        @Option(name: .long, help: "TCP/DSI port for integrated AFPServer (default: 548)")
        var afpPort: UInt16 = NetBootServerConfiguration.Defaults.afpPort

        @Option(name: .long, help: "Server name advertised in BOOTP sname, NBP, and AFP (default: '<computer name> NetBoot')")
        var name: String = NetBootServerConfiguration.Defaults.serverName

        @Option(name: .long, parsing: .upToNextOption, help: "MAC address of a PowerPC Mac that may start up (repeatable; default: any). Each Mac always gets its own random AFP login and shadow volume.")
        var allowMac: [String] = []

        @Option(name: .long, help: "AFP user name sent to PowerPC Macs when the shadow images are on another AFP server (--no-afp; the integrated server gives each Mac its own random login), and shared Apple II fallback when --a2-afp-user is omitted; default: 'netboot'")
        var afpUser: String?

        @Flag(name: .long, help: "Read the AFP password paired with --afp-user from stdin, or set AFTERTALK_PASSWORD (max 8 chars for Classic Mac OS 9; default: 'netboot')")
        var afpPasswordStdin: Bool = false

        /// Read a password line from stdin when a `*-password-stdin` flag is set.
        private func readStdinPasswordIfRequested() async throws -> String? {
            guard afpPasswordStdin || a2AfpPasswordStdin else { return nil }
            let flagName = a2AfpPasswordStdin ? "--a2-afp-password-stdin" : "--afp-password-stdin"
            guard let line = await TerminalHelpers.readPasswordFromStdinAsync(), !line.isEmpty else {
                throw ValidationError("\(flagName) specified, but no password was received on stdin.")
            }
            return line
        }

        @Flag(name: .long, help: "Enable filtered Classic NetBoot 1.0 BOOTP (macnc) for 1999 B&W G3 / early iMac G3 (disabled by default; requires --netboot1-range and/or --reservation)")
        var enableNetboot1: Bool = false

        @Option(name: .long, help: "Non-overlapping IPv4 pool for NetBoot 1.0 BOOTP, e.g. 172.29.84.200-172.29.84.219")
        var netboot1Range: String?

        @Option(name: .long, parsing: .upToNextOption, help: "Static NetBoot 1.0 MAC=IP reservation (repeatable), e.g. 00:05:02:8a:14:c2=172.29.84.201")
        var reservation: [String] = []

        @Option(name: .long, help: "Subnet mask for NetBoot 1.0 BOOTP clients (default: 255.255.255.0)")
        var netboot1Mask: String = NetBootServerConfiguration.Defaults.netBoot1SubnetMask.description

        @Option(name: .long, help: "Optional default gateway IPv4 for NetBoot 1.0 BOOTP clients")
        var netboot1Router: String?

        @Option(name: .long, help: "Optional DNS server IPv4 for NetBoot 1.0 BOOTP clients")
        var netboot1Dns: String?

        // MARK: Apple IIgs / Apple IIe (a2boot) Options

        @Flag(name: .long, help: "Enable Apple IIgs & Apple IIe diskless NetBoot (a2boot NBP/ATP Stage 0–2 responder + AFP 1.1/2.0 over AppleTalk)")
        var apple2: Bool = false

        @Option(name: .long, help: "Directory containing Apple II boot files ('ProDOS16 Boot Blocks', 'Apple //e Boot Blocks', 'ProDOS16 Image')")
        var bootDir: String?

        @Option(name: .long, help: "Serve Apple IIs only on this network: en0, vmenet0, ltoudp, tashtalk:/dev/cu.usbserial-... (default: all networks of this computer)")
        var interface: String?

        @Option(name: .long, help: "AppleTalk NBP zone for Apple II a2boot (default: '*')")
        var zone: String = "*"

        @Option(name: .long, help: "Explicit DDP socket number for a2boot ATP responder (default: 3)")
        var a2Socket: UInt8?

        @Option(name: .long, help: "Explicit file path override for 'ProDOS16 Boot Blocks' (Apple IIgs Stage 0/1)")
        var prodos16BootBlocks: String?

        @Option(name: .long, help: "Explicit file path override for 'Apple //e Boot Blocks' (Apple IIe Workstation Card)")
        var apple2eBootBlocks: String?

        @Option(name: .long, help: "Explicit file path override for 'ProDOS16 Image' (Apple IIgs Stage 2 'Fizzy')")
        var prodos16Image: String?

        @Flag(inversion: .prefixedNo, help: "Pair integrated AppleTalk AFP 1.1/2.0 server with ProDOS metadata & HasConfigInfo for --apple2 (default: enabled)")
        var a2Afp: Bool = true

        @Option(name: .long, help: "ProDOS / GS/OS root folder exported via AppleTalk AFP 1.1/2.0 (default: <boot-dir>/A2FILES or <boot-dir>)")
        var a2VolumeDir: String?

        @Option(name: .long, help: "AppleTalk AFP volume name for Apple II startup files (default: A2BOOT; ProDOS 8 needs a letter followed by up to 14 letters, digits or periods)")
        var a2VolumeName: String = A2BootConstants.defaultAFPVolumeName

        @Flag(inversion: .prefixedNo, help: "Let guests start from the Apple II volume, read-only (default: enabled)")
        var a2Guest: Bool = true

        @Option(name: .long, help: "Custom AFP user name for Apple II NetBoot startup volume (required with --no-a2-guest unless --afp-user is customized; password via --a2-afp-password-stdin or AFTERTALK_APPLE2_PASSWORD)")
        var a2AfpUser: String?

        @Flag(name: .long, help: "Read the Apple II AFP password paired with --a2-afp-user (or --afp-user) from stdin, or set AFTERTALK_APPLE2_PASSWORD (max 8 chars; never sent to PowerPC NetBoot)")
        var a2AfpPasswordStdin: Bool = false

        private var wantsPowerPC: Bool {
            // Standalone `--apple2` without `--images-dir` runs Apple II a2boot only (no UDP 67/69 bind).
            !apple2 || imagesDir != nil
        }

        func validate() throws {
            if afpPasswordStdin && a2AfpPasswordStdin {
                throw ValidationError("Specify either --afp-password-stdin or --a2-afp-password-stdin, not both (use AFTERTALK_PASSWORD and AFTERTALK_APPLE2_PASSWORD to supply both passwords simultaneously).")
            }
            if a2AfpPasswordStdin && !apple2 {
                throw ValidationError("--a2-afp-password-stdin requires --apple2.")
            }
            if wantsPowerPC {
                guard let imagesDir, !imagesDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ValidationError("--images-dir is required for PowerPC NetBoot (or pass --apple2 --boot-dir <path> for standalone Apple IIgs/IIe NetBoot).")
                }
                let expandedImages = expandNetBootUserPath(imagesDir)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: expandedImages, isDirectory: &isDir), isDir.boolValue else {
                    throw ValidationError("--images-dir does not exist or is not a directory: \(expandedImages)")
                }
                if enableNetboot1 && netboot1Range == nil && reservation.isEmpty {
                    throw ValidationError("--enable-netboot1 requires --netboot1-range and/or at least one --reservation <mac=ip> so addresses are strictly isolated from your LAN DHCP server.")
                }
            }
            if apple2 {
                let effectiveBootDir = bootDir ?? imagesDir
                if let effectiveBootDir {
                    let expandedBoot = expandNetBootUserPath(effectiveBootDir)
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: expandedBoot, isDirectory: &isDir), isDir.boolValue else {
                        throw ValidationError("--boot-dir does not exist or is not a directory: \(expandedBoot)")
                    }
                } else if prodos16BootBlocks == nil && apple2eBootBlocks == nil && prodos16Image == nil {
                    throw ValidationError("--apple2 requires --boot-dir <path> (or --images-dir, or explicit boot block file paths).")
                }
            }
            do {
                _ = try buildConfiguration()
            } catch {
                throw ValidationError(error.localizedDescription)
            }
        }

        private func buildConfiguration(
            credentials: NetBootServerConfiguration.ResolvedCLICredentials? = nil
        ) throws -> NetBootServerConfiguration {
            let effectiveImages = imagesDir ?? bootDir ?? FileManager.default.currentDirectoryPath
            let creds = credentials ?? NetBootServerConfiguration.resolveCLICredentials(
                wantsPowerPC: wantsPowerPC,
                enableApple2: apple2,
                afpUser: afpUser,
                afpPasswordStdin: false,
                a2AfpUser: a2AfpUser,
                a2AfpPasswordStdin: false,
                stdinPassword: nil,
                environment: [:]
            )
            return try NetBootServerConfiguration.build(
                enablePowerPCNetBoot: wantsPowerPC,
                imagesDirectoryPath: effectiveImages,
                clientsDirectoryPath: clientsDir,
                serverIP: serverIP,
                bindHost: bindHost,
                tftpPort: tftpPort,
                bsdpPort: bsdpPort,
                startAFPServer: afp,
                afpPort: afpPort,
                serverName: name,
                afpUsername: creds.ppcUsername,
                afpPassword: creds.ppcPassword,
                allowedClientMACs: allowMac,
                enableNetBoot1: enableNetboot1,
                netBoot1IPRange: netboot1Range,
                netBoot1Reservations: reservation,
                netBoot1SubnetMask: netboot1Mask,
                netBoot1Router: netboot1Router,
                netBoot1DNS: netboot1Dns,
                enableApple2: apple2,
                apple2BootDirectoryPath: bootDir ?? imagesDir,
                apple2ServerName: name,
                apple2Zone: zone,
                apple2Socket: a2Socket,
                apple2ProDOS16BootBlocksPath: prodos16BootBlocks,
                apple2IIeBootBlocksPath: apple2eBootBlocks,
                apple2ProDOS16ImagePath: prodos16Image,
                apple2EnableAFP: a2Afp,
                apple2AFPVolumeDirectoryPath: a2VolumeDir,
                apple2AFPVolumeName: a2VolumeName,
                apple2AFPAllowGuest: a2Guest,
                apple2AFPUsername: creds.apple2Username,
                apple2AFPPassword: creds.apple2Password
            )
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let config: NetBootServerConfiguration
            do {
                let stdinPassword = try await readStdinPasswordIfRequested()
                let creds = NetBootServerConfiguration.resolveCLICredentials(
                    wantsPowerPC: wantsPowerPC,
                    enableApple2: apple2,
                    afpUser: afpUser,
                    afpPasswordStdin: afpPasswordStdin,
                    a2AfpUser: a2AfpUser,
                    a2AfpPasswordStdin: a2AfpPasswordStdin,
                    stdinPassword: stdinPassword,
                    environment: ProcessInfo.processInfo.environment
                )
                config = try buildConfiguration(credentials: creds)
                try config.validateApple2AFPCredentials()
            } catch {
                throw ValidationError(error.localizedDescription)
            }
            let imagesURL = config.imagesDirectory

            let coordinator = NetBootServerCoordinator(
                configuration: config,
                networks: try parent.root.globalOptions.networks(interface: interface),
                onTFTPEvent: { event in
                    switch event {
                    case .transferCompleted(let rec):
                        printLine("[tftp] \(rec.clientAddress) \(rec.filename) -> \(rec.bytesSent)B (blksize \(rec.blockSize))")
                        fflush(nil)
                    case .requestRejected(let client, let file, let code, let reason):
                        printLine("[tftp] Rejected \(client) '\(file)' (err \(code.rawValue)): \(reason)")
                        fflush(nil)
                    case .started, .stopped:
                        break
                    }
                },
                onBSDPEvent: { event in
                    switch event {
                    case .replied(let rec):
                        printLine("[bsdp] \(rec.kindLabel) \(rec.clientMAC) (\(rec.clientIP)) [\(rec.hardwareLabel)] — \(rec.detail)")
                        fflush(nil)
                    case .ignoredNonApplePacket, .started, .stopped:
                        break
                    }
                },
                onA2BootEvent: { event in
                    switch event {
                    case .stageActivity(let rec):
                        printLine("[a2boot] \(rec.clientAddress) [\(rec.stageLabel)] — \(rec.detail)")
                        fflush(nil)
                    case .invalidRequest(let rawKind, let client):
                        printLine("[a2boot] Rejected unknown boot type 0x\(String(rawKind, radix: 16, uppercase: true)) from \(client)")
                        fflush(nil)
                    case .started, .stopped:
                        break
                    }
                }
            )

            let snap = try await coordinator.start()
            print("AfterTalk NetBoot Server started")
            if config.enablePowerPCNetBoot {
                print("  [PowerPC NetBoot]")
                print("    Server IP:   \(snap.serverIP)")
                print("    BSDP/BOOTP:  udp://\(bindHost):\(snap.bsdp?.boundPort ?? bsdpPort) (ProxyDHCP yiaddr=0.0.0.0\(enableNetboot1 ? " + filtered NetBoot 1.0 BOOTP" : ""))")
                print("    TFTP (RO):   udp://\(bindHost):\(snap.tftp?.boundPort ?? tftpPort) -> \(imagesURL.path)")
                if snap.afpRunning {
                    print("    AFP (DSI):   tcp://\(bindHost):\(snap.afpPort ?? afpPort) (NetBootImages RO, one NetBootClients-<mac> RW per Mac)")
                }
                print("    Images:      \(snap.images.count) discovered")
                for img in snap.images {
                    let defTag = img.isDefault ? " [default]" : ""
                    print("      • \(img.name)\(defTag) — booter: \(img.booterRelativePath)")
                }
                if snap.images.isEmpty {
                    print("    Note: No .nbi or Mac OS ROM + .img sets found yet in \(imagesURL.path).")
                }
            }
            if let a2 = snap.apple2 {
                print("  [Apple IIgs / IIe NetBoot (a2boot)]")
                print("    Zone:        \(a2.zone)")
                let nbpList = a2.registeredNBPTypes.isEmpty
                    ? "none (add boot block files)"
                    : a2.registeredNBPTypes.map { "\(a2.serverName):\($0)@\(a2.zone)" }.joined(separator: ", ")
                print("    NBP Names:   \(nbpList)")
                for file in a2.bootFiles {
                    print("      • \(file.kind.displayName): \(file.relativePath) (\(file.sizeBytes) B, \(file.blockCount) blocks)")
                }
                if a2.afpRunning {
                    print("    AFP (AT):    \(a2.serverName):AFPServer@\(a2.zone) — volume '\(config.apple2.afpVolumeName)' (AFP 1.1/2.0, ProDOS Info, HasConfigInfo)")
                }
            }
            if config.enablePowerPCNetBoot && snap.apple2 != nil {
                print("Hold 'N' on a New World PowerPC Mac or boot AppleTalk on an Apple IIgs/IIe. Press Ctrl+C to stop.")
            } else if snap.apple2 != nil {
                print("Set Startup Slot to AppleTalk on an Apple IIgs or Apple IIe Workstation Card to NetBoot. Press Ctrl+C to stop.")
            } else {
                print("Hold 'N' at startup on a New World PowerPC Mac to NetBoot. Press Ctrl+C to stop.")
            }
            fflush(nil)

            let watching = Task {
                guard config.apple2.isEnabled else { return }
                await ServedNetworks.follow { await coordinator.snapshot().apple2?.networks ?? [] }
            }
            defer { watching.cancel() }
            await CLIServerTelemetry.withHeartbeat {
                await waitForNetBootShutdownSignal()
            }
            print("\nShutting down NetBoot Server...")
            fflush(nil)
            await coordinator.stop()
        }

        private func waitForNetBootShutdownSignal() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
                let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                signal(SIGINT, SIG_IGN)
                signal(SIGTERM, SIG_IGN)
                let box = NetBootSignalOnceBox(cont, sources: [sigInt, sigTerm])
                sigInt.setEventHandler { box.resume() }
                sigTerm.setEventHandler { box.resume() }
                sigInt.resume()
                sigTerm.resume()
            }
        }
    }
}

private func expandNetBootUserPath(_ path: String) -> String {
    if path == "~" {
        return FileManager.default.homeDirectoryForCurrentUser.path
    }
    if path.hasPrefix("~/") {
        let suffix = String(path.dropFirst(2))
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(suffix).path
    }
    return path
}

private final class NetBootSignalOnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var sources: [any DispatchSourceSignal]

    init(_ continuation: CheckedContinuation<Void, Never>, sources: [any DispatchSourceSignal]) {
        self.continuation = continuation
        self.sources = sources
    }

    func resume() {
        let cont: CheckedContinuation<Void, Never>?
        let srcs: [any DispatchSourceSignal]
        lock.lock()
        cont = continuation
        continuation = nil
        srcs = sources
        sources = []
        lock.unlock()
        for src in srcs { src.cancel() }
        cont?.resume()
    }
}
