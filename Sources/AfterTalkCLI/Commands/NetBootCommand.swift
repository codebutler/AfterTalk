// NetBootCommand.swift
// AfterTalkCLI
//
// Classic Mac NetBoot Server CLI (`aft netboot serve` & `aft netboot list`):
// - Read-only TFTP server (RFC 1350 + RFC 2347/2348/2349, default UDP 69) for `Mac OS ROM`
// - Safe ProxyDHCP BSDP responder (`AAPLBSDPC`, default UDP 67, `yiaddr == 0.0.0.0`)
// - Optional strictly-filtered Classic NetBoot 1.0 BOOTP responder (`macnc`, disabled by default)
// - Integrated AFP-over-TCP (DSI, default port 548) serving read-only shared `.img` &
//   per-client writable shadow `.img` files via AfterTalk's `AFPServer`.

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
        abstract: "Classic Mac NetBoot server (BOOTP/BSDP + TFTP backed by AFPServer)",
        subcommands: [Serve.self, List.self, Shadows.self]
    )

    @OptionGroup var root: AFTCommand

    // MARK: - aft netboot list

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "Scan a NetBoot images directory and list discovered .nbi / Classic Mac boot sets"
        )

        @OptionGroup var parent: NetBootCommand

        @Option(name: .long, help: "Directory containing .nbi bundles or Mac OS ROM + .img sets")
        var imagesDir: String

        func run() async throws {
            parent.root.globalOptions.configureLogging()
            let url = URL(fileURLWithPath: expandNetBootUserPath(imagesDir), isDirectory: true)
            let manager = NetBootImageManager(imagesDirectory: url)
            let images = await manager.discoverImages()

            if images.isEmpty {
                print("No NetBoot images found in \(url.path).")
                print("Place a .nbi bundle (with NBImageInfo.plist, Mac OS ROM, and system .img) or a folder with 'Mac OS ROM' + '*.img'.")
                return
            }

            print("Discovered \(images.count) NetBoot image(s) in \(url.path):")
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
            abstract: "Start Classic Mac NetBoot server (TFTP + BSDP ProxyDHCP + optional NetBoot 1.0 + AFPServer)"
        )

        @OptionGroup var parent: NetBootCommand

        @Option(name: .long, help: "Directory containing .nbi bundles or Mac OS ROM + system .img sets")
        var imagesDir: String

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

        @Flag(inversion: .prefixedNo, help: "Start integrated AFPServer over TCP/DSI for NetBootImages & NetBootClients (default: enabled)")
        var afp: Bool = NetBootServerConfiguration.Defaults.startAFPServer

        @Option(name: .long, help: "TCP/DSI port for integrated AFPServer (default: 548)")
        var afpPort: UInt16 = NetBootServerConfiguration.Defaults.afpPort

        @Option(name: .long, help: "Server name advertised in BOOTP sname and AFP (default: 'AfterTalk NetBoot')")
        var name: String = NetBootServerConfiguration.Defaults.serverName

        @Option(name: .long, help: "AFP username for NetBoot volumes (default: 'netboot'; required by Classic Mac OS 9 .LANDisk Cleartxt Passwrd)")
        var afpUser: String = NetBootServerConfiguration.Defaults.afpUsername

        @Option(name: .long, help: "AFP password paired with --afp-user (max 8 chars for Classic Mac OS 9; default: 'netboot')")
        var afpPassword: String = NetBootServerConfiguration.Defaults.afpPassword

        @Flag(name: .long, help: "Enable filtered Classic NetBoot 1.0 BOOTP (macnc) for 1999 B&W G3 / early iMac G3 (disabled by default; requires --netboot1-range and/or --reservation)")
        var enableNetboot1: Bool = false

        @Option(name: .long, help: "Non-overlapping IPv4 pool for NetBoot 1.0 BOOTP, e.g. 192.168.1.240-192.168.1.249")
        var netboot1Range: String?

        @Option(name: .long, parsing: .upToNextOption, help: "Static NetBoot 1.0 MAC=IP reservation (repeatable), e.g. 00:0a:95:11:22:33=192.168.1.241")
        var reservation: [String] = []

        @Option(name: .long, help: "Subnet mask for NetBoot 1.0 BOOTP clients (default: 255.255.255.0)")
        var netboot1Mask: String = NetBootServerConfiguration.Defaults.netBoot1SubnetMask.description

        @Option(name: .long, help: "Optional default gateway IPv4 for NetBoot 1.0 BOOTP clients")
        var netboot1Router: String?

        @Option(name: .long, help: "Optional DNS server IPv4 for NetBoot 1.0 BOOTP clients")
        var netboot1Dns: String?

        func validate() throws {
            let expandedImages = expandNetBootUserPath(imagesDir)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expandedImages, isDirectory: &isDir), isDir.boolValue else {
                throw ValidationError("--images-dir does not exist or is not a directory: \(expandedImages)")
            }
            if enableNetboot1 && netboot1Range == nil && reservation.isEmpty {
                throw ValidationError("--enable-netboot1 requires --netboot1-range and/or at least one --reservation <mac=ip> so addresses are strictly isolated from your LAN DHCP server.")
            }
            do {
                _ = try buildConfiguration()
            } catch {
                throw ValidationError(error.localizedDescription)
            }
        }

        private func buildConfiguration() throws -> NetBootServerConfiguration {
            try NetBootServerConfiguration.build(
                imagesDirectoryPath: imagesDir,
                clientsDirectoryPath: clientsDir,
                serverIP: serverIP,
                bindHost: bindHost,
                tftpPort: tftpPort,
                bsdpPort: bsdpPort,
                startAFPServer: afp,
                afpPort: afpPort,
                serverName: name,
                afpUsername: afpUser,
                afpPassword: afpPassword,
                enableNetBoot1: enableNetboot1,
                netBoot1IPRange: netboot1Range,
                netBoot1Reservations: reservation,
                netBoot1SubnetMask: netboot1Mask,
                netBoot1Router: netboot1Router,
                netBoot1DNS: netboot1Dns
            )
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let config: NetBootServerConfiguration
            do {
                config = try buildConfiguration()
            } catch {
                throw ValidationError(error.localizedDescription)
            }
            let imagesURL = config.imagesDirectory

            let coordinator = NetBootServerCoordinator(
                configuration: config,
                onTFTPEvent: { event in
                    switch event {
                    case .transferCompleted(let rec):
                        print("[tftp] \(rec.clientAddress) \(rec.filename) -> \(rec.bytesSent)B (blksize \(rec.blockSize))")
                        fflush(nil)
                    case .requestRejected(let client, let file, let code, let reason):
                        print("[tftp] Rejected \(client) '\(file)' (err \(code.rawValue)): \(reason)")
                        fflush(nil)
                    case .started, .stopped:
                        break
                    }
                },
                onBSDPEvent: { event in
                    switch event {
                    case .replied(let rec):
                        print("[bsdp] \(rec.kindLabel) \(rec.clientMAC) (\(rec.clientIP)) [\(rec.hardwareLabel)] — \(rec.detail)")
                        fflush(nil)
                    case .ignoredNonApplePacket, .started, .stopped:
                        break
                    }
                }
            )

            let snap = try await coordinator.start()
            print("Classic Mac NetBoot Server started")
            print("  Server IP:   \(snap.serverIP)")
            print("  BSDP/BOOTP:  udp://\(bindHost):\(snap.bsdp?.boundPort ?? bsdpPort) (ProxyDHCP yiaddr=0.0.0.0\(enableNetboot1 ? " + filtered NetBoot 1.0 BOOTP" : ""))")
            print("  TFTP (RO):   udp://\(bindHost):\(snap.tftp?.boundPort ?? tftpPort) -> \(imagesURL.path)")
            if snap.afpRunning {
                print("  AFP (DSI):   tcp://\(bindHost):\(snap.afpPort ?? afpPort) (NetBootImages RO, NetBootClients RW)")
            }
            print("  Images:      \(snap.images.count) discovered")
            for img in snap.images {
                let defTag = img.isDefault ? " [default]" : ""
                print("    • \(img.name)\(defTag) — booter: \(img.booterRelativePath)")
            }
            if snap.images.isEmpty {
                print("  Note: No .nbi or Mac OS ROM + .img sets found yet in \(imagesURL.path).")
            }
            print("Hold 'N' at startup on a New World PowerPC Mac to NetBoot. Press Ctrl+C to stop.")
            fflush(nil)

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
