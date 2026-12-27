// NetBootSharingService.swift
// AfterTalkGUI
//
// In-app Classic Mac NetBoot server service managing:
// - Read-only TFTP server (RFC 1350 + RFC 2347/2348/2349, default UDP 69) for `Mac OS ROM`
// - Safe ProxyDHCP BSDP responder (`AAPLBSDPC`, default UDP 67, `yiaddr == 0.0.0.0`)
// - Optional strictly-filtered Classic NetBoot 1.0 BOOTP responder (`macnc`, disabled by default)
// - Integrated AFP-over-TCP (DSI, default port 548) serving shared `.img` + per-client shadows.

import Foundation
import NetBootServer
import SwiftImGui

private struct PersistedNetBootConfig: Codable {
    var imagesDirectory: String
    var serverIPText: String
    var serverName: String
    var tftpPortText: String
    var bsdpPortText: String
    var afpPortText: String
    var startAFPServer: Bool
    var enableNetBoot1: Bool
    var netBoot1RangeText: String
    var netBoot1MaskText: String
    var netBoot1ReservationsText: String
    var autoStart: Bool?
}

/// Unified activity table row merging BSDP/BOOTP boot events and TFTP transfers.
struct NetBootActivityRow: Sendable, Equatable, Identifiable {
    let id: String
    let protocolLabel: String
    let clientLabel: String
    let hardwareOrIPLabel: String
    let detailLabel: String
    let timestamp: Date
}

#if !os(WASI)
@MainActor
final class NetBootSharingService {
    private static let defaultsKey = "AfterTalkGUI.NetBootConfig.v1"

    @State var imagesDirectory: String = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("NetBoot")
        .path
    @State var serverIPText: String = NetBootServerCoordinator.detectDefaultServerIP().description
    @State var serverName: String = NetBootServerConfiguration.Defaults.serverName
    @State var tftpPortText: String = "\(NetBootServerConfiguration.Defaults.tftpPort)"
    @State var bsdpPortText: String = "\(NetBootServerConfiguration.Defaults.bsdpPort)"
    @State var afpPortText: String = "\(NetBootServerConfiguration.Defaults.afpPort)"
    @State var startAFPServer: Bool = NetBootServerConfiguration.Defaults.startAFPServer
    @State var autoStart: Bool = false

    // Strictly disabled by default for LAN DHCP safety!
    @State var enableNetBoot1: Bool = false
    @State var netBoot1RangeText: String = ""
    @State var netBoot1MaskText: String = NetBootServerConfiguration.Defaults.netBoot1SubnetMask.description
    @State var netBoot1ReservationsText: String = ""

    /// Non-UI advanced options wired to `NetBootServerConfiguration.build` for MCP parity.
    var clientsDirectory: String = ""
    var bindHost: String = NetBootServerConfiguration.Defaults.bindHost
    var sharedVolumeName: String = NetBootServerConfiguration.Defaults.sharedVolumeName
    var shadowVolumeName: String = NetBootServerConfiguration.Defaults.shadowVolumeName
    var afpUsername: String = NetBootServerConfiguration.Defaults.afpUsername
    var afpPassword: String = NetBootServerConfiguration.Defaults.afpPassword
    var defaultShadowSizeBytes: UInt64 = NetBootServerConfiguration.Defaults.defaultShadowSizeBytes
    var netBoot1RouterText: String = ""
    var netBoot1DNSText: String = ""
    var netBoot1LeaseSeconds: UInt32 = NetBootServerConfiguration.Defaults.netBoot1LeaseSeconds

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "NetBoot Server is off."
    @State var errorMessage: String = ""

    @State var boundTFTPPort: UInt16? = nil
    @State var boundBSDPPort: UInt16? = nil
    @State var boundAFPPort: UInt16? = nil
    @State var afpRunning: Bool = false
    @State var afpConnectedClients: Int = 0

    @State var bsdpListCount: UInt64 = 0
    @State var bsdpSelectCount: UInt64 = 0
    @State var netBoot1Count: UInt64 = 0
    @State var tftpTransfersCompleted: UInt64 = 0
    @State var tftpBytesSent: UInt64 = 0

    @State var discoveredImages: [NetBootImageSet] = []
    @State var recentActivity: [NetBootActivityRow] = []
    @State var activityFilterIndex: Int32 = 0 // 0 = All, 1 = BSDP, 2 = TFTP, 3 = NetBoot 1.0

    private var clearedActivityBefore: Date? = nil

    private var coordinator: NetBootServerCoordinator?
    private var serviceTask: Task<Void, Never>?

    /// Currently running `NetBootServerCoordinator` actor (if active).
    var activeCoordinator: NetBootServerCoordinator? {
        coordinator
    }

    var resolvedImagesDirectoryURL: URL {
        URL(fileURLWithPath: Self.expandUserPath(imagesDirectory), isDirectory: true)
    }

    var resolvedClientsDirectoryURL: URL {
        let trimmed = clientsDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return URL(fileURLWithPath: Self.expandUserPath(trimmed), isDirectory: true)
        }
        return resolvedImagesDirectoryURL.appendingPathComponent("NetBootClients", isDirectory: true)
    }

    init() {
        loadPersistedConfig()
        rescanImages()
    }

    var parsedServerIP: NetBootIPv4? {
        NetBootIPv4(string: serverIPText)
    }

    var parsedTFTPPort: UInt16? {
        guard let v = UInt16(tftpPortText.trimmingCharacters(in: .whitespacesAndNewlines)), v > 0 else { return nil }
        return v
    }

    var parsedBSDPPort: UInt16? {
        guard let v = UInt16(bsdpPortText.trimmingCharacters(in: .whitespacesAndNewlines)), v > 0 else { return nil }
        return v
    }

    var parsedAFPPort: UInt16? {
        guard let v = UInt16(afpPortText.trimmingCharacters(in: .whitespacesAndNewlines)), v > 0 else { return nil }
        return v
    }

    var parsedNetBoot1Range: NetBoot1IPRange? {
        let trimmed = netBoot1RangeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return NetBoot1IPRange(rangeString: trimmed)
    }

    var parsedNetBoot1Reservations: (map: [NetBootMACAddress: NetBootIPv4], invalidToken: String?) {
        let trimmed = netBoot1ReservationsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([:], nil) }
        var map: [NetBootMACAddress: NetBootIPv4] = [:]
        // Accept comma-, semicolon-, or whitespace-separated MAC=IP entries without regexes.
        let rawEntries = trimmed.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline })
        for entry in rawEntries {
            let token = entry.trimmingCharacters(in: .whitespaces)
            if token.isEmpty { continue }
            let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let mac = NetBootMACAddress(string: String(parts[0])),
                  let ip = NetBootIPv4(string: String(parts[1])) else {
                return ([:], token)
            }
            map[mac] = ip
        }
        return (map, nil)
    }

    var hasPrivilegedPort: Bool {
        (parsedTFTPPort ?? 69) < 1024 || (parsedBSDPPort ?? 67) < 1024
    }

    var canStart: Bool {
        guard !isRunning, !isStarting else { return false }
        guard !imagesDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard parsedServerIP != nil, parsedTFTPPort != nil, parsedBSDPPort != nil else { return false }
        if startAFPServer && parsedAFPPort == nil { return false }
        if enableNetBoot1 {
            guard NetBootIPv4(string: netBoot1MaskText) != nil else { return false }
            let res = parsedNetBoot1Reservations
            if res.invalidToken != nil { return false }
            let hasRange = parsedNetBoot1Range != nil
            let hasRangeText = !netBoot1RangeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasRangeText && !hasRange { return false }
            if !hasRange && res.map.isEmpty { return false }
        }
        return true
    }

    func persistConfig() {
        let cfg = PersistedNetBootConfig(
            imagesDirectory: imagesDirectory,
            serverIPText: serverIPText,
            serverName: serverName,
            tftpPortText: tftpPortText,
            bsdpPortText: bsdpPortText,
            afpPortText: afpPortText,
            startAFPServer: startAFPServer,
            enableNetBoot1: enableNetBoot1,
            netBoot1RangeText: netBoot1RangeText,
            netBoot1MaskText: netBoot1MaskText,
            netBoot1ReservationsText: netBoot1ReservationsText,
            autoStart: autoStart
        )
        if let data = try? JSONEncoder().encode(cfg) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func loadPersistedConfig() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let cfg = try? JSONDecoder().decode(PersistedNetBootConfig.self, from: data) else {
            return
        }
        imagesDirectory = cfg.imagesDirectory
        if !cfg.serverIPText.isEmpty {
            serverIPText = cfg.serverIPText
        }
        serverName = cfg.serverName
        tftpPortText = cfg.tftpPortText
        bsdpPortText = cfg.bsdpPortText
        afpPortText = cfg.afpPortText
        startAFPServer = cfg.startAFPServer
        enableNetBoot1 = cfg.enableNetBoot1
        netBoot1RangeText = cfg.netBoot1RangeText
        netBoot1MaskText = cfg.netBoot1MaskText
        netBoot1ReservationsText = cfg.netBoot1ReservationsText
        autoStart = cfg.autoStart ?? false
    }

    private static func expandUserPath(_ path: String) -> String {
        if path == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        if path.hasPrefix("~/") {
            let suffix = String(path.dropFirst(2))
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(suffix).path
        }
        return path
    }

    /// Scan `imagesDirectory` for `.nbi` bundles / Classic Mac `Mac OS ROM` + `.img` sets.
    func rescanImages() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.reloadImages()
        }
    }

    /// Re-scan `imagesDirectory` (and push updated images to the live BSDP responder when running).
    func reloadImages() async -> [NetBootImageSet] {
        if let activeCoordinator {
            let images = await activeCoordinator.reloadImages()
            self.discoveredImages = images
            return images
        }
        let mgr = NetBootImageManager(imagesDirectory: resolvedImagesDirectoryURL)
        let images = await mgr.discoverImages()
        self.discoveredImages = images
        return images
    }

    func start(allowEphemeralPort: Bool = false) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        let expandedDir = Self.expandUserPath(imagesDirectory)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expandedDir, isDirectory: &isDir), isDir.boolValue else {
            errorMessage = "Images folder does not exist: \(expandedDir)"
            return
        }
        let tPort: UInt16
        if let p = parsedTFTPPort {
            tPort = p
        } else if allowEphemeralPort && tftpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
            tPort = 0
        } else {
            errorMessage = "Enter valid UDP ports (1–65535) for TFTP and BSDP."
            return
        }
        let bPort: UInt16
        if let p = parsedBSDPPort {
            bPort = p
        } else if allowEphemeralPort && bsdpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
            bPort = 0
        } else {
            errorMessage = "Enter valid UDP ports (1–65535) for TFTP and BSDP."
            return
        }
        let aPort: UInt16
        if startAFPServer {
            if let p = parsedAFPPort {
                aPort = p
            } else if allowEphemeralPort && afpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                aPort = 0
            } else {
                errorMessage = "Enter a valid TCP port (1–65535) for AFP."
                return
            }
        } else {
            aPort = NetBootServerConfiguration.Defaults.afpPort
        }

        let reservationSpecs = netBoot1ReservationsText
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let config: NetBootServerConfiguration
        do {
            config = try NetBootServerConfiguration.build(
                imagesDirectoryPath: expandedDir,
                clientsDirectoryPath: clientsDirectory.isEmpty ? nil : clientsDirectory,
                serverIP: serverIPText,
                bindHost: bindHost,
                tftpPort: tPort,
                bsdpPort: bPort,
                startAFPServer: startAFPServer,
                afpPort: aPort,
                serverName: serverName,
                sharedVolumeName: sharedVolumeName,
                shadowVolumeName: shadowVolumeName,
                afpUsername: afpUsername,
                afpPassword: afpPassword,
                defaultShadowSizeBytes: defaultShadowSizeBytes,
                enableNetBoot1: enableNetBoot1,
                netBoot1IPRange: netBoot1RangeText.isEmpty ? nil : netBoot1RangeText,
                netBoot1Reservations: reservationSpecs,
                netBoot1SubnetMask: netBoot1MaskText,
                netBoot1Router: netBoot1RouterText.isEmpty ? nil : netBoot1RouterText,
                netBoot1DNS: netBoot1DNSText.isEmpty ? nil : netBoot1DNSText,
                netBoot1LeaseSeconds: netBoot1LeaseSeconds
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        if config.netBoot1.isEnabled && config.netBoot1.ipRange == nil && config.netBoot1.reservations.isEmpty {
            errorMessage = "NetBoot 1.0 BOOTP requires a non-overlapping IP range or MAC=IP reservation."
            return
        }

        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()
        isStarting = true
        statusMessage = "Starting NetBoot Server..."

        serviceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let coord = NetBootServerCoordinator(configuration: config)
            do {
                let initial = try await coord.start()
                self.coordinator = coord
                self.isStarting = false
                self.isRunning = true
                self.applySnapshot(initial)

                while !Task.isCancelled && self.isRunning {
                    let snap = await coord.snapshot()
                    self.applySnapshot(snap)
                    try? await Task.sleep(for: .milliseconds(500))
                }

                await coord.stop()
            } catch {
                await coord.stop()
                self.errorMessage = error.localizedDescription
            }

            self.coordinator = nil
            self.isStarting = false
            self.isRunning = false
            self.boundTFTPPort = nil
            self.boundBSDPPort = nil
            self.boundAFPPort = nil
            self.afpRunning = false
            self.afpConnectedClients = 0
            self.statusMessage = self.errorMessage.isEmpty ? "NetBoot Server is off." : "NetBoot Server stopped."
        }
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        guard isRunning || isStarting || coordinator != nil else {
            statusMessage = "NetBoot Server is off."
            return
        }
        statusMessage = "Stopping NetBoot Server..."
        isRunning = false
        isStarting = false
        serviceTask?.cancel()
        serviceTask = nil

        let active = coordinator
        coordinator = nil
        if let active {
            Task {
                await active.stop()
            }
        }
        boundTFTPPort = nil
        boundBSDPPort = nil
        boundAFPPort = nil
        afpRunning = false
        afpConnectedClients = 0
    }

    private func applySnapshot(_ snap: NetBootServerSnapshot) {
        discoveredImages = snap.images
        boundTFTPPort = snap.tftp?.boundPort
        boundBSDPPort = snap.bsdp?.boundPort
        boundAFPPort = snap.afpPort
        afpRunning = snap.afpRunning
        afpConnectedClients = snap.afpConnectedClients

        bsdpListCount = snap.bsdp?.bsdpListCount ?? 0
        bsdpSelectCount = snap.bsdp?.bsdpSelectCount ?? 0
        netBoot1Count = snap.bsdp?.netBoot1Count ?? 0
        tftpTransfersCompleted = snap.tftp?.transfersCompleted ?? 0
        tftpBytesSent = snap.tftp?.totalBytesSent ?? 0

        var rows: [NetBootActivityRow] = []
        if let bsdp = snap.bsdp {
            for rec in bsdp.recentActivity {
                rows.append(NetBootActivityRow(
                    id: "bsdp-\(rec.id)",
                    protocolLabel: rec.kindLabel,
                    clientLabel: rec.clientMAC,
                    hardwareOrIPLabel: "\(rec.hardwareLabel) · \(rec.clientIP)",
                    detailLabel: rec.detail,
                    timestamp: rec.timestamp
                ))
            }
        }
        if let tftp = snap.tftp {
            for rec in tftp.recentTransfers {
                rows.append(NetBootActivityRow(
                    id: "tftp-\(rec.id)",
                    protocolLabel: "TFTP",
                    clientLabel: rec.clientAddress,
                    hardwareOrIPLabel: "blksize \(rec.blockSize)",
                    detailLabel: "\(rec.filename) — \(rec.detail)",
                    timestamp: rec.timestamp
                ))
            }
        }
        rows.sort { $0.timestamp > $1.timestamp }
        if let cutoff = clearedActivityBefore {
            rows.removeAll { $0.timestamp <= cutoff }
        }
        if rows.count > 60 {
            rows.removeLast(rows.count - 60)
        }
        recentActivity = rows

        var parts: [String] = []
        if let bp = boundBSDPPort { parts.append("BSDP :\(bp)") }
        if let tp = boundTFTPPort { parts.append("TFTP :\(tp)") }
        if afpRunning, let ap = boundAFPPort { parts.append("AFP :\(ap)") }
        statusMessage = parts.isEmpty ? "NetBoot Server is on." : parts.joined(separator: " · ")
    }

    /// Clear currently displayed activity rows in the NetBoot Activity monitor window.
    func clearActivityLog() {
        clearedActivityBefore = Date()
        recentActivity = []
    }

    /// Seed deterministic demo state for Platinum screenshot QA.
    func seedDemo(withNetBoot1: Bool = false) {
        let now = Date()
        imagesDirectory = "/Users/eric/NetBoot"
        serverIPText = "192.168.1.42"
        serverName = "AfterTalk NetBoot"
        tftpPortText = "69"
        bsdpPortText = "67"
        afpPortText = "548"
        startAFPServer = true
        enableNetBoot1 = withNetBoot1
        netBoot1RangeText = withNetBoot1 ? "192.168.1.240-192.168.1.249" : ""
        netBoot1MaskText = "255.255.255.0"
        netBoot1ReservationsText = withNetBoot1 ? "00:05:02:8a:14:c2=192.168.1.241" : ""

        isStarting = false
        isRunning = true
        boundTFTPPort = 69
        boundBSDPPort = 67
        boundAFPPort = 548
        afpRunning = true
        afpConnectedClients = 2
        bsdpListCount = 5
        bsdpSelectCount = 2
        netBoot1Count = withNetBoot1 ? 1 : 0
        tftpTransfersCompleted = 2
        tftpBytesSent = 3_932_160
        errorMessage = ""
        statusMessage = "BSDP :67 · TFTP :69 · AFP :548"

        discoveredImages = [
            NetBootImageSet(
                id: BSDPImageID(index: 1, kind: .macOS9, isInstall: false),
                name: "Mac OS 9.2.2 Universal",
                folderName: "MacOS922.nbi",
                booterRelativePath: "MacOS922.nbi/Mac OS ROM",
                systemImageRelativePath: "MacOS922.nbi/NetBoot HD.img",
                architecture: "ppc",
                isDefault: true,
                isEnabled: true,
                booterSizeBytes: 1_966_080,
                systemImageSizeBytes: 536_870_912
            ),
            NetBootImageSet(
                id: BSDPImageID(index: 2, kind: .macOS9, isInstall: false),
                name: "Mac OS 8.6 B&W G3",
                folderName: "MacOS86.nbi",
                booterRelativePath: "MacOS86.nbi/Mac OS ROM",
                systemImageRelativePath: "MacOS86.nbi/NetBoot86.img",
                architecture: "ppc",
                isDefault: false,
                isEnabled: true,
                booterSizeBytes: 1_835_008,
                systemImageSizeBytes: 314_572_800
            ),
        ]

        recentActivity = [
            NetBootActivityRow(
                id: "demo-nb-1",
                protocolLabel: "TFTP",
                clientLabel: "192.168.1.118:49210",
                hardwareOrIPLabel: "blksize 1468 · 1.9 MB",
                detailLabel: "MacOS922.nbi/Mac OS ROM",
                timestamp: now.addingTimeInterval(-12)
            ),
            NetBootActivityRow(
                id: "demo-nb-2",
                protocolLabel: "BSDP SELECT",
                clientLabel: "00:0a:95:42:18:f0",
                hardwareOrIPLabel: "PowerMac3,1 · 192.168.1.118",
                detailLabel: "Mac OS 9.2.2 Universal (ProxyDHCP)",
                timestamp: now.addingTimeInterval(-15)
            ),
            NetBootActivityRow(
                id: "demo-nb-3",
                protocolLabel: "BSDP LIST",
                clientLabel: "00:0a:95:42:18:f0",
                hardwareOrIPLabel: "PowerMac3,1 · 192.168.1.118",
                detailLabel: "Advertised 2 NetBoot images",
                timestamp: now.addingTimeInterval(-18)
            ),
            NetBootActivityRow(
                id: "demo-nb-4",
                protocolLabel: withNetBoot1 ? "NetBoot 1.0" : "BSDP SELECT",
                clientLabel: "00:05:02:8a:14:c2",
                hardwareOrIPLabel: withNetBoot1 ? "macnc · 192.168.1.241" : "PowerMac1,1 · 192.168.1.104",
                detailLabel: withNetBoot1 ? "Mac OS 8.6 B&W G3 (reserved IP)" : "Mac OS 8.6 B&W G3 (ProxyDHCP)",
                timestamp: now.addingTimeInterval(-95)
            ),
        ]
    }

    func clearDemo() {
        isRunning = false
        isStarting = false
        boundTFTPPort = nil
        boundBSDPPort = nil
        boundAFPPort = nil
        afpRunning = false
        afpConnectedClients = 0
        bsdpListCount = 0
        bsdpSelectCount = 0
        netBoot1Count = 0
        tftpTransfersCompleted = 0
        tftpBytesSent = 0
        recentActivity = []
        errorMessage = ""
        statusMessage = "NetBoot Server is off."
    }
}
#else
@MainActor
final class NetBootSharingService {
    @State var imagesDirectory: String = ""
    @State var serverIPText: String = "127.0.0.1"
    @State var serverName: String = "AfterTalk NetBoot"
    @State var tftpPortText: String = "69"
    @State var bsdpPortText: String = "67"
    @State var afpPortText: String = "548"
    @State var startAFPServer: Bool = true
    @State var autoStart: Bool = false

    @State var enableNetBoot1: Bool = false
    @State var netBoot1RangeText: String = ""
    @State var netBoot1MaskText: String = "255.255.255.0"
    @State var netBoot1ReservationsText: String = ""

    var clientsDirectory: String = ""
    var bindHost: String = "0.0.0.0"
    var sharedVolumeName: String = "NetBootSP0"
    var shadowVolumeName: String = "NetBootClients"
    var afpUsername: String = "netboot"
    var afpPassword: String = "netboot"
    var defaultShadowSizeBytes: UInt64 = 128 * 1024 * 1024
    var netBoot1RouterText: String = ""
    var netBoot1DNSText: String = ""
    var netBoot1LeaseSeconds: UInt32 = 86400

    @State var isRunning: Bool = false
    @State var isStarting: Bool = false
    @State var statusMessage: String = "NetBoot Server is off."
    @State var errorMessage: String = ""

    @State var boundTFTPPort: UInt16? = nil
    @State var boundBSDPPort: UInt16? = nil
    @State var boundAFPPort: UInt16? = nil
    @State var afpRunning: Bool = false
    @State var afpConnectedClients: Int = 0

    @State var bsdpListCount: UInt64 = 0
    @State var bsdpSelectCount: UInt64 = 0
    @State var netBoot1Count: UInt64 = 0
    @State var tftpTransfersCompleted: UInt64 = 0
    @State var tftpBytesSent: UInt64 = 0

    @State var discoveredImages: [NetBootImageSet] = []
    @State var recentActivity: [NetBootActivityRow] = []
    @State var activityFilterIndex: Int32 = 0

    init() {}

    var resolvedImagesDirectoryURL: URL { URL(fileURLWithPath: imagesDirectory, isDirectory: true) }
    var resolvedClientsDirectoryURL: URL { URL(fileURLWithPath: clientsDirectory, isDirectory: true) }
    var parsedServerIP: NetBootIPv4? { NetBootIPv4(string: serverIPText) }
    var parsedTFTPPort: UInt16? { UInt16(tftpPortText) }
    var parsedBSDPPort: UInt16? { UInt16(bsdpPortText) }
    var parsedAFPPort: UInt16? { UInt16(afpPortText) }
    var parsedNetBoot1Range: NetBoot1IPRange? { nil }
    var parsedNetBoot1Reservations: (map: [NetBootMACAddress: NetBootIPv4], invalidToken: String?) { ([:], nil) }
    var hasPrivilegedPort: Bool { false }
    var canStart: Bool { false }

    func persistConfig() {}
    func rescanImages() {}
    func reloadImages() async -> [NetBootImageSet] { [] }
    func start(allowEphemeralPort: Bool = false) {
        errorMessage = "NetBoot Server requires the native desktop app."
    }
    func stop(persistStop: Bool = true) {
        isRunning = false
        isStarting = false
        statusMessage = "NetBoot Server is off."
    }
    func clearActivityLog() { recentActivity = [] }
    func seedDemo(withNetBoot1: Bool = false) {}
    func clearDemo() { recentActivity = [] }
}
#endif
