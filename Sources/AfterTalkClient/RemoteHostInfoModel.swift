// RemoteHostInfoModel.swift
// AfterTalkClient
//
// Pure-Swift, Sendable, Codable, WASI-safe unified remote computer / printer
// information model shared across GUI (Remote Computer Get Info Cmd+I), CLI
// (`aft talk info`), and MCP (`talk_probe`).
//
// Authoritative specifications:
// - *Inside AppleTalk, Second Edition* (1990): Ch. 2 (AARP), Ch. 7 (NBP),
//   Ch. 8 (AEP), Ch. 10 (PAP), Ch. 11 (ASP), Ch. 13 (AFP `FPGetSrvrInfo`).
// - `docs/reverse-engineering/01-ana-ard.md`: ANA/ARD `0x14`->`0x01` workstation
//   status beacon (222/226 B), `0x23 sub=9` display info (542 B), `0x16` system report.
// - `docs/reverse-engineering/04-ppc-eppc.md`: PPC Toolbox `IPCListPorts` (`'LPRT'`/`'LRSP'`)
//   and Classic Finder Apple Events (`'core'/'getd'` on `'vers'`, `'sdsk'`, `'cdis'`, `'prcs'`).
// - `docs/reverse-engineering/05-printers.md`: PAP status (PostScript ASCII, DeskWriter CR-ASCII,
//   ImageWriter II/LQ 2-byte binary bitmask; GrayShare ADSP exclusion).
// - `docs/reverse-engineering/06-afp-appleshare.md`: `FPGetSrvrInfo` / `DSIGetStatus` & `ICN#`.
// - `docs/reverse-engineering/11-timbuktu.md`: Timbuktu Pro `0x0023`/`0x0020` `GetHostInfo`.

#if os(WASI)
public import FoundationEssentials
#else
public import Foundation
#endif
public import AppleTalkCore
import AFPProtocol
public import AppleNetworkAssistant
public import TimbuktuProtocol
public import PAPProtocol
public import PPCToolbox

// MARK: - Probe Lifecycle & Per-Source Status

/// Progressive lifecycle stage of a multi-protocol host inspection.
public enum RemoteHostProbeStage: String, Codable, Equatable, Sendable {
    case idle
    case probingPassive
    case passiveComplete
    case probingDeep
    case complete
}

/// Outcome of an individual protocol probe within a unified host inspection.
public enum RemoteHostProbeOutcome: Codable, Equatable, Sendable {
    case pending
    case probing
    case succeeded
    case unavailable
    case authRequired
    case failed(String)
}

// MARK: - Per-Protocol Aggregated Snapshots

/// Single AppleTalk NBP entity observed on the remote host.
public struct RemoteHostNBPEntity: Codable, Equatable, Hashable, Sendable {
    public let object: String
    public let type: String
    public let zone: String
    public let network: UInt16
    public let node: UInt8
    public let socket: UInt8

    public var addressString: String { "\(network).\(node).\(socket)" }

    public init(
        object: String,
        type: String,
        zone: String,
        network: UInt16,
        node: UInt8,
        socket: UInt8
    ) {
        self.object = object
        self.type = type
        self.zone = zone
        self.network = network
        self.node = node
        self.socket = socket
    }
}

/// AEP Echo ping RTT and packet loss statistics (*Inside AppleTalk* Ch. 8).
public struct RemoteHostPingInfo: Codable, Equatable, Sendable {
    public let transmitted: Int
    public let received: Int
    public let lossPercent: Double
    public let minMs: Double?
    public let avgMs: Double?
    public let maxMs: Double?
    public let jitterMs: Double?
    public let lockstepStallRisk: Bool?

    public var isReachable: Bool { received > 0 }

    /// Compact human-readable RTT summary (e.g. `"1.4 ms avg (0% loss)"`).
    public var summaryText: String {
        guard received > 0 else {
            return "No reply (\(transmitted) sent, 100% loss)"
        }
        let lossInt = Int(lossPercent.rounded())
        if let avgMs {
            let avgStr = RemoteHostFormatting.formatOneDecimal(avgMs)
            if let minMs, let maxMs, transmitted > 1 {
                let minStr = RemoteHostFormatting.formatOneDecimal(minMs)
                let maxStr = RemoteHostFormatting.formatOneDecimal(maxMs)
                return "\(avgStr) ms avg (min \(minStr) / max \(maxStr) ms, \(lossInt)% loss)"
            }
            return "\(avgStr) ms (\(lossInt)% loss)"
        }
        return "\(received)/\(transmitted) replies (\(lossInt)% loss)"
    }

    public init(
        transmitted: Int,
        received: Int,
        lossPercent: Double,
        minMs: Double? = nil,
        avgMs: Double? = nil,
        maxMs: Double? = nil,
        jitterMs: Double? = nil,
        lockstepStallRisk: Bool? = nil
    ) {
        self.transmitted = transmitted
        self.received = received
        self.lossPercent = lossPercent
        self.minMs = minMs
        self.avgMs = avgMs
        self.maxMs = maxMs
        self.jitterMs = jitterMs
        self.lockstepStallRisk = lockstepStallRisk
    }

    public init(statistics: AEPPingStatistics, replies: [AEPPingReply] = []) {
        self.transmitted = statistics.transmitted
        self.received = statistics.received
        self.lossPercent = statistics.packetLossPercent
        self.minMs = statistics.minRTTMilliseconds
        self.avgMs = statistics.avgRTTMilliseconds
        self.maxMs = statistics.maxRTTMilliseconds
        if let gl = NetworkMapGameLatencyMetrics.compute(from: replies) {
            self.jitterMs = (gl.jitterMs * 100.0).rounded() / 100.0
            self.lockstepStallRisk = gl.isLockstepStallRisk
        } else {
            self.jitterMs = nil
            self.lockstepStallRisk = nil
        }
    }
}

/// Unauthenticated Timbuktu Pro `GetHostInfo` (`0x0023`/`0x0020`) metadata
/// (`docs/reverse-engineering/11-timbuktu.md`).
public struct RemoteHostTimbuktuInfo: Codable, Equatable, Sendable {
    public let hostName: String
    public let machineInfo: String
    public let platform: String
    public let protocolVersion: UInt16
    public let authMethod: String
    public let guestAllowed: Bool
    public let authRequired: Bool
    public let registeredUserAllowed: Bool
    public let advertisedServices: [String]

    public init(
        hostName: String,
        machineInfo: String,
        platform: String,
        protocolVersion: UInt16,
        authMethod: String,
        guestAllowed: Bool,
        authRequired: Bool,
        registeredUserAllowed: Bool,
        advertisedServices: [String] = []
    ) {
        self.hostName = hostName
        self.machineInfo = machineInfo
        self.platform = platform
        self.protocolVersion = protocolVersion
        self.authMethod = authMethod
        self.guestAllowed = guestAllowed
        self.authRequired = authRequired
        self.registeredUserAllowed = registeredUserAllowed
        self.advertisedServices = advertisedServices
    }

    public init(hostInfo: TimbuktuHostInfo) {
        self.hostName = hostInfo.hostName
        self.machineInfo = hostInfo.machineInfo
        switch hostInfo.hostPlatform {
        case .macintosh: self.platform = "Macintosh"
        case .windowsOrNonMac: self.platform = "Windows / Non-Mac"
        }
        self.protocolVersion = hostInfo.protocolVersion
        self.authMethod = "\(hostInfo.authMethod)"
        self.guestAllowed = hostInfo.guestAllowed
        self.authRequired = hostInfo.authRequired
        self.registeredUserAllowed = hostInfo.registeredUserAllowed

        // Derive service names from legacy port map if present, otherwise standard Timbuktu suite.
        var services: [String] = []
        if !hostInfo.legacyServicePorts.isEmpty {
            let sortedIDs = hostInfo.legacyServicePorts.keys.sorted()
            for rawID in sortedIDs {
                if let svc = TimbuktuServiceID(rawValue: rawID) {
                    services.append(svc.displayName)
                }
            }
        }
        if services.isEmpty {
            services = ["Observe", "Control", "Send", "Exchange"]
        }
        self.advertisedServices = services
    }
}

/// Linkable Classic Mac application discovered via PPC Toolbox `IPCListPorts` (`'LPRT'`/`'LRSP'`,
/// `docs/reverse-engineering/04-ppc-eppc.md`).
public struct RemoteHostPPCPort: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let creator: String?
    public let portType: String?
    public let authRequired: Bool

    public init(name: String, creator: String? = nil, portType: String? = nil, authRequired: Bool) {
        self.name = name
        self.creator = creator
        self.portType = portType
        self.authRequired = authRequired
    }

    public init(portInfo: PortInfoRec) {
        self.name = portInfo.port.name
        self.authRequired = portInfo.authRequired
        switch portInfo.port.kind {
        case .creatorAndType(let creator, let type):
            self.creator = creator.description
            self.portType = type.description
        case .string(let str):
            self.creator = nil
            self.portType = str
        case .pid(let pid):
            self.creator = nil
            self.portType = "pid:\(pid)"
        case .token(let tok):
            self.creator = nil
            self.portType = "token:\(tok)"
        case .raw(let sel, _):
            self.creator = nil
            self.portType = "selector:\(sel)"
        }
    }
}

/// Decoded PAP printer status (`docs/reverse-engineering/05-printers.md`).
public struct RemoteHostPAPInfo: Codable, Equatable, Sendable {
    public let printerType: String
    public let statusText: String
    public let isLaserWriter: Bool
    public let isBusy: Bool?
    public let hasFault: Bool
    public let faultDetails: [String]

    public init(
        printerType: String,
        statusText: String,
        isLaserWriter: Bool,
        isBusy: Bool? = nil,
        hasFault: Bool = false,
        faultDetails: [String] = []
    ) {
        self.printerType = printerType
        self.statusText = statusText
        self.isLaserWriter = isLaserWriter
        self.isBusy = isBusy
        self.hasFault = hasFault
        self.faultDetails = faultDetails
    }

    /// Decodes a raw `PAPStatusReply` according to the printer's NBP type.
    ///
    /// Verified driver-specific rules (`docs/reverse-engineering/05-printers.md`):
    /// - **`ImageWriter` / `LQ`:** 2-byte binary bitmask (`AppleTalk ImageWriter` v7.0.1
    ///   `PDEF 5` `FUN_0000137a`), NEVER ASCII text!
    ///   - Byte 0: `0x80` color ribbon, `0x40` sheet feeder, `0x20` out of paper,
    ///     `0x10` cover open, `0x08` offline, `0x04` paper jam.
    ///   - Byte 1: `0x80` busy.
    /// - **`DeskWriter`:** CR-terminated ASCII (`"status:idle\r"` / `"status:busy\r"`).
    /// - **`LaserWriter` / PostScript:** ASCII (`"status: idle"`, `"status: busy; ..."`,
    ///   `"status: PrinterError: ..."`).
    public static func decode(reply: PAPStatusReply, nbpType: String) -> RemoteHostPAPInfo {
        let lowerType = nbpType.lowercased()
        let isLW = lowerType == "laserwriter"

        if lowerType == "imagewriter" || lowerType == "lq" {
            return decodeImageWriterBitmask(raw: reply.rawStatus, nbpType: nbpType)
        }

        // Normalize CR/LF and trim whitespace without Foundation NSCharacterSet (WASI-safe).
        let cleaned = RemoteHostFormatting.normalizeSingleLine(reply.status)
        let lowerText = cleaned.lowercased()
        let isBusy: Bool?
        if lowerText.contains("busy") || lowerText.contains("printing") || lowerText.contains("processing") {
            isBusy = true
        } else if lowerText.contains("idle") || lowerText.contains("ready") {
            isBusy = false
        } else {
            isBusy = nil
        }
        let hasFault = lowerText.contains("error")
            || lowerText.contains("paper")
            || lowerText.contains("jam")
            || lowerText.contains("cover")
            || lowerText.contains("offline")
        let display = cleaned.isEmpty ? "Ready" : cleaned
        return RemoteHostPAPInfo(
            printerType: nbpType,
            statusText: display,
            isLaserWriter: isLW,
            isBusy: isBusy,
            hasFault: hasFault,
            faultDetails: hasFault ? [display] : []
        )
    }

    /// Decodes the authentic 2-byte ImageWriter II / LQ PAP binary status bitmask
    /// (`AppleTalk ImageWriter` v7.0.1 `PDEF 5` `FUN_0000137a`; `docs/reverse-engineering/05-printers.md`).
    public static func decodeImageWriterBitmask(raw: Data, nbpType: String = "ImageWriter") -> RemoteHostPAPInfo {
        guard raw.count >= 2 else {
            return RemoteHostPAPInfo(
                printerType: nbpType,
                statusText: raw.isEmpty ? "Unknown" : "Status (\(raw.count) B)",
                isLaserWriter: false
            )
        }
        let b0 = raw[raw.startIndex]
        let b1 = raw[raw.startIndex + 1]
        let isBusy = (b1 & ImageWriterStatusBitmask.busyBit) != 0
        let hasColorRibbon = (b0 & ImageWriterStatusBitmask.colorRibbonBit) != 0
        let hasSheetFeeder = (b0 & ImageWriterStatusBitmask.sheetFeederBit) != 0

        var faults: [String] = []
        if (b0 & ImageWriterStatusBitmask.outOfPaperBit) != 0 { faults.append("Out of Paper") }
        if (b0 & ImageWriterStatusBitmask.coverOpenBit) != 0 { faults.append("Cover Open") }
        if (b0 & ImageWriterStatusBitmask.offlineBit) != 0 { faults.append("Offline") }
        if (b0 & ImageWriterStatusBitmask.paperJamBit) != 0 { faults.append("Paper Jam") }

        var parts: [String] = []
        if !faults.isEmpty {
            parts.append(faults.joined(separator: ", "))
        } else {
            parts.append(isBusy ? "Busy" : "Idle")
        }
        var hw: [String] = []
        hw.append(hasColorRibbon ? "Color Ribbon" : "Black Ribbon")
        if hasSheetFeeder { hw.append("Sheet Feeder") }
        let status = "\(parts.joined(separator: " — ")) (\(hw.joined(separator: ", ")))"

        return RemoteHostPAPInfo(
            printerType: nbpType,
            statusText: status,
            isLaserWriter: false,
            isBusy: isBusy,
            hasFault: !faults.isEmpty,
            faultDetails: faults
        )
    }
}

/// Mounted volume metadata discovered via Finder Apple Events or ANA inventory.
public struct RemoteHostVolumeInfo: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let capacityBytes: UInt64?
    public let freeBytes: UInt64?
    public let isStartupDisk: Bool
    public let isLocal: Bool?
    public let isEjectable: Bool?

    public init(
        name: String,
        capacityBytes: UInt64? = nil,
        freeBytes: UInt64? = nil,
        isStartupDisk: Bool = false,
        isLocal: Bool? = nil,
        isEjectable: Bool? = nil
    ) {
        self.name = name
        self.capacityBytes = capacityBytes
        self.freeBytes = freeBytes
        self.isStartupDisk = isStartupDisk
        self.isLocal = isLocal
        self.isEjectable = isEjectable
    }

    /// Concise Classic Mac display string (e.g. `"Macintosh HD (4.0 GB, 1.8 GB free)"`).
    public var displaySummary: String {
        if let cap = capacityBytes, cap > 0 {
            let capStr = RemoteHostFormatting.formatBytes(cap)
            if let free = freeBytes {
                let freeStr = RemoteHostFormatting.formatBytes(free)
                return "\(name) (\(capStr), \(freeStr) free)"
            }
            return "\(name) (\(capStr))"
        }
        return name
    }
}

/// System & session details decoded from Apple Network Assistant / ARD
/// (`0x14`->`0x01` workstation status, `0x23 sub=9` display query, and optional `0x16` inventory).
public struct RemoteHostANAStatusInfo: Codable, Equatable, Sendable {
    public let computerName: String
    public let osVersion: String?
    public let osVersionBCD: UInt32
    public let clientVersion: String?
    public let currentUser: String?
    public let frontmostApp: String?
    public let frontmostCreator: String?
    public let activityLabel: String?
    public let idleSeconds: UInt32?
    public let isScreenLocked: Bool
    public let curtainMessage: String?
    public let macAddress: String?
    public let screenWidth: Int?
    public let screenHeight: Int?
    public let colorDepthBits: Int?
    public let isColorDisplay: Bool?
    public let machineModel: String?
    public let cpuDescription: String?
    public let ramMegabytes: UInt32?
    public let uptimeSeconds: UInt32?
    public let mountedVolumes: [String]
    public let runningApplications: [String]
    public let isDeepInventory: Bool

    public init(
        computerName: String = "",
        osVersion: String? = nil,
        osVersionBCD: UInt32 = 0,
        clientVersion: String? = nil,
        currentUser: String? = nil,
        frontmostApp: String? = nil,
        frontmostCreator: String? = nil,
        activityLabel: String? = nil,
        idleSeconds: UInt32? = nil,
        isScreenLocked: Bool = false,
        curtainMessage: String? = nil,
        macAddress: String? = nil,
        screenWidth: Int? = nil,
        screenHeight: Int? = nil,
        colorDepthBits: Int? = nil,
        isColorDisplay: Bool? = nil,
        machineModel: String? = nil,
        cpuDescription: String? = nil,
        ramMegabytes: UInt32? = nil,
        uptimeSeconds: UInt32? = nil,
        mountedVolumes: [String] = [],
        runningApplications: [String] = [],
        isDeepInventory: Bool = false
    ) {
        self.computerName = computerName
        self.osVersion = osVersion
        self.osVersionBCD = osVersionBCD
        self.clientVersion = clientVersion
        self.currentUser = currentUser
        self.frontmostApp = frontmostApp
        self.frontmostCreator = frontmostCreator
        self.activityLabel = activityLabel
        self.idleSeconds = idleSeconds
        self.isScreenLocked = isScreenLocked
        self.curtainMessage = curtainMessage
        self.macAddress = macAddress
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.colorDepthBits = colorDepthBits
        self.isColorDisplay = isColorDisplay
        self.machineModel = machineModel
        self.cpuDescription = cpuDescription
        self.ramMegabytes = ramMegabytes
        self.uptimeSeconds = uptimeSeconds
        self.mountedVolumes = mountedVolumes
        self.runningApplications = runningApplications
        self.isDeepInventory = isDeepInventory
    }

    /// Constructs passive ANA info from an unauthenticated `0x01` workstation status beacon
    /// and optional `0x23 sub=9` display query reply (`docs/reverse-engineering/01-ana-ard.md`).
    public init(status: ANAWorkstationStatus, screenInfo: ANAScreenShareControl? = nil) {
        self.computerName = status.computerName
        let osStr = status.formattedOSVersion
        self.osVersion = osStr.isEmpty ? nil : osStr
        self.osVersionBCD = status.osVersionBCD
        let clientStr = status.formattedClientVersion
        self.clientVersion = clientStr.isEmpty ? nil : clientStr
        self.currentUser = status.currentUser.isEmpty ? nil : status.currentUser
        self.frontmostApp = status.frontmostApplication.isEmpty ? nil : status.frontmostApplication
        self.frontmostCreator = status.frontmostCreator == 0 ? nil : Self.fourCCString(status.frontmostCreator)
        self.activityLabel = status.activity.description
        // `idleTicks` is measured in Classic Mac 60 Hz ticks (`01-ana-ard.md` §6.1 +0xCE..+0xD1).
        self.idleSeconds = status.idleTicks / 60
        self.isScreenLocked = status.isScreenLocked
        self.curtainMessage = nil
        let mac = status.formattedMACAddress
        self.macAddress = mac.isEmpty ? nil : mac
        if let screen = screenInfo, screen.bounds.width > 0, screen.bounds.height > 0 {
            self.screenWidth = screen.bounds.width
            self.screenHeight = screen.bounds.height
            self.colorDepthBits = screen.colorDepth > 0 ? Int(screen.colorDepth) : nil
            self.isColorDisplay = screen.isColor
        } else {
            self.screenWidth = nil
            self.screenHeight = nil
            self.colorDepthBits = nil
            self.isColorDisplay = nil
        }
        self.machineModel = nil
        self.cpuDescription = nil
        self.ramMegabytes = nil
        self.uptimeSeconds = nil
        self.mountedVolumes = []
        self.runningApplications = status.frontmostApplication.isEmpty ? [] : [status.frontmostApplication]
        self.isDeepInventory = false
    }

    /// Constructs ANA info from an authenticated `ANAInventoryReport` (`0x16` or synthesized
    /// `0x01` + `0x23 sub=9`), merging any existing passive fields (like `idleSeconds` or `activityLabel`).
    public init(inventory: ANAInventoryReport, merging existing: RemoteHostANAStatusInfo? = nil) {
        self.computerName = inventory.computerName.isEmpty ? (existing?.computerName ?? "") : inventory.computerName
        self.osVersion = inventory.osVersion.isEmpty ? existing?.osVersion : inventory.osVersion
        self.osVersionBCD = existing?.osVersionBCD ?? 0
        self.clientVersion = inventory.networkAssistantVersion.isEmpty ? existing?.clientVersion : inventory.networkAssistantVersion
        self.currentUser = inventory.currentUser.isEmpty ? existing?.currentUser : inventory.currentUser
        self.frontmostApp = inventory.frontmostApplication.isEmpty ? existing?.frontmostApp : inventory.frontmostApplication
        self.frontmostCreator = existing?.frontmostCreator
        self.activityLabel = existing?.activityLabel ?? (inventory.isScreenLocked ? "Screen Locked" : nil)
        self.idleSeconds = existing?.idleSeconds
        self.isScreenLocked = inventory.isScreenLocked
        self.curtainMessage = inventory.curtainMessage.isEmpty ? existing?.curtainMessage : inventory.curtainMessage
        self.macAddress = inventory.macAddress.isEmpty ? existing?.macAddress : inventory.macAddress
        self.screenWidth = inventory.screenWidth > 0 ? Int(inventory.screenWidth) : existing?.screenWidth
        self.screenHeight = inventory.screenHeight > 0 ? Int(inventory.screenHeight) : existing?.screenHeight
        self.colorDepthBits = inventory.colorDepthBits > 0 ? Int(inventory.colorDepthBits) : existing?.colorDepthBits
        self.isColorDisplay = existing?.isColorDisplay ?? (inventory.colorDepthBits > 1 ? true : nil)
        let model = Self.nonPlaceholder(inventory.machineModel)
        self.machineModel = model ?? existing?.machineModel
        let cpu = Self.nonPlaceholder(inventory.cpuDescription)
        self.cpuDescription = cpu ?? existing?.cpuDescription
        self.ramMegabytes = inventory.ramMegabytes > 0 ? inventory.ramMegabytes : existing?.ramMegabytes
        self.uptimeSeconds = inventory.uptimeSeconds > 0 ? inventory.uptimeSeconds : existing?.uptimeSeconds
        self.mountedVolumes = inventory.mountedVolumes.isEmpty ? (existing?.mountedVolumes ?? []) : inventory.mountedVolumes
        self.runningApplications = inventory.runningApplications.isEmpty ? (existing?.runningApplications ?? []) : inventory.runningApplications
        self.isDeepInventory = true
    }

    /// Formatted display geometry string (e.g. `"1024 × 768 (16-bit Color)"`).
    public var displaySummary: String? {
        guard let w = screenWidth, let h = screenHeight, w > 0, h > 0 else { return nil }
        if let depth = colorDepthBits, depth > 0 {
            let mode = (isColorDisplay == false || depth == 1) ? "Grayscale" : "Color"
            return "\(w) × \(h) (\(depth)-bit \(mode))"
        }
        return "\(w) × \(h)"
    }

    private static func nonPlaceholder(_ value: String) -> String? {
        let trimmed = RemoteHostFormatting.trimASCII(value)
        guard !trimmed.isEmpty, trimmed != "Unknown", trimmed != "—" else { return nil }
        return trimmed
    }

    private static func fourCCString(_ raw: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((raw >> 24) & 0xFF),
            UInt8((raw >> 16) & 0xFF),
            UInt8((raw >> 8) & 0xFF),
            UInt8(raw & 0xFF),
        ]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return String(decoding: bytes, as: UTF8.self)
        }
        return ""
    }
}

/// System details retrieved via authenticated Classic Mac OS `Finder` Apple Events
/// over Program Linking (`PPCToolBox` ADSP or `eppc://` TCP 3031; `docs/reverse-engineering/04-ppc-eppc.md`).
public struct RemoteHostFinderSystemInfo: Codable, Equatable, Sendable {
    public let finderVersion: String?
    public let startupDisk: String?
    public let mountedVolumes: [RemoteHostVolumeInfo]
    public let runningProcesses: [String]

    public init(
        finderVersion: String? = nil,
        startupDisk: String? = nil,
        mountedVolumes: [RemoteHostVolumeInfo] = [],
        runningProcesses: [String] = []
    ) {
        self.finderVersion = finderVersion
        self.startupDisk = startupDisk
        self.mountedVolumes = mountedVolumes
        self.runningProcesses = runningProcesses
    }
}

// MARK: - Finder Apple Event Descriptor Parser

/// Pure-Swift parser converting Classic Mac OS Finder `'aevt'`/`'ansr'` reply `AEDesc`
/// payloads into ``RemoteHostFinderSystemInfo`` values.
///
/// Verified against Apple `FinderRegistry.h` / `AppleScriptTermResolver.swift` and
/// `docs/reverse-engineering/04-ppc-eppc.md`:
/// - `'vers'` -> `'TEXT'` (Finder version string, e.g. `"9.2.2"` or `"8.6"`)
/// - `'pnam'` of `'sdsk'` -> `'TEXT'` (Startup disk name)
/// - `'pnam'` / `'capa'` / `'frsp'` / `'isrv'` / `'isej'` of every `'cdis'` -> `'list'` or scalar
/// - `'pnam'` of every `'prcs'` -> `'list'` of `'TEXT'` (running process names)
public enum FinderSystemInfoParser: Sendable {
    /// Extracts a single human-readable string from an Apple Event reply descriptor.
    public static func decodeString(_ desc: PPCToolbox.AEDesc?) -> String? {
        guard let desc else { return nil }
        switch desc {
        case .text(let s), .unicodeText(let s), .utf8Text(let s):
            let trimmed = RemoteHostFormatting.trimASCII(s)
            return trimmed.isEmpty ? nil : trimmed
        case .type(let cc), .enumerated(let cc), .keyword(let cc):
            return cc.description
        case .int16(let v): return "\(v)"
        case .int32(let v): return "\(v)"
        case .uint32(let v): return "\(v)"
        case .int64(let v): return "\(v)"
        case .uint64(let v): return "\(v)"
        default:
            return nil
        }
    }

    /// Extracts an ordered array of strings from a `'list'` or single-item scalar `PPCToolbox.AEDesc`.
    public static func decodeStringList(_ desc: PPCToolbox.AEDesc?) -> [String] {
        guard let desc else { return [] }
        switch desc {
        case .list(let items):
            return items.compactMap { decodeString($0) }
        default:
            if let single = decodeString(desc) {
                return [single]
            }
            return []
        }
    }

    /// Extracts an unsigned 64-bit byte count from an Apple Event numeric descriptor
    /// (`'long'`, `'magn'`, `'comp'`, `'ucom'`, `'doub'`, `'sing'`, `'shor'`).
    public static func decodeByteCount(_ desc: PPCToolbox.AEDesc?) -> UInt64? {
        guard let desc else { return nil }
        switch desc {
        case .uint64(let v): return v
        case .int64(let v): return v >= 0 ? UInt64(v) : nil
        case .uint32(let v): return UInt64(v)
        case .int32(let v): return v >= 0 ? UInt64(v) : nil
        case .int16(let v): return v >= 0 ? UInt64(v) : nil
        case .float64(let d): return (d.isFinite && d >= 0) ? UInt64(d) : nil
        case .float32(let f): return (f.isFinite && f >= 0) ? UInt64(f) : nil
        default: return nil
        }
    }

    /// Extracts an array of optional byte counts from a `'list'` or scalar `PPCToolbox.AEDesc`.
    public static func decodeByteCountList(_ desc: PPCToolbox.AEDesc?) -> [UInt64?] {
        guard let desc else { return [] }
        switch desc {
        case .list(let items):
            return items.map { decodeByteCount($0) }
        default:
            return [decodeByteCount(desc)]
        }
    }

    /// Extracts an array of optional booleans from a `'list'` or scalar `PPCToolbox.AEDesc`.
    public static func decodeBoolList(_ desc: PPCToolbox.AEDesc?) -> [Bool?] {
        guard let desc else { return [] }
        switch desc {
        case .list(let items):
            return items.map { decodeBool($0) }
        default:
            return [decodeBool(desc)]
        }
    }

    public static func decodeBool(_ desc: PPCToolbox.AEDesc?) -> Bool? {
        guard let desc else { return nil }
        switch desc {
        case .boolean(let b): return b
        case .int16(let v): return v != 0
        case .int32(let v): return v != 0
        default: return nil
        }
    }

    /// Combines parallel Finder `get data` reply descriptors for version, startup disk,
    /// mounted disks (`'cdis'`), and running processes (`'prcs'`) into ``RemoteHostFinderSystemInfo``.
    public static func build(
        versionDesc: PPCToolbox.AEDesc?,
        startupDiskDesc: PPCToolbox.AEDesc?,
        diskNamesDesc: PPCToolbox.AEDesc?,
        diskCapacitiesDesc: PPCToolbox.AEDesc? = nil,
        diskFreeSpacesDesc: PPCToolbox.AEDesc? = nil,
        diskLocalFlagsDesc: PPCToolbox.AEDesc? = nil,
        diskEjectableFlagsDesc: PPCToolbox.AEDesc? = nil,
        processNamesDesc: PPCToolbox.AEDesc?
    ) -> RemoteHostFinderSystemInfo {
        let rawVersion = decodeString(versionDesc)
        let formattedVersion: String? = rawVersion.map { v in
            let lower = v.lowercased()
            if lower.hasPrefix("mac os") || lower.hasPrefix("system") || lower.hasPrefix("finder") {
                return v
            }
            // Classic Mac OS Finder `vers` returns e.g. `"9.2.2"` or `"8.6"` or `"7.5.5"`.
            if v.hasPrefix("7.") || v.hasPrefix("6.") {
                return "System \(v)"
            }
            if v.hasPrefix("8.") || v.hasPrefix("9.") {
                return "Mac OS \(v)"
            }
            return "Finder \(v)"
        }
        let startup = decodeString(startupDiskDesc)
        let names = decodeStringList(diskNamesDesc)
        let caps = decodeByteCountList(diskCapacitiesDesc)
        let frees = decodeByteCountList(diskFreeSpacesDesc)
        let locals = decodeBoolList(diskLocalFlagsDesc)
        let ejectables = decodeBoolList(diskEjectableFlagsDesc)

        var volumes: [RemoteHostVolumeInfo] = []
        volumes.reserveCapacity(names.count)
        for (i, name) in names.enumerated() {
            let isStartup = startup.map { $0.lowercased() == name.lowercased() } ?? false
            volumes.append(RemoteHostVolumeInfo(
                name: name,
                capacityBytes: i < caps.count ? caps[i] : nil,
                freeBytes: i < frees.count ? frees[i] : nil,
                isStartupDisk: isStartup,
                isLocal: i < locals.count ? locals[i] : nil,
                isEjectable: i < ejectables.count ? ejectables[i] : nil
            ))
        }

        let procs = decodeStringList(processNamesDesc)
        return RemoteHostFinderSystemInfo(
            finderVersion: formattedVersion,
            startupDisk: startup,
            mountedVolumes: volumes,
            runningProcesses: procs
        )
    }

    /// Formats a Classic Mac OS Finder object specifier for `every <classCode>` (`'all '` ordinal).
    public static func everyElementSpecifier(desiredClass: AEFourCC) -> AEObjectSpecifier {
        AEObjectSpecifier(
            desiredClass: desiredClass,
            container: .null,
            keyForm: AEConstants.formAbsolutePosition,
            keyData: .raw(type: AEConstants.typeAbsoluteOrdinal, data: AEConstants.ordinalAll.data)
        )
    }
}

// MARK: - Unified Remote Host Info Aggregate

/// Unified progressive Remote Computer / Printer Get Info snapshot aggregating passive
/// and authenticated probes across NBP, AARP, MacIP, AEP, AFP, Timbuktu, PPC, PAP, ANA,
/// and Classic Finder Apple Events.
public struct RemoteHostInfo: Codable, Equatable, Sendable {
    // Identity & Network
    public var id: String
    public var title: String
    public var zone: String
    public var fabricLabel: String
    public var interfaceName: String?
    public var appleTalkNetwork: UInt16?
    public var appleTalkNode: UInt8?
    public var tcpHost: String?
    public var tcpPort: UInt16?
    public var macAddress: String?
    public var macVendor: String?
    public var macIPAddress: String?
    public var hopCount: Int?
    public var peerLatencyMs: Int?
    public var isRelayed: Bool
    public var isDedicatedPrinter: Bool
    public var ping: RemoteHostPingInfo?

    // Seed metadata (from Network Map / Chooser before live probes finish)
    public var seedMachineType: String?
    public var seedOSVersion: String?
    public var seedAFPVersions: [String]
    public var seedSupportedUAMs: [String]

    // Discovered Services & Live Protocol Results
    public var nbpEntities: [RemoteHostNBPEntity]
    public var afp: AFPServerProbeResult?
    public var timbuktu: RemoteHostTimbuktuInfo?
    public var ppcPorts: [RemoteHostPPCPort]
    public var pap: RemoteHostPAPInfo?

    // Deep / System & Software
    public var ana: RemoteHostANAStatusInfo?
    public var finder: RemoteHostFinderSystemInfo?

    // Progressive probe tracking
    public var stage: RemoteHostProbeStage
    public var sourceStatus: [String: RemoteHostProbeOutcome]
    public var lastError: String?

    public init(
        id: String,
        title: String,
        zone: String = "*",
        fabricLabel: String = "EtherTalk",
        interfaceName: String? = nil,
        appleTalkNetwork: UInt16? = nil,
        appleTalkNode: UInt8? = nil,
        tcpHost: String? = nil,
        tcpPort: UInt16? = nil,
        macAddress: String? = nil,
        macVendor: String? = nil,
        macIPAddress: String? = nil,
        hopCount: Int? = nil,
        peerLatencyMs: Int? = nil,
        isRelayed: Bool = false,
        isDedicatedPrinter: Bool = false,
        ping: RemoteHostPingInfo? = nil,
        seedMachineType: String? = nil,
        seedOSVersion: String? = nil,
        seedAFPVersions: [String] = [],
        seedSupportedUAMs: [String] = [],
        nbpEntities: [RemoteHostNBPEntity] = [],
        afp: AFPServerProbeResult? = nil,
        timbuktu: RemoteHostTimbuktuInfo? = nil,
        ppcPorts: [RemoteHostPPCPort] = [],
        pap: RemoteHostPAPInfo? = nil,
        ana: RemoteHostANAStatusInfo? = nil,
        finder: RemoteHostFinderSystemInfo? = nil,
        stage: RemoteHostProbeStage = .idle,
        sourceStatus: [String: RemoteHostProbeOutcome] = [:],
        lastError: String? = nil
    ) {
        self.id = id
        self.title = title
        self.zone = zone
        self.fabricLabel = fabricLabel
        self.interfaceName = interfaceName
        self.appleTalkNetwork = appleTalkNetwork
        self.appleTalkNode = appleTalkNode
        self.tcpHost = tcpHost
        self.tcpPort = tcpPort
        self.macAddress = macAddress
        self.macVendor = macVendor ?? macAddress.flatMap { OUIVendorLookup.vendor(forMAC: $0) }
        self.macIPAddress = macIPAddress
        self.hopCount = hopCount
        self.peerLatencyMs = peerLatencyMs
        self.isRelayed = isRelayed
        self.isDedicatedPrinter = isDedicatedPrinter
        self.ping = ping
        self.seedMachineType = seedMachineType
        self.seedOSVersion = seedOSVersion
        self.seedAFPVersions = seedAFPVersions
        self.seedSupportedUAMs = seedSupportedUAMs
        self.nbpEntities = nbpEntities
        self.afp = afp
        self.timbuktu = timbuktu
        self.ppcPorts = ppcPorts
        self.pap = pap
        self.ana = ana
        self.finder = finder
        self.stage = stage
        self.sourceStatus = sourceStatus
        self.lastError = lastError
    }

    // MARK: - Aggregated Best-Available Properties

    /// Formatted AppleTalk `net.node` address when available.
    public var appleTalkAddressString: String? {
        guard let net = appleTalkNetwork, let node = appleTalkNode else { return nil }
        return "\(net).\(node)"
    }

    /// Best resolved Ethernet MAC address (AARP preferred, falling back to ANA `0x01` beacon).
    public var bestMACAddress: String? {
        if let mac = macAddress, !mac.isEmpty { return mac }
        if let mac = ana?.macAddress, !mac.isEmpty { return mac }
        return nil
    }

    /// IEEE OUI vendor name for ``bestMACAddress``.
    public var bestMACVendor: String? {
        if let v = macVendor, !v.isEmpty { return v }
        if let mac = bestMACAddress {
            return OUIVendorLookup.vendor(forMAC: mac)
        }
        return nil
    }

    /// Formatted MAC address + vendor hint (`"08:00:07:12:34:56 (Apple)"`).
    public var formattedMACWithVendor: String? {
        guard let mac = bestMACAddress else { return nil }
        return OUIVendorLookup.formattedMACWithVendor(mac)
    }

    /// Best resolved machine type / hardware model across ANA, AFP, Timbuktu, and seed hints.
    public var bestMachineType: String? {
        let candidates: [String?] = [
            ana?.machineModel,
            afp?.machineType,
            timbuktu?.machineInfo,
            seedMachineType,
        ]
        for cand in candidates {
            if let value = cand {
                let trimmed = RemoteHostFormatting.trimASCII(value)
                if !trimmed.isEmpty && trimmed != "Unknown" && trimmed != "—" {
                    return trimmed
                }
            }
        }
        return nil
    }

    /// Best resolved OS version across ANA (`Gestalt('sysv')`), Finder AE (`'vers'`), and seed hints.
    public var bestOSVersion: String? {
        let candidates: [String?] = [
            ana?.osVersion,
            finder?.finderVersion,
            seedOSVersion,
        ]
        for cand in candidates {
            if let value = cand {
                let trimmed = RemoteHostFormatting.trimASCII(value)
                if !trimmed.isEmpty && trimmed != "Unknown" && trimmed != "—" {
                    return trimmed
                }
            }
        }
        return nil
    }

    /// Best advertised AFP versions (live AFP probe preferred, falling back to seed list).
    public var bestAFPVersions: [String] {
        if let live = afp?.afpVersions, !live.isEmpty { return live }
        return seedAFPVersions
    }

    /// Best advertised AFP UAM list (live AFP probe preferred, falling back to seed list).
    public var bestSupportedUAMs: [String] {
        if let live = afp?.supportedUAMs, !live.isEmpty { return live }
        return seedSupportedUAMs
    }

    /// Deduplicated IPv4/IPv6/DNS addresses from TCP host, AFP `FPGetSrvrInfo`, and MacIP lease.
    public var bestIPAddresses: [String] {
        var result: [String] = []
        var seen = Set<String>()
        func add(_ addr: String?) {
            guard let addr else { return }
            let trimmed = RemoteHostFormatting.trimASCII(addr)
            guard !trimmed.isEmpty else { return }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        if let tcp = tcpHost, !tcp.isEmpty {
            if let port = tcpPort, port != 548 {
                add("\(tcp):\(port)")
            } else {
                add(tcp)
            }
        }
        if let afpAddrs = afp?.tcpAddresses {
            for addr in afpAddrs { add(addr) }
        }
        add(macIPAddress)
        return result
    }

    /// Best list of running applications across Finder AE, ANA inventory, and PPC `IPCListPorts`.
    public var bestRunningApps: [String] {
        if let procs = finder?.runningProcesses, !procs.isEmpty {
            return procs
        }
        if let anaApps = ana?.runningApplications, !anaApps.isEmpty {
            return anaApps
        }
        if !ppcPorts.isEmpty {
            return ppcPorts.map(\.name)
        }
        if let front = ana?.frontmostApp, !front.isEmpty {
            return [front]
        }
        return []
    }

    /// Best list of mounted volumes across Finder AE (with capacity/free space) and ANA inventory.
    public var bestMountedVolumes: [RemoteHostVolumeInfo] {
        if let finderVols = finder?.mountedVolumes, !finderVols.isEmpty {
            return finderVols
        }
        if let anaVols = ana?.mountedVolumes, !anaVols.isEmpty {
            return anaVols.map { RemoteHostVolumeInfo(name: $0) }
        }
        return []
    }

    /// Meaningful Classic Mac Get Info header subtitle (never filler text).
    public var meaningfulHeaderSubtitle: String? {
        if isDedicatedPrinter {
            if let pType = pap?.printerType, !pType.isEmpty {
                return "\(pType) Printer"
            }
            return "AppleTalk Printer"
        }
        let model = bestMachineType
        let os = bestOSVersion
        if let model, let os {
            return "\(model), \(os)"
        }
        return os ?? model
    }

    /// Whether any System & Software data is populated.
    public var hasSystemAndSoftwareInfo: Bool {
        bestOSVersion != nil
            || bestMachineType != nil
            || ana != nil
            || finder != nil
            || !ppcPorts.isEmpty
            || timbuktu?.machineInfo.isEmpty == false
    }

    /// True while passive or deep probing is actively running.
    public var isProbing: Bool {
        stage == .probingPassive || stage == .probingDeep
    }

    /// True when ANA (`MLS 2.0`) or Program Linking (`PPCToolBox`) is present and authenticated
    /// deep system info has not yet been collected.
    public var canRunDeepProbe: Bool {
        guard !isDedicatedPrinter else { return false }
        let hasANA = ana != nil || nbpEntities.contains { $0.type.lowercased() == "mls 2.0" }
        let hasPPC = !ppcPorts.isEmpty || nbpEntities.contains { $0.type.lowercased() == "ppctoolbox" }
        return hasANA || hasPPC
    }

    /// Formats a clean, structured plain-text summary for Copy Info and `aft talk info`.
    public func formattedPlainTextSummary() -> String {
        var lines: [String] = []
        if let sub = meaningfulHeaderSubtitle {
            lines.append("\(title) — \(sub)")
        } else {
            lines.append(title)
        }
        lines.append("")

        // Identity & Network
        lines.append("Identity & Network")
        lines.append("  Transport: \(fabricLabel)")
        if let at = appleTalkAddressString {
            lines.append("  AppleTalk: \(at)")
        }
        if let macLine = formattedMACWithVendor {
            lines.append("  Ethernet MAC: \(macLine)")
        }
        if let tcp = tcpHost, !tcp.isEmpty {
            let portPart = (tcpPort != nil && tcpPort != 548) ? ":\(tcpPort!)" : ":548"
            lines.append("  TCP/IP: \(tcp)\(portPart)")
        }
        if let afpAddrs = afp?.tcpAddresses, !afpAddrs.isEmpty {
            lines.append("  Advertised IPs: \(afpAddrs.joined(separator: ", "))")
        }
        if let ip = macIPAddress, !ip.isEmpty {
            lines.append("  MacIP Lease: \(ip)")
        }
        if !zone.isEmpty && zone != "*" {
            lines.append("  Zone: \(zone)")
        }
        if let iface = interfaceName, !iface.isEmpty {
            lines.append("  Interface: \(iface)")
        }
        if let hops = hopCount {
            lines.append("  Distance: \(hops == 1 ? "1 hop" : "\(hops) hops")")
        }
        if let ms = peerLatencyMs {
            lines.append("  Peer Latency: \(ms) ms (\(isRelayed ? "Relayed" : "Direct"))")
        }
        if let ping {
            lines.append("  Ping (AEP Echo): \(ping.summaryText)")
        }

        // Services & Capabilities
        var serviceLines: [String] = []
        if let afp {
            var details: [String] = []
            if !afp.afpVersions.isEmpty { details.append(afp.afpVersions.joined(separator: ", ")) }
            if !afp.supportedUAMs.isEmpty { details.append("UAMs: \(afp.supportedUAMs.joined(separator: ", "))") }
            var caps: [String] = []
            if afp.supportsTCP { caps.append("TCP/IP") }
            if afp.supportsUTF8ServerName { caps.append("UTF-8") }
            if afp.supportsChangePassword { caps.append("Change Password") }
            if afp.supportsServerMessages { caps.append("Messages") }
            if afp.supportsReconnect { caps.append("Reconnect") }
            if !caps.isEmpty { details.append("Flags: \(caps.joined(separator: ", "))") }
            serviceLines.append("  AFP File Sharing: \(details.isEmpty ? "Enabled" : details.joined(separator: ", "))")
        } else if !seedAFPVersions.isEmpty || !seedSupportedUAMs.isEmpty {
            let vStr = seedAFPVersions.joined(separator: ", ")
            serviceLines.append("  AFP File Sharing: \(vStr.isEmpty ? "Enabled" : vStr)")
        }
        if let tb = timbuktu {
            var details: [String] = [tb.platform]
            if !tb.machineInfo.isEmpty { details.append(tb.machineInfo) }
            details.append(tb.guestAllowed ? "Guest Allowed" : "Auth: \(tb.authMethod)")
            serviceLines.append("  Timbuktu Pro: \(details.joined(separator: ", "))")
        }
        if !ppcPorts.isEmpty {
            let names = ppcPorts.map(\.name).joined(separator: ", ")
            serviceLines.append("  Program Linking (PPC): \(ppcPorts.count) app\(ppcPorts.count == 1 ? "" : "s") (\(names))")
        }
        if let pap {
            serviceLines.append("  PAP Printing (\(pap.printerType)): \(pap.statusText)")
        }
        if !nbpEntities.isEmpty {
            let formatted = nbpEntities.map { "\($0.type) (\($0.addressString))" }
            serviceLines.append("  NBP Entities: \(formatted.joined(separator: ", "))")
        }
        if !serviceLines.isEmpty {
            lines.append("")
            lines.append("Services & Capabilities")
            lines.append(contentsOf: serviceLines)
        }

        // System & Software
        var sysLines: [String] = []
        if let os = bestOSVersion { sysLines.append("  OS Version: \(os)") }
        if let model = bestMachineType { sysLines.append("  Machine: \(model)") }
        if let cpu = ana?.cpuDescription, !cpu.isEmpty { sysLines.append("  Processor: \(cpu)") }
        if let ram = ana?.ramMegabytes, ram > 0 { sysLines.append("  Memory: \(ram) MB") }
        if let disp = ana?.displaySummary { sysLines.append("  Display: \(disp)") }
        if let user = ana?.currentUser, !user.isEmpty { sysLines.append("  Current User: \(user)") }
        if let front = ana?.frontmostApp, !front.isEmpty { sysLines.append("  Frontmost App: \(front)") }
        if let idle = ana?.idleSeconds {
            sysLines.append("  Idle Time: \(RemoteHostFormatting.formatDuration(seconds: idle))")
        }
        if let ana {
            if ana.isScreenLocked {
                let msg = (ana.curtainMessage?.isEmpty == false) ? " (\(ana.curtainMessage!))" : ""
                sysLines.append("  Screen Lock: Locked\(msg)")
            } else if ana.activityLabel != nil {
                sysLines.append("  Activity: \(ana.activityLabel!)")
            }
            if let ver = ana.clientVersion, !ver.isEmpty {
                sysLines.append("  ANA / ARD Client: \(ver)")
            }
        }
        if let startup = finder?.startupDisk, !startup.isEmpty {
            sysLines.append("  Startup Disk: \(startup)")
        }
        let vols = bestMountedVolumes
        if !vols.isEmpty {
            sysLines.append("  Mounted Volumes: \(vols.map(\.displaySummary).joined(separator: ", "))")
        }
        let apps = bestRunningApps
        if !apps.isEmpty {
            sysLines.append("  Running Apps: \(apps.joined(separator: ", "))")
        }
        if !sysLines.isEmpty {
            lines.append("")
            lines.append("System & Software")
            lines.append(contentsOf: sysLines)
        }

        return lines.joined(separator: "\n")
    }
}

// MARK: - WASI-Safe Pure Formatting Helpers

/// Foundation-free, WASI-safe string & size formatting helpers used by `RemoteHostInfoModel`.
public enum RemoteHostFormatting: Sendable {
    /// Trims leading and trailing ASCII whitespace (` `, `\t`, `\r`, `\n`).
    public static func trimASCII(_ text: String) -> String {
        var scalars = text.unicodeScalars[...]
        while let first = scalars.first, first == " " || first == "\t" || first == "\r" || first == "\n" {
            scalars.removeFirst()
        }
        while let last = scalars.last, last == " " || last == "\t" || last == "\r" || last == "\n" {
            scalars.removeLast()
        }
        return String(scalars)
    }

    /// Replaces CR/LF characters with spaces and collapses duplicate spaces.
    public static func normalizeSingleLine(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var lastWasSpace = true
        for scalar in text.unicodeScalars {
            if scalar == "\r" || scalar == "\n" || scalar == "\t" || scalar == " " {
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
            } else {
                out.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        return trimASCII(out)
    }

    /// Formats a non-negative `Double` to 1 decimal place without `String(format:)`.
    public static func formatOneDecimal(_ value: Double) -> String {
        guard value.isFinite else { return "0.0" }
        let tenths = Int64((value * 10.0).rounded())
        let absTenths = tenths < 0 ? -tenths : tenths
        let whole = absTenths / 10
        let frac = absTenths % 10
        return tenths < 0 ? "-\(whole).\(frac)" : "\(whole).\(frac)"
    }

    /// Formats a byte count into Classic Mac style KB / MB / GB strings (32-bit `Int` safe).
    public static func formatBytes(_ bytes: UInt64) -> String {
        let kb: Double = 1024.0
        let mb = kb * 1024.0
        let gb = mb * 1024.0
        let d = Double(bytes)
        if d >= gb {
            return "\(formatOneDecimal(d / gb)) GB"
        } else if d >= mb {
            return "\(formatOneDecimal(d / mb)) MB"
        } else if d >= kb {
            return "\(formatOneDecimal(d / kb)) KB"
        }
        return "\(bytes) bytes"
    }

    /// Formats an elapsed idle or uptime duration in seconds into concise human text.
    public static func formatDuration(seconds: UInt32) -> String {
        if seconds < 5 { return "Active now" }
        if seconds < 60 { return "\(seconds)s" }
        let mins = seconds / 60
        let secs = seconds % 60
        if mins < 60 {
            return secs > 0 ? "\(mins)m \(secs)s" : "\(mins)m"
        }
        let hours = mins / 60
        let remMins = mins % 60
        if hours < 24 {
            return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
    }
}
