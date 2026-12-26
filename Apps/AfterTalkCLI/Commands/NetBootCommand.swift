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
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct NetBootCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "netboot",
        abstract: "Classic Mac NetBoot server (BOOTP/BSDP + TFTP backed by AFPServer)",
        subcommands: [Serve.self, List.self]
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
        var bindHost: String = "0.0.0.0"

        @Option(name: .long, help: "UDP port for TFTP server (default: 69)")
        var tftpPort: UInt16 = TFTPConstants.defaultPort

        @Option(name: .long, help: "UDP port for BSDP/BOOTP responder (default: 67)")
        var bsdpPort: UInt16 = BOOTPConstants.serverPort

        @Flag(inversion: .prefixedNo, help: "Start integrated AFPServer over TCP/DSI for NetBootImages & NetBootClients (default: enabled)")
        var afp: Bool = true

        @Option(name: .long, help: "TCP/DSI port for integrated AFPServer (default: 548)")
        var afpPort: UInt16 = 548

        @Option(name: .long, help: "Server name advertised in BOOTP sname and AFP (default: 'AfterTalk NetBoot')")
        var name: String = "AfterTalk NetBoot"

        @Option(name: .long, help: "AFP username for NetBoot volumes (default: 'netboot'; required by Classic Mac OS 9 .LANDisk Cleartxt Passwrd)")
        var afpUser: String = BOOTPConstants.defaultNetBootAFPUsername

        @Option(name: .long, help: "AFP password paired with --afp-user (max 8 chars for Classic Mac OS 9; default: 'netboot')")
        var afpPassword: String = BOOTPConstants.defaultNetBootAFPPassword

        @Flag(name: .long, help: "Enable filtered Classic NetBoot 1.0 BOOTP (macnc) for 1999 B&W G3 / early iMac G3 (disabled by default; requires --netboot1-range and/or --reservation)")
        var enableNetboot1: Bool = false

        @Option(name: .long, help: "Non-overlapping IPv4 pool for NetBoot 1.0 BOOTP, e.g. 192.168.1.240-192.168.1.249")
        var netboot1Range: String?

        @Option(name: .long, parsing: .upToNextOption, help: "Static NetBoot 1.0 MAC=IP reservation (repeatable), e.g. 00:0a:95:11:22:33=192.168.1.241")
        var reservation: [String] = []

        @Option(name: .long, help: "Subnet mask for NetBoot 1.0 BOOTP clients (default: 255.255.255.0)")
        var netboot1Mask: String = "255.255.255.0"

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

            if let serverIP, NetBootIPv4(string: serverIP) == nil {
                throw ValidationError("Invalid --server-ip IPv4 address: \(serverIP)")
            }
            if NetBootIPv4(string: netboot1Mask) == nil {
                throw ValidationError("Invalid --netboot1-mask IPv4 address: \(netboot1Mask)")
            }
            if let netboot1Router, NetBootIPv4(string: netboot1Router) == nil {
                throw ValidationError("Invalid --netboot1-router IPv4 address: \(netboot1Router)")
            }
            if let netboot1Dns, NetBootIPv4(string: netboot1Dns) == nil {
                throw ValidationError("Invalid --netboot1-dns IPv4 address: \(netboot1Dns)")
            }
            if let netboot1Range, NetBoot1IPRange(rangeString: netboot1Range) == nil {
                throw ValidationError("Invalid --netboot1-range (expected startIP-endIP, e.g. 192.168.1.240-192.168.1.249): \(netboot1Range)")
            }
            for item in reservation {
                guard Self.parseReservation(item) != nil else {
                    throw ValidationError("Invalid --reservation '\(item)' (expected MAC=IP, e.g. 00:0a:95:11:22:33=192.168.1.241)")
                }
            }
            if enableNetboot1 && netboot1Range == nil && reservation.isEmpty {
                throw ValidationError("--enable-netboot1 requires --netboot1-range and/or at least one --reservation <mac=ip> so addresses are strictly isolated from your LAN DHCP server.")
            }
        }

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let imagesURL = URL(fileURLWithPath: expandNetBootUserPath(imagesDir), isDirectory: true)
            let clientsURL = clientsDir.map { URL(fileURLWithPath: expandNetBootUserPath($0), isDirectory: true) }
            let resolvedServerIP = serverIP.flatMap(NetBootIPv4.init(string:))
                ?? NetBootServerCoordinator.detectDefaultServerIP()

            var parsedReservations: [NetBootMACAddress: NetBootIPv4] = [:]
            for item in reservation {
                if let (mac, ip) = Self.parseReservation(item) {
                    parsedReservations[mac] = ip
                }
            }

            let nb1Config = NetBoot1Config(
                isEnabled: enableNetboot1,
                ipRange: netboot1Range.flatMap(NetBoot1IPRange.init(rangeString:)),
                reservations: parsedReservations,
                subnetMask: NetBootIPv4(string: netboot1Mask) ?? NetBootIPv4(255, 255, 255, 0),
                router: netboot1Router.flatMap(NetBootIPv4.init(string:)),
                dnsServer: netboot1Dns.flatMap(NetBootIPv4.init(string:))
            )

            let config = NetBootServerConfiguration(
                imagesDirectory: imagesURL,
                clientsDirectory: clientsURL,
                serverIP: resolvedServerIP,
                bindHost: bindHost,
                tftpPort: tftpPort,
                bsdpPort: bsdpPort,
                startAFPServer: afp,
                afpPort: afpPort,
                serverName: name,
                afpUsername: afpUser,
                afpPassword: afpPassword,
                netBoot1: nb1Config
            )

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

            await waitForNetBootShutdownSignal()
            print("\nShutting down NetBoot Server...")
            fflush(nil)
            await coordinator.stop()
        }

        private static func parseReservation(_ spec: String) -> (NetBootMACAddress, NetBootIPv4)? {
            let parts = spec.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let mac = NetBootMACAddress(string: String(parts[0])),
                  let ip = NetBootIPv4(string: String(parts[1])) else {
                return nil
            }
            return (mac, ip)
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
    private var sources: [DispatchSourceSignal]

    init(_ continuation: CheckedContinuation<Void, Never>, sources: [DispatchSourceSignal]) {
        self.continuation = continuation
        self.sources = sources
    }

    func resume() {
        let cont: CheckedContinuation<Void, Never>?
        let srcs: [DispatchSourceSignal]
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
