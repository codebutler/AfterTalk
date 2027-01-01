// NetBootSharingService.swift
// AfterTalkGUI
//
// Settings, status and activity of the in-app Classic Mac & Apple II NetBoot server. It runs in
// `Backends/NetBootSharing+Native.swift`; the browser demo cannot run it
// (`WASI/Backends/NetBootSharing+WASI.swift`). The server offers:
// - PowerPC New World Macs: Read-only TFTP (`Mac OS ROM`), safe ProxyDHCP BSDP (`AAPLBSDPC`),
//   optional filtered NetBoot 1.0 BOOTP (`macnc`), and integrated AFP-over-TCP (DSI 548)
// - Apple IIgs & Apple IIe: `a2boot` AppleTalk NBP/ATP Stage 0–2 boot-block responder
//   (`Apple //gs`, `Apple //e Boot`, `ProDOS16 Image`) paired with AppleTalk AFP 1.1/2.0 + ProDOS metadata.

import Foundation
import AppleTalkCore
import NetBootServer
import SwiftImGui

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
    static let settings = StoredSettings<NetBootSharingService>(
        key: "AfterTalkGUI.NetBootConfig.v1",
        fields: [
            .value("enablePowerPCNetBoot", \.enablePowerPCNetBoot),
            .value("imagesDirectory", \.imagesDirectory),
            // The computer's own address is not stored, because it can change until the next start.
            .value("serverIPText", get: { $0.isServerIPDetected ? "" : $0.serverIPText }, set: {
                if !$1.isEmpty { $0.enterServerIP($1) }
            }),
            .value("serverName", \.serverName),
            .value("tftpPortText", \.tftpPortText),
            .value("bsdpPortText", \.bsdpPortText),
            .value("afpPortText", \.afpPortText),
            .value("startAFPServer", \.startAFPServer),
            .value("enableNetBoot1", \.enableNetBoot1),
            .value("netBoot1RangeText", \.netBoot1RangeText),
            .value("netBoot1MaskText", \.netBoot1MaskText),
            .value("netBoot1ReservationsText", \.netBoot1ReservationsText),
            .value("autoStart", \.autoStart),
            .value("enableApple2", \.enableApple2),
            .nonEmpty("apple2BootDirectory", \.apple2BootDirectory),
            .nonEmpty("apple2Zone", \.apple2Zone),
            .nonEmpty("apple2SocketText", \.apple2SocketText),
            .value("apple2EnableAFP", \.apple2EnableAFP),
            .value("apple2AFPVolumeDirectory", \.apple2AFPVolumeDirectory),
            .nonEmpty("apple2AFPVolumeName", \.apple2AFPVolumeName),
            .value("apple2AFPAllowGuest", \.apple2AFPAllowGuest),
            .value("apple2AFPUsername", \.apple2AFPUsername),
        ]
    )

    /// Looks up the computer's address again, and uses it unless the user entered another one.
    func detectServerIP() {
        let wasDetected = isServerIPDetected || serverIPText.isEmpty
        detectedServerIP = Self.defaultServerIP
        if wasDetected { serverIPText = detectedServerIP }
    }

    /// The user's own address. With an empty one, the computer's is used.
    func enterServerIP(_ text: String) {
        serverIPText = text
        isServerIPEntered = !text.isEmpty
    }

    /// Settings NetBoot sub-tab selection (`0` = PowerPC Macs, `1` = Apple IIgs / IIe).
    @State var selectedModeTab: Int32 = 0

    // PowerPC New World Mac NetBoot configuration
    @State var enablePowerPCNetBoot: Bool = true
    @State var imagesDirectory: String = NetBootSharingService.defaultFolder("NetBoot")
    @State var serverIPText: String = ""
    /// The computer's address when it was last looked up.
    private(set) var detectedServerIP = ""
    /// The user entered an address, which stays also if it is the one that was detected.
    private var isServerIPEntered = false
    private var isServerIPDetected: Bool { !isServerIPEntered && serverIPText == detectedServerIP }
    @State var serverName: String = NetBootServerDefaults.serverName
    @State var tftpPortText: String = "\(NetBootServerDefaults.tftpPort)"
    @State var bsdpPortText: String = "\(NetBootServerDefaults.bsdpPort)"
    @State var afpPortText: String = "\(NetBootServerDefaults.afpPort)"
    @State var startAFPServer: Bool = NetBootServerDefaults.startAFPServer
    @State var autoStart: Bool = false

    // Strictly disabled by default for LAN DHCP safety!
    @State var enableNetBoot1: Bool = false
    @State var netBoot1RangeText: String = ""
    @State var netBoot1MaskText: String = NetBootServerDefaults.netBoot1SubnetMask.description
    @State var netBoot1ReservationsText: String = ""
    @State var showReservationsModal: Bool = false
    @State var selectedReservationIndex: Int32 = -1
    @State var draftReservationMAC: String = ""
    @State var draftReservationIP: String = ""
    @State var reservationModalError: String = ""

    // Apple IIgs / Apple IIe (`a2boot`) configuration
    @State var enableApple2: Bool = false
    @State var apple2BootDirectory: String = NetBootSharingService.defaultFolder("NetBoot/a2boot")
    @State var apple2Zone: String = "*"
    @State var apple2SocketText: String = "\(A2BootConstants.defaultSocket)"
    @State var apple2EnableAFP: Bool = true
    @State var apple2AFPVolumeDirectory: String = ""
    @State var apple2AFPVolumeName: String = A2BootConstants.defaultAFPVolumeName
    @State var apple2AFPAllowGuest: Bool = true
    @State var apple2AFPUsername: String = ""
    @State var apple2AFPPassword: String = ""

    /// Password as last read from or written to the credential store, so an unreadable entry
    /// is not erased by unrelated settings changes.
    private var storedApple2AFPPassword: String = ""
    private let persistsSettings: Bool
    private let loadApple2Secret: () -> String?
    private let saveApple2Secret: (String) -> Bool

    /// Non-UI advanced options wired to `NetBootServerConfiguration.build` for MCP parity.
    var clientsDirectory: String = ""
    var bindHost: String = NetBootServerDefaults.bindHost
    var sharedVolumeName: String = NetBootServerDefaults.sharedVolumeName
    var shadowVolumeName: String = NetBootServerDefaults.shadowVolumeName
    var afpUsername: String = NetBootServerDefaults.afpUsername
    var afpPassword: String = NetBootServerDefaults.afpPassword
    var defaultShadowSizeBytes: UInt64 = NetBootServerDefaults.defaultShadowSizeBytes
    var netBoot1RouterText: String = ""
    var netBoot1DNSText: String = ""
    var netBoot1LeaseSeconds: UInt32 = NetBootServerDefaults.netBoot1LeaseSeconds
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
    @State var apple2Networks: [AppleTalkServedNetwork] = []
    /// Why Apple IIs can't start on some of the networks, or "".
    var networkWarning: String { NetworkInterfaceDisplay.problems(of: apple2Networks) }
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

    /// Activity up to this time is hidden, because the user cleared the list.
    private(set) var clearedActivityBefore: Date?

    let runner = ServiceRunner()
    /// What runs on this platform, while it runs.
    var platformRuntime: AnyObject?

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

    init(
        persistsSettings: Bool = true,
        loadApple2Secret: @escaping () -> String? = { GUIKeychain.loadServiceSecret(.netBootApple2) },
        saveApple2Secret: @escaping (String) -> Bool = { GUIKeychain.saveServiceSecret($0, for: .netBootApple2) }
    ) {
        self.persistsSettings = persistsSettings
        self.loadApple2Secret = loadApple2Secret
        self.saveApple2Secret = saveApple2Secret
        detectServerIP()
        if persistsSettings {
            loadPersistedConfig()
        }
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
        Self.isSupported && enablePowerPCNetBoot && ((parsedTFTPPort ?? 69) < 1024 || (parsedBSDPPort ?? 67) < 1024)
    }

    /// Inline validation notice for Apple II NetBoot AFP credentials when guest access is off
    /// or when incomplete, non-MacRoman, or built-in default credentials are entered.
    var apple2AFPCredentialValidationMessage: String? {
        guard enableApple2, apple2EnableAFP else { return nil }
        return NetBootServerDefaults.validateApple2AFPCredentials(
            username: apple2AFPUsername,
            password: apple2AFPPassword,
            allowGuest: apple2AFPAllowGuest
        )?.message
    }

    var canStart: Bool {
        guard Self.isSupported, !isRunning, !isStarting else { return false }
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
            guard apple2AFPCredentialValidationMessage == nil else { return false }
        }
        return true
    }

    /// Keep the Apple II AFP password in Keychain (or encrypted vault on Linux), never in preferences.
    private func persistApple2AFPPassword() {
        guard apple2AFPPassword != storedApple2AFPPassword else { return }
        if saveApple2Secret(apple2AFPPassword) {
            storedApple2AFPPassword = apple2AFPPassword
        }
    }

    /// Flush any unsaved in-memory Apple II AFP password edit to Keychain on normal app shutdown
    /// (for example, if the user quits while focus is still inside the password box before
    /// `onDeactivatedAfterEdit` fires). No-op when persistence is disabled or unchanged.
    func flushPendingApple2AFPPasswordIfNeeded() {
        guard persistsSettings else { return }
        persistApple2AFPPassword()
    }

    func persistConfig() {
        guard persistsSettings else { return }
        persistApple2AFPPassword()
        Self.settings.save(self)
    }

    private func loadPersistedConfig() {
        Self.settings.load(into: self)
        apple2AFPPassword = loadApple2Secret() ?? ""
        storedApple2AFPPassword = apple2AFPPassword
    }

    static func expandUserPath(_ path: String) -> String {
        if path == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        if path.hasPrefix("~/") {
            let suffix = String(path.dropFirst(2))
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(suffix).path
        }
        return path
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
        apple2Zone = "*"
        apple2SocketText = "3"
        apple2EnableAFP = true
        apple2AFPVolumeDirectory = "/Users/classic/NetBoot/a2boot/A2FILES"
        apple2AFPVolumeName = A2BootConstants.defaultAFPVolumeName
        apple2AFPAllowGuest = true
        apple2AFPUsername = ""
        apple2AFPPassword = ""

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
        apple2Networks = withApple2 ? [
            AppleTalkServedNetwork(interface: "en0", address: AppleTalkAddress(network: 65280, node: 42, socket: 3)),
            AppleTalkServedNetwork(
                interface: LToUDPConstants.interfaceString(), address: AppleTalkAddress(network: 0, node: 1, socket: 3)
            ),
        ] : []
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
                architectures: ["ppc"],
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
                architectures: ["ppc"],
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
        showStopped()
        bsdpListCount = 0
        bsdpSelectCount = 0
        netBoot1Count = 0
        tftpTransfersCompleted = 0
        tftpBytesSent = 0
        apple2BlocksServed = 0
        apple2BytesServed = 0
        apple2CompletedBoots = 0
        recentActivity = []
        errorMessage = ""
        statusMessage = "NetBoot Server is off."
    }

    func stop(persistStop: Bool = true) {
        if persistStop {
            autoStart = false
            persistConfig()
        }
        statusMessage = runner.isActive ? "Stopping NetBoot Server..." : "NetBoot Server is off."
        showStopped()
        runner.stop { [self] in statusMessage = "NetBoot Server is off." }
    }

    /// Forgets the ports, addresses and clients of a server that no longer runs.
    func showStopped() {
        platformRuntime = nil
        isStarting = false
        isRunning = false
        boundTFTPPort = nil
        boundBSDPPort = nil
        boundAFPPort = nil
        afpRunning = false
        afpConnectedClients = 0
        apple2Running = false
        apple2Networks = []
        apple2RegisteredNBPTypes = []
        apple2AFPRunning = false
        apple2AFPConnectedClients = 0
    }
}
