// NetBootSharingService.swift
// AfterTalkGUI
//
// In-app Classic Mac & Apple II NetBoot server service managing:
// - PowerPC New World Macs: Read-only TFTP (`Mac OS ROM`), safe ProxyDHCP BSDP (`AAPLBSDPC`),
//   optional filtered NetBoot 1.0 BOOTP (`macnc`), and integrated AFP-over-TCP (DSI 548)
// - Apple IIgs & Apple IIe: `a2boot` AppleTalk NBP/ATP Stage 0–2 boot-block responder
//   (`Apple //gs`, `Apple //e Boot`, `ProDOS16 Image`) paired with AppleTalk AFP 1.1/2.0 + ProDOS metadata.

import Foundation
import AppleTalkCore
import AFPProtocol
import NetBootServer
import SwiftImGui

private struct PersistedNetBootConfig: Codable {
    var enablePowerPCNetBoot: Bool?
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

    // Apple IIgs / Apple IIe (a2boot) persisted fields
    var enableApple2: Bool?
    var apple2BootDirectory: String?
    var apple2Interface: String?
    var apple2Zone: String?
    var apple2SocketText: String?
    var apple2EnableAFP: Bool?
    var apple2AFPVolumeDirectory: String?
    var apple2AFPVolumeName: String?
    var apple2AFPAllowGuest: Bool?
}

/// Unified activity table row merging BSDP/BOOTP, TFTP, and Apple II `a2boot` boot events.
struct NetBootActivityRow: Sendable, Equatable, Identifiable {
    let id: String
    let protocolLabel: String
    let clientLabel: String
    let hardwareOrIPLabel: String
    let detailLabel: String
    let timestamp: Date
}

@MainActor
final class NetBootSharingService {
    private static let defaultsKey = "AfterTalkGUI.NetBootConfig.v1"

    /// Settings NetBoot sub-tab selection (`0` = PowerPC Macs, `1` = Apple IIgs / IIe).
    @State var selectedModeTab: Int32 = 0

    // PowerPC New World Mac NetBoot configuration
    @State var enablePowerPCNetBoot: Bool = true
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
    @State var showReservationsModal: Bool = false
    @State var selectedReservationIndex: Int32 = -1
    @State var draftReservationMAC: String = ""
    @State var draftReservationIP: String = ""
    @State var reservationModalError: String = ""

    // Apple IIgs / Apple IIe (`a2boot`) configuration
    @State var enableApple2: Bool = false
    @State var apple2BootDirectory: String = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("NetBoot/a2boot")
        .path
    @State var apple2Interface: String = ""
    @State var apple2Zone: String = "*"
    @State var apple2SocketText: String = "\(A2BootConstants.defaultSocket)"
    @State var apple2EnableAFP: Bool = true
    @State var apple2AFPVolumeDirectory: String = ""
    @State var apple2AFPVolumeName: String = A2BootConstants.defaultAFPVolumeName
    @State var apple2AFPAllowGuest: Bool = true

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
    var apple2ProDOS16BootBlocksPath: String = ""
    var apple2IIeBootBlocksPath: String = ""
    var apple2ProDOS16ImagePath: String = ""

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

    // Live Apple II (`a2boot`) state
    @State var apple2Running: Bool = false
    @State var apple2BoundAddress: String = ""
    @State var apple2RegisteredNBPTypes: [String] = []
    @State var apple2BootFiles: [A2BootFileInfo] = []
    @State var apple2BlocksServed: UInt64 = 0
    @State var apple2BytesServed: UInt64 = 0
    @State var apple2CompletedBoots: UInt64 = 0
    @State var apple2AFPRunning: Bool = false
    @State var apple2AFPConnectedClients: Int = 0

    @State var discoveredImages: [NetBootImageSet] = []
    @State var recentActivity: [NetBootActivityRow] = []
    @State var activityFilterIndex: Int32 = 0 // 0 = All, 1 = BSDP, 2 = TFTP, 3 = NetBoot 1.0, 4 = Apple II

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

    var resolvedApple2BootDirectoryURL: URL {
        let trimmed = apple2BootDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return URL(fileURLWithPath: Self.expandUserPath(trimmed), isDirectory: true)
        }
        return resolvedImagesDirectoryURL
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

    var parsedApple2Socket: UInt8? {
        let trimmed = apple2SocketText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return A2BootConstants.defaultSocket }
        guard let v = UInt8(trimmed), v > 0, v < 255, v != 2 else { return nil }
        return v
    }

    var parsedNetBoot1Range: NetBoot1IPRange? {
        let trimmed = netBoot1RangeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return NetBoot1IPRange(rangeString: trimmed)
    }

    /// Ordered list of valid static NetBoot 1.0 MAC-to-IP reservations.
    var staticReservationsList: [NetBoot1StaticReservationEntry] {
        NetBoot1StaticReservationEntry.parseList(netBoot1ReservationsText)
    }

    /// Open the Classic Mac Platinum static reservations modal editor.
    func openReservationsModal() {
        draftReservationMAC = ""
        draftReservationIP = ""
        reservationModalError = ""
        selectedReservationIndex = staticReservationsList.isEmpty ? -1 : 0
        showReservationsModal = true
    }

    /// Whether both draft MAC and IPv4 inputs are valid and ready to add.
    var canAddDraftReservation: Bool {
        NetBootMACAddress(string: draftReservationMAC) != nil
            && NetBootIPv4(string: draftReservationIP) != nil
    }

    /// Validate and insert/update a static NetBoot 1.0 MAC-to-IP reservation.
    func addDraftReservation() {
        guard let mac = NetBootMACAddress(string: draftReservationMAC) else {
            reservationModalError = "Enter a valid MAC address (e.g. 00:05:02:8a:14:c2)."
            return
        }
        guard let ip = NetBootIPv4(string: draftReservationIP) else {
            reservationModalError = "Enter a valid IPv4 address (e.g. 172.29.84.201)."
            return
        }
        var entries = staticReservationsList
        let entry = NetBoot1StaticReservationEntry(mac: mac.description, ip: ip.description)
        if let idx = entries.firstIndex(where: { $0.mac == entry.mac }) {
            entries[idx] = entry
            selectedReservationIndex = Int32(idx)
        } else {
            entries.append(entry)
            selectedReservationIndex = Int32(entries.count - 1)
        }
        netBoot1ReservationsText = NetBoot1StaticReservationEntry.formatList(entries)
        draftReservationMAC = ""
        draftReservationIP = ""
        reservationModalError = ""
        persistConfig()
    }

    /// Remove the currently selected static reservation row.
    func removeSelectedReservation() {
        var entries = staticReservationsList
        let idx = Int(selectedReservationIndex)
        guard idx >= 0, idx < entries.count else { return }
        entries.remove(at: idx)
        netBoot1ReservationsText = NetBoot1StaticReservationEntry.formatList(entries)
        if entries.isEmpty {
            selectedReservationIndex = -1
        } else {
            selectedReservationIndex = Int32(min(idx, entries.count - 1))
        }
        reservationModalError = ""
        persistConfig()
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
        enablePowerPCNetBoot && ((parsedTFTPPort ?? 69) < 1024 || (parsedBSDPPort ?? 67) < 1024)
    }

    var canStart: Bool {
        guard !isRunning, !isStarting else { return false }
        guard enablePowerPCNetBoot || enableApple2 else { return false }
        if enablePowerPCNetBoot {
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
        }
        if enableApple2 {
            let hasBootDir = !apple2BootDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasFallback = !imagesDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard hasBootDir || hasFallback else { return false }
            guard parsedApple2Socket != nil else { return false }
        }
        return true
    }

    func persistConfig() {
        let cfg = PersistedNetBootConfig(
            enablePowerPCNetBoot: enablePowerPCNetBoot,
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
            autoStart: autoStart,
            enableApple2: enableApple2,
            apple2BootDirectory: apple2BootDirectory,
            apple2Interface: apple2Interface,
            apple2Zone: apple2Zone,
            apple2SocketText: apple2SocketText,
            apple2EnableAFP: apple2EnableAFP,
            apple2AFPVolumeDirectory: apple2AFPVolumeDirectory,
            apple2AFPVolumeName: apple2AFPVolumeName,
            apple2AFPAllowGuest: apple2AFPAllowGuest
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
        enablePowerPCNetBoot = cfg.enablePowerPCNetBoot ?? true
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

        enableApple2 = cfg.enableApple2 ?? false
        if let dir = cfg.apple2BootDirectory, !dir.isEmpty {
            apple2BootDirectory = dir
        }
        apple2Interface = cfg.apple2Interface ?? ""
        if let z = cfg.apple2Zone, !z.isEmpty {
            apple2Zone = z
        }
        if let s = cfg.apple2SocketText, !s.isEmpty {
            apple2SocketText = s
        }
        apple2EnableAFP = cfg.apple2EnableAFP ?? true
        apple2AFPVolumeDirectory = cfg.apple2AFPVolumeDirectory ?? ""
        if let v = cfg.apple2AFPVolumeName, !v.isEmpty {
            apple2AFPVolumeName = v
        }
        apple2AFPAllowGuest = cfg.apple2AFPAllowGuest ?? true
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

    /// Scan `imagesDirectory` for PowerPC `.nbi` sets and `apple2BootDirectory` for Apple II `a2boot` files.
    func rescanImages() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.reloadImages()
        }
    }

    /// Re-scan PowerPC `.nbi` bundles and Apple II `a2boot` files (pushing updates live when running).
    func reloadImages() async -> [NetBootImageSet] {
        let a2Store = A2BootBlockStore.load(
            fromDirectory: resolvedApple2BootDirectoryURL,
            proDOS16BootBlocksOverride: apple2ProDOS16BootBlocksPath.isEmpty ? nil : URL(fileURLWithPath: Self.expandUserPath(apple2ProDOS16BootBlocksPath)),
            appleIIeBootBlocksOverride: apple2IIeBootBlocksPath.isEmpty ? nil : URL(fileURLWithPath: Self.expandUserPath(apple2IIeBootBlocksPath)),
            proDOS16ImageOverride: apple2ProDOS16ImagePath.isEmpty ? nil : URL(fileURLWithPath: Self.expandUserPath(apple2ProDOS16ImagePath))
        )
        self.apple2BootFiles = a2Store.metadata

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

    func start(
        availableInterfaces: [String] = [],
        useXPC: Bool = false,
        allowEphemeralPort: Bool = false
    ) {
        guard !isRunning, !isStarting else { return }
        errorMessage = ""

        guard enablePowerPCNetBoot || enableApple2 else {
            errorMessage = "Enable PowerPC NetBoot and/or Apple IIgs / IIe NetBoot before starting."
            return
        }

        let expandedDir = Self.expandUserPath(imagesDirectory)
        if enablePowerPCNetBoot {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expandedDir, isDirectory: &isDir), isDir.boolValue else {
                errorMessage = "Images folder does not exist: \(expandedDir)"
                return
            }
        }

        let expandedA2Dir = Self.expandUserPath(
            apple2BootDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? imagesDirectory
                : apple2BootDirectory
        )
        if enableApple2 {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expandedA2Dir, isDirectory: &isDir), isDir.boolValue else {
                errorMessage = "Apple II boot folder does not exist: \(expandedA2Dir)"
                return
            }
        }

        let tPort: UInt16
        if !enablePowerPCNetBoot {
            tPort = NetBootServerConfiguration.Defaults.tftpPort
        } else if let p = parsedTFTPPort {
            tPort = p
        } else if allowEphemeralPort && tftpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
            tPort = 0
        } else {
            errorMessage = "Enter valid UDP ports (1–65535) for TFTP and BSDP."
            return
        }

        let bPort: UInt16
        if !enablePowerPCNetBoot {
            bPort = NetBootServerConfiguration.Defaults.bsdpPort
        } else if let p = parsedBSDPPort {
            bPort = p
        } else if allowEphemeralPort && bsdpPortText.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
            bPort = 0
        } else {
            errorMessage = "Enter valid UDP ports (1–65535) for TFTP and BSDP."
            return
        }

        let aPort: UInt16
        if enablePowerPCNetBoot && startAFPServer {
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

        let effectiveA2Iface: String = {
            let trimmed = apple2Interface.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            return availableInterfaces.first ?? ""
        }()

        let config: NetBootServerConfiguration
        do {
            config = try NetBootServerConfiguration.build(
                enablePowerPCNetBoot: enablePowerPCNetBoot,
                imagesDirectoryPath: enablePowerPCNetBoot ? expandedDir : expandedA2Dir,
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
                enableNetBoot1: enablePowerPCNetBoot && enableNetBoot1,
                netBoot1IPRange: netBoot1RangeText.isEmpty ? nil : netBoot1RangeText,
                netBoot1Reservations: reservationSpecs,
                netBoot1SubnetMask: netBoot1MaskText,
                netBoot1Router: netBoot1RouterText.isEmpty ? nil : netBoot1RouterText,
                netBoot1DNS: netBoot1DNSText.isEmpty ? nil : netBoot1DNSText,
                netBoot1LeaseSeconds: netBoot1LeaseSeconds,
                enableApple2: enableApple2,
                apple2BootDirectoryPath: expandedA2Dir,
                apple2Interface: effectiveA2Iface,
                apple2ServerName: serverName,
                apple2Zone: apple2Zone,
                apple2Socket: parsedApple2Socket,
                apple2ProDOS16BootBlocksPath: apple2ProDOS16BootBlocksPath.isEmpty ? nil : apple2ProDOS16BootBlocksPath,
                apple2IIeBootBlocksPath: apple2IIeBootBlocksPath.isEmpty ? nil : apple2IIeBootBlocksPath,
                apple2ProDOS16ImagePath: apple2ProDOS16ImagePath.isEmpty ? nil : apple2ProDOS16ImagePath,
                apple2EnableAFP: apple2EnableAFP,
                apple2AFPVolumeDirectoryPath: apple2AFPVolumeDirectory.isEmpty ? nil : apple2AFPVolumeDirectory,
                apple2AFPVolumeName: apple2AFPVolumeName,
                apple2AFPAllowGuest: apple2AFPAllowGuest
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        if config.enablePowerPCNetBoot && config.netBoot1.isEnabled && config.netBoot1.ipRange == nil && config.netBoot1.reservations.isEmpty {
            errorMessage = "NetBoot 1.0 BOOTP requires a non-overlapping IP range or MAC=IP reservation."
            return
        }

        if !allowEphemeralPort {
            autoStart = true
        }
        persistConfig()
        isStarting = true
        statusMessage = "Starting NetBoot Server..."

        let shouldUseXPC = useXPC
        let a2BindSocket = config.apple2.socket ?? A2BootConstants.defaultSocket
        let ioFactory: (@Sendable (String) throws -> (io: any AppleTalkDatagramIO, interfaceSpec: String)) = { iface in
            let lower = iface.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isNonEtherTalk = TashTalkConstants.isTashTalkInterface(iface)
                || lower == "ltoudp" || lower.hasPrefix(LToUDPConstants.interfacePrefix)
                || lower.hasPrefix(AURPConstants.interfacePrefix)
            #if os(macOS)
            if shouldUseXPC && !isNonEtherTalk {
                let effective = iface.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "en0" : iface
                return (XPCDDPDatagramIO(socket: a2BindSocket), effective)
            }
            #else
            _ = (shouldUseXPC, isNonEtherTalk, a2BindSocket)
            #endif
            return A2BootTransportFactory.makeDatagramIO(for: iface)
        }

        runToken &+= 1
        let myToken = runToken
        let priorStop = pendingStopTask

        serviceTask = Task { @MainActor [weak self] in
            if let priorStop {
                await priorStop.value
            }
            guard let self, self.runToken == myToken, !Task.isCancelled else { return }
            let coord = NetBootServerCoordinator(configuration: config, appleTalkIOFactory: ioFactory)
            do {
                let initial = try await coord.start()
                guard self.runToken == myToken, !Task.isCancelled else {
                    await coord.stop()
                    return
                }
                self.coordinator = coord
                self.isStarting = false
                self.isRunning = true
                self.applySnapshot(initial)

                while !Task.isCancelled && self.runToken == myToken && self.isRunning {
                    let snap = await coord.snapshot()
                    guard !Task.isCancelled, self.runToken == myToken, self.isRunning else { break }
                    self.applySnapshot(snap)
                    try? await Task.sleep(for: .milliseconds(500))
                }

                await coord.stop()
            } catch {
                await coord.stop()
                if self.runToken == myToken && !Task.isCancelled {
                    self.errorMessage = error.localizedDescription
                }
            }

            guard self.runToken == myToken else { return }
            self.coordinator = nil
            self.isStarting = false
            self.isRunning = false
            self.boundTFTPPort = nil
            self.boundBSDPPort = nil
            self.boundAFPPort = nil
            self.afpRunning = false
            self.afpConnectedClients = 0
            self.apple2Running = false
            self.apple2BoundAddress = ""
            self.apple2RegisteredNBPTypes = []
            self.apple2AFPRunning = false
            self.apple2AFPConnectedClients = 0
            self.statusMessage = self.errorMessage.isEmpty ? "NetBoot Server is off." : "NetBoot Server stopped."
        }
    }

    private var runToken: UInt64 = 0
    private var pendingStopTask: Task<Void, Never>?

    func stop(persistStop: Bool = true) {
        runToken &+= 1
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
            pendingStopTask = Task {
                await active.stop()
            }
        }
        boundTFTPPort = nil
        boundBSDPPort = nil
        boundAFPPort = nil
        afpRunning = false
        afpConnectedClients = 0
        apple2Running = false
        apple2BoundAddress = ""
        apple2RegisteredNBPTypes = []
        apple2AFPRunning = false
        apple2AFPConnectedClients = 0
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

        if let a2 = snap.apple2 {
            apple2Running = a2.isRunning
            apple2BoundAddress = a2.boundAddress ?? ""
            apple2RegisteredNBPTypes = a2.registeredNBPTypes
            apple2BootFiles = a2.bootFiles
            apple2BlocksServed = a2.blocksServed
            apple2BytesServed = a2.bytesServed
            apple2CompletedBoots = a2.completedBoots
            apple2AFPRunning = a2.afpRunning
            apple2AFPConnectedClients = a2.afpConnectedClients
        } else {
            apple2Running = false
            apple2BoundAddress = ""
            apple2RegisteredNBPTypes = []
            apple2AFPRunning = false
            apple2AFPConnectedClients = 0
        }

        var rows: [NetBootActivityRow] = []
        if let bsdp = snap.bsdp {
            for rec in bsdp.recentActivity {
                rows.append(NetBootActivityRow(
                    id: "bsdp-\(rec.id)",
                    protocolLabel: rec.kindLabel,
                    clientLabel: rec.clientMAC,
                    hardwareOrIPLabel: "\(rec.hardwareLabel), \(rec.clientIP)",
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
        if let a2 = snap.apple2 {
            for rec in a2.recentActivity {
                rows.append(NetBootActivityRow(
                    id: "a2boot-\(rec.id)",
                    protocolLabel: "a2boot",
                    clientLabel: rec.clientAddress,
                    hardwareOrIPLabel: rec.stageLabel,
                    detailLabel: rec.detail,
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
        if apple2Running {
            parts.append(apple2BoundAddress.isEmpty ? "a2boot" : "a2boot \(apple2BoundAddress)")
        }
        statusMessage = parts.isEmpty ? "NetBoot Server is on." : parts.joined(separator: ", ")
    }

    /// Clear currently displayed activity rows in the NetBoot Activity monitor window.
    func clearActivityLog() {
        clearedActivityBefore = Date()
        recentActivity = []
    }

    /// Seed deterministic demo state for Platinum screenshot QA.
    func seedDemo(withNetBoot1: Bool = false, withApple2: Bool = false) {
        let now = Date()
        enablePowerPCNetBoot = true
        imagesDirectory = "/Users/classic/NetBoot"
        serverIPText = "192.168.1.42"
        serverName = "AfterTalk NetBoot"
        tftpPortText = "69"
        bsdpPortText = "67"
        afpPortText = "548"
        startAFPServer = true
        enableNetBoot1 = withNetBoot1
        netBoot1RangeText = withNetBoot1 ? "172.29.84.200-172.29.84.219" : ""
        netBoot1MaskText = "255.255.255.0"
        netBoot1ReservationsText = withNetBoot1 ? "00:05:02:8a:14:c2=172.29.84.201" : ""

        enableApple2 = withApple2
        apple2BootDirectory = "/Users/classic/NetBoot/a2boot"
        apple2Interface = "ltoudp:239.192.76.84:1954"
        apple2Zone = "*"
        apple2SocketText = "3"
        apple2EnableAFP = true
        apple2AFPVolumeDirectory = "/Users/classic/NetBoot/a2boot/A2FILES"
        apple2AFPVolumeName = "Apple II Boot"
        apple2AFPAllowGuest = true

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
        apple2Running = withApple2
        apple2BoundAddress = withApple2 ? "65280.42.3" : ""
        apple2RegisteredNBPTypes = withApple2
            ? [A2BootConstants.nbpTypeIIgs, A2BootConstants.nbpTypeIIe, A2BootConstants.nbpTypeProDOS16Image]
            : []
        apple2BlocksServed = withApple2 ? 290 : 0
        apple2BytesServed = withApple2 ? 148_480 : 0
        apple2CompletedBoots = withApple2 ? 2 : 0
        apple2AFPRunning = withApple2
        apple2AFPConnectedClients = withApple2 ? 1 : 0
        apple2BootFiles = [
            A2BootFileInfo(
                kind: .proDOS16BootBlocks,
                fileName: "ProDOS16 Boot Blocks",
                relativePath: "ProDOS16 Boot Blocks",
                sizeBytes: 1_024
            ),
            A2BootFileInfo(
                kind: .appleIIeBootBlocks,
                fileName: "Apple :2f:2fe Boot Blocks",
                relativePath: "Apple :2f:2fe Boot Blocks",
                sizeBytes: 24_576
            ),
            A2BootFileInfo(
                kind: .proDOS16Image,
                fileName: "ProDOS16 Image",
                relativePath: "ProDOS16 Image",
                sizeBytes: 122_880
            ),
        ]

        statusMessage = withApple2
            ? "BSDP :67, TFTP :69, AFP :548, a2boot 65280.42.3"
            : "BSDP :67, TFTP :69, AFP :548"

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

        var rows: [NetBootActivityRow] = []
        if withApple2 {
            rows.append(NetBootActivityRow(
                id: "demo-a2-1",
                protocolLabel: "a2boot",
                clientLabel: "65280.114.129",
                hardwareOrIPLabel: "Apple IIgs Stage 2",
                detailLabel: "ProDOS16 Image (240 blk, 120 KB)",
                timestamp: now.addingTimeInterval(-6)
            ))
            rows.append(NetBootActivityRow(
                id: "demo-a2-2",
                protocolLabel: "a2boot",
                clientLabel: "65280.114.129",
                hardwareOrIPLabel: "Apple IIgs Stage 0/1",
                detailLabel: "ProDOS16 Boot Blocks (2 blk, 1 KB)",
                timestamp: now.addingTimeInterval(-9)
            ))
            rows.append(NetBootActivityRow(
                id: "demo-a2-3",
                protocolLabel: "a2boot",
                clientLabel: "65280.78.130",
                hardwareOrIPLabel: "Apple IIe Stage 0/1",
                detailLabel: "Apple //e Boot Blocks (48 blk, 24 KB)",
                timestamp: now.addingTimeInterval(-44)
            ))
        }
        rows.append(contentsOf: [
            NetBootActivityRow(
                id: "demo-nb-1",
                protocolLabel: "TFTP",
                clientLabel: "192.168.1.118:49210",
                hardwareOrIPLabel: "blksize 1468, 1.9 MB",
                detailLabel: "MacOS922.nbi/Mac OS ROM",
                timestamp: now.addingTimeInterval(-12)
            ),
            NetBootActivityRow(
                id: "demo-nb-2",
                protocolLabel: "BSDP SELECT",
                clientLabel: "00:0a:95:42:18:f0",
                hardwareOrIPLabel: "PowerMac3,1, 192.168.1.118",
                detailLabel: "Mac OS 9.2.2 Universal (ProxyDHCP)",
                timestamp: now.addingTimeInterval(-15)
            ),
            NetBootActivityRow(
                id: "demo-nb-3",
                protocolLabel: "BSDP LIST",
                clientLabel: "00:0a:95:42:18:f0",
                hardwareOrIPLabel: "PowerMac3,1, 192.168.1.118",
                detailLabel: "Advertised 2 NetBoot images",
                timestamp: now.addingTimeInterval(-18)
            ),
            NetBootActivityRow(
                id: "demo-nb-4",
                protocolLabel: withNetBoot1 ? "NetBoot 1.0" : "BSDP SELECT",
                clientLabel: "00:05:02:8a:14:c2",
                hardwareOrIPLabel: withNetBoot1 ? "macnc, 172.29.84.201" : "PowerMac1,1, 192.168.1.104",
                detailLabel: withNetBoot1 ? "Mac OS 8.6 B&W G3 (reserved IP)" : "Mac OS 8.6 B&W G3 (ProxyDHCP)",
                timestamp: now.addingTimeInterval(-95)
            ),
        ])
        rows.sort { $0.timestamp > $1.timestamp }
        recentActivity = rows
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
        apple2Running = false
        apple2BoundAddress = ""
        apple2RegisteredNBPTypes = []
        apple2BlocksServed = 0
        apple2BytesServed = 0
        apple2CompletedBoots = 0
        apple2AFPRunning = false
        apple2AFPConnectedClients = 0
        recentActivity = []
        errorMessage = ""
        statusMessage = "NetBoot Server is off."
    }
}
