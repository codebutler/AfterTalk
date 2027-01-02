// ANAWire+Admin.swift
// AppleNetworkAssistant
//
// Wire format of discovery (`0x15` → `0x06`), workstation status (`0x14` → `0x01`), reports and
// administration commands.
// Sources and binary offsets: see `ANAWire.swift` and `docs/specs/appletalk/Apple_Network_Assistant_Protocol.md`.

public import Foundation
import AppleTalkCore
import Utilities

// MARK: - Unauthenticated Discovery (`0x15` → `0x06`) & Status Beacon (`0x14` → `0x01`)

/// Authentic `0x06` IP Discovery Poll reply (`42` bytes = `0x2A`; `ARD Agent` `FUN_0000e7a8 @ 0x0000e7a8`).
public struct ANADiscoveryReply: Sendable, Equatable {
    /// Reply format tag (`0x0001`).
    public let versionTag: UInt16
    /// Agent IPv4 address (`UInt32` BE).
    public let ipv4Address: UInt32
    /// Agent IPv4 subnet mask (`UInt32` BE).
    public let subnetMask: UInt32
    /// Workstation computer name (Pascal `Str31`).
    public let computerName: String

    public init(
        versionTag: UInt16 = 1,
        ipv4Address: UInt32,
        subnetMask: UInt32 = 0xFFFF_FF00,
        computerName: String
    ) {
        self.versionTag = versionTag
        self.ipv4Address = ipv4Address
        self.subnetMask = subnetMask
        self.computerName = computerName
    }

    /// Dotted-quad IPv4 string.
    public var ipString: String { ANANetAddress.formatIPv4(ipv4Address) }
}

/// Authentic workstation activity codes reported at offset `+36..+37` of opcode `0x01`
/// (`ARD Agent` `FUN_000072fc @ 0x000072fc`).
public struct ANAMachineActivity: RawRepresentable, Sendable, Equatable, Hashable, CustomStringConvertible {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    public static let idle = ANAMachineActivity(rawValue: 1)
    public static let applicationActive = ANAMachineActivity(rawValue: 2)
    public static let observedOrControlled = ANAMachineActivity(rawValue: 6)
    public static let receivingSharedScreen = ANAMachineActivity(rawValue: 8)
    public static let finder = ANAMachineActivity(rawValue: 10)
    public static let screenLocked = ANAMachineActivity(rawValue: 13) // 0x0D
    public static let emptyTrash = ANAMachineActivity(rawValue: 14)   // 0x0E
    public static let runningReport = ANAMachineActivity(rawValue: 15) // 0x0F
    public static let deletingItems = ANAMachineActivity(rawValue: 16) // 0x10
    public static let copyingFiles = ANAMachineActivity(rawValue: 17)  // 0x11
    public static let textChat = ANAMachineActivity(rawValue: 18)      // 0x12
    public static let scheduledTask = ANAMachineActivity(rawValue: 21) // 0x15
    public static let installingSoftware = ANAMachineActivity(rawValue: 22) // 0x16
    public static let installingPackage = ANAMachineActivity(rawValue: 23) // 0x17
    public static let verifyingDisk = ANAMachineActivity(rawValue: 25) // 0x19

    public var description: String {
        switch self {
        case .idle: return "Available"
        case .applicationActive: return "Active"
        case .observedOrControlled: return "Observing"
        case .receivingSharedScreen: return "Shared Screen"
        case .finder: return "Finder"
        case .screenLocked: return "Screen Locked"
        case .emptyTrash: return "Emptying Trash"
        case .runningReport: return "Generating Report"
        case .deletingItems: return "Deleting Items"
        case .copyingFiles: return "Copying Files"
        case .textChat: return "Text Chat"
        case .scheduledTask: return "Scheduled Task"
        case .installingSoftware, .installingPackage: return "Installing"
        case .verifyingDisk: return "Verifying Disk"
        default: return "Activity \(rawValue)"
        }
    }
}

/// Authentic `0x01` Workstation Status Beacon (`226` bytes = `0xE2`; response to `0x14`,
/// verified in `ARD Agent` `FUN_000072fc @ 0x000072fc`).
public struct ANAWorkstationStatus: Sendable, Equatable {
    /// Struct version tag at `+0..+1` (`0x002E` = 46).
    public let structVersion: UInt16
    /// Current workstation activity code at `+36..+37`.
    public let activity: ANAMachineActivity
    /// Frontmost application display name (Pascal `Str31` at `+40..+71`).
    public let frontmostApplication: String
    /// Frontmost application 4-byte Mac creator OSType (`+72..+75`, e.g. `'MACS'`).
    public let frontmostCreator: UInt32
    /// Whether the workstation user requested administrator attention (`+76`).
    public let attentionRequested: Bool
    /// Whether the local admin application is running / workstation is busy (`+77`).
    public let isBusy: Bool
    /// Last status/error code (`+78..+79`; `0x0012` if requester is unauthenticated).
    public let lastError: Int16
    /// Active peer `NetAddress` (observer/sharer/chat peer, `+80..+89`).
    public let activePeer: ANANetAddress
    /// Logged-in username / owner name (Pascal `Str31` at `+90..+121`).
    public let currentUser: String
    /// Workstation computer name (Pascal `Str31` at `+122..+153`).
    public let computerName: String
    /// Workstation AppleTalk zone or info field (Pascal `Str31` at `+154..+185`).
    public let zoneName: String
    /// Granted `naprivs` bitmask (`+186..+189`).
    public let privileges: ANAPrivileges
    /// Status flags byte (`+191`: bit 1 = other admin active, bit 3 = screen sharing active, bit 5 = `0x20`).
    public let statusFlags: UInt8
    /// Echoed admin requester `NetAddress` (`+196..+205`).
    public let adminAddress: ANANetAddress
    /// Idle ticks since last user input (`+206..+209`).
    public let idleTicks: UInt32
    /// Client `vers 1` packed BCD version (`+210..+213`, e.g. `0x04038000` for 4.0.3).
    public let clientVersion: UInt32
    /// 6-byte Ethernet MAC address (`+216..+221`).
    public let macAddress: [UInt8]
    /// OS version from `Gestalt('sysv')` (`+222..+225`, e.g. `0x00000922` for Mac OS 9.2.2, `0x00001028` for OS X 10.2.8).
    public let osVersionBCD: UInt32

    public init(
        structVersion: UInt16 = 0x002E,
        activity: ANAMachineActivity = .finder,
        frontmostApplication: String = "Finder",
        frontmostCreator: UInt32 = 0x4D41_4353, // 'MACS'
        attentionRequested: Bool = false,
        isBusy: Bool = false,
        lastError: Int16 = 0,
        activePeer: ANANetAddress = .empty,
        currentUser: String = "",
        computerName: String = "",
        zoneName: String = "*",
        privileges: ANAPrivileges = .allAdmin,
        statusFlags: UInt8 = 0,
        adminAddress: ANANetAddress = .empty,
        idleTicks: UInt32 = 0,
        clientVersion: UInt32 = 0x0403_8000,
        macAddress: [UInt8] = [0, 0, 0, 0, 0, 0],
        osVersionBCD: UInt32 = 0x0000_0922
    ) {
        self.structVersion = structVersion
        self.activity = activity
        self.frontmostApplication = frontmostApplication
        self.frontmostCreator = frontmostCreator
        self.attentionRequested = attentionRequested
        self.isBusy = isBusy
        self.lastError = lastError
        self.activePeer = activePeer
        self.currentUser = currentUser
        self.computerName = computerName
        self.zoneName = zoneName
        self.privileges = privileges
        self.statusFlags = statusFlags
        self.adminAddress = adminAddress
        self.idleTicks = idleTicks
        self.clientVersion = clientVersion
        self.macAddress = macAddress
        self.osVersionBCD = osVersionBCD
    }

    /// Whether the workstation screen is currently locked (activity `0x0D`).
    public var isScreenLocked: Bool { activity == .screenLocked }

    /// Format `Gestalt('sysv')` BCD value (e.g. `0x0922` -> `"Mac OS 9.2.2"`, `0x1028` -> `"Mac OS X 10.2.8"`).
    public var formattedOSVersion: String {
        Self.formatGestaltOSVersion(osVersionBCD)
    }

    /// Format a Classic Mac `vers 1` packed BCD version (e.g. `0x04038000` -> `"4.0.3"`).
    public var formattedClientVersion: String {
        let major = (clientVersion >> 24) & 0xFF
        let minorBug = (clientVersion >> 16) & 0xFF
        let minor = (minorBug >> 4) & 0x0F
        let bug = minorBug & 0x0F
        let majorBCD = ((major >> 4) * 10) + (major & 0x0F)
        guard majorBCD > 0 else { return "NetCommander" }
        return bug == 0 ? "\(majorBCD).\(minor)" : "\(majorBCD).\(minor).\(bug)"
    }

    /// Format a 6-byte Ethernet MAC address as colon-separated uppercase hex.
    public var formattedMACAddress: String {
        guard macAddress.count == 6, macAddress.contains(where: { $0 != 0 }) else { return "" }
        return macAddress.map { $0.hex(2) }.joined(separator: ":")
    }

    /// Decode a `Gestalt('sysv')` BCD version into a human-readable Mac OS version string.
    public static func formatGestaltOSVersion(_ sysv: UInt32) -> String {
        guard sysv != 0 else { return "Classic Mac OS" }
        let majorHi = (sysv >> 12) & 0x0F
        let majorLo = (sysv >> 8) & 0x0F
        let minor = (sysv >> 4) & 0x0F
        let bug = sysv & 0x0F
        let major = majorHi * 10 + majorLo
        let prefix = major >= 10 ? "Mac OS X" : "Mac OS"
        return bug == 0 ? "\(prefix) \(major).\(minor)" : "\(prefix) \(major).\(minor).\(bug)"
    }
}

// MARK: - Inventory & Admin Command Models

/// What a workstation reports about itself: its `0x01` status, `0x17` System Information and
/// `0x3A` Hard Disk report. An empty string, an empty list or 0 means the workstation did not say.
/// No report has the Mac's model, its running applications or how long it has been on, so
/// ``machineModel`` is filled in only for the desktop app's demo Macs.
public struct ANAInventoryReport: Sendable, Equatable {
    public let computerName: String
    public let machineModel: String
    public let cpuDescription: String
    public let ramMegabytes: UInt32
    public let osVersion: String
    public let networkAssistantVersion: String
    public let appleTalkAddress: String
    public let ipAddress: String
    public let macAddress: String
    public let screenWidth: UInt16
    public let screenHeight: UInt16
    public let colorDepthBits: UInt16
    public let frontmostApplication: String
    public let mountedVolumes: [String]
    public let isScreenLocked: Bool
    public let curtainMessage: String
    public let currentUser: String

    public init(
        computerName: String,
        machineModel: String = "Power Macintosh",
        cpuDescription: String = "PowerPC",
        ramMegabytes: UInt32 = 128,
        osVersion: String = "Mac OS 9.2.2",
        networkAssistantVersion: String = "Network Assistant Client 4.0.3",
        appleTalkAddress: String = "",
        ipAddress: String = "",
        macAddress: String = "",
        screenWidth: UInt16 = 640,
        screenHeight: UInt16 = 480,
        colorDepthBits: UInt16 = 16,
        frontmostApplication: String = "Finder",
        mountedVolumes: [String] = ["Macintosh HD"],
        isScreenLocked: Bool = false,
        curtainMessage: String = "",
        currentUser: String = ""
    ) {
        self.computerName = computerName
        self.machineModel = machineModel
        self.cpuDescription = cpuDescription
        self.ramMegabytes = ramMegabytes
        self.osVersion = osVersion
        self.networkAssistantVersion = networkAssistantVersion
        self.appleTalkAddress = appleTalkAddress
        self.ipAddress = ipAddress
        self.macAddress = macAddress
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.colorDepthBits = colorDepthBits
        self.frontmostApplication = frontmostApplication
        self.mountedVolumes = mountedVolumes
        self.isScreenLocked = isScreenLocked
        self.curtainMessage = curtainMessage
        self.currentUser = currentUser
    }

    /// Combine what a workstation sent. Only its `0x01` status is always available.
    public init(
        status: ANAWorkstationStatus,
        system: ANASystemInformation? = nil,
        volumes: [ANAVolumeInformation] = [],
        screenInfo: ANAScreenShareControl? = nil,
        endpoint: ANAClientEndpoint? = nil
    ) {
        // One `switch`: reading `appleTalkAddress` and `udpEndpoint` one after the other makes
        // Swift 6.3.3, the compiler of Xcode 26.6, crash in release builds.
        let appleTalkAddress: String
        let ipAddress: String
        switch endpoint?.transportAddress {
        case .appleTalk(let address)?:
            appleTalkAddress = "\(address.network).\(address.node).\(address.socket)"
            ipAddress = ""
        case .udp(let host, _)?:
            appleTalkAddress = ""
            ipAddress = host
        case nil:
            appleTalkAddress = ""
            ipAddress = ""
        }
        // Classic clients send a 222-byte status, which ends before the system version.
        let osVersionBCD = status.osVersionBCD != 0 ? status.osVersionBCD : UInt32(system?.systemVersion ?? 0)
        self.init(
            computerName: status.computerName.isEmpty ? (endpoint?.name ?? "Macintosh") : status.computerName,
            machineModel: "",
            cpuDescription: system?.processorName ?? "",
            ramMegabytes: (system?.memoryBytes ?? 0) >> 20,
            osVersion: ANAWorkstationStatus.formatGestaltOSVersion(osVersionBCD),
            networkAssistantVersion: "NetCommander \(status.formattedClientVersion)",
            appleTalkAddress: appleTalkAddress,
            ipAddress: ipAddress,
            macAddress: status.formattedMACAddress,
            screenWidth: system?.screenWidth ?? screenInfo.map { UInt16(clamping: $0.bounds.width) } ?? 0,
            screenHeight: system?.screenHeight ?? screenInfo.map { UInt16(clamping: $0.bounds.height) } ?? 0,
            colorDepthBits: system?.colorDepth ?? screenInfo?.colorDepth ?? 0,
            frontmostApplication: status.frontmostApplication,
            mountedVolumes: volumes.map(\.name),
            isScreenLocked: status.isScreenLocked,
            curtainMessage: "",
            currentUser: status.currentUser
        )
    }
}

/// What a Mac tells about itself (opcode `0x17`, 380 bytes, the answer to `0x16`).
///
/// Field offsets come from comparing the packet that client 3.6.1 sent from Mac OS 8.1 (a Quadra
/// 650 with 32 MB) with the report that Network Assistant 4.0 showed for it. Only fields whose
/// meaning that comparison settles are decoded; the client leaves garbage in some of the others.
/// - `+0x04..+0x05`: system version (`Gestalt('sysv')`, `0x0810` = 8.1)
/// - `+0x08..+0x0B`: built-in memory in bytes
/// - `+0x10..+0x13`: memory used by system software, in bytes
/// - `+0x14..+0x17`, `+0x18..+0x1B`: free and total disk space of all volumes, in KB
/// - `+0x1C..+0x1D`: processor (`Gestalt('proc')` for 68k; *Inside Macintosh: Operating System
///   Utilities*, Ch. 1)
/// - `+0x1E..+0x1F`, `+0x20..+0x21`, `+0x22..+0x23`: screen height, width and bits per pixel
/// - `+0x2E..+0x31`: AppleTalk version (`0x3C308000` = 60.3)
/// - `+0xA6..+0xA9`, `+0xAA..+0xAD`: Open Transport and TCP/IP versions
/// - `+0xAF..+0xB4`: Ethernet address
public struct ANASystemInformation: Sendable, Equatable {
    /// System version from `Gestalt('sysv')`.
    public var systemVersion: UInt16
    /// Built-in memory in bytes.
    public var memoryBytes: UInt32
    /// Processor code from `Gestalt`.
    public var processor: UInt16
    public var screenWidth: UInt16
    public var screenHeight: UInt16
    /// Bits per pixel.
    public var colorDepth: UInt16

    public init(
        systemVersion: UInt16, memoryBytes: UInt32, processor: UInt16,
        screenWidth: UInt16, screenHeight: UInt16, colorDepth: UInt16
    ) {
        self.systemVersion = systemVersion
        self.memoryBytes = memoryBytes
        self.processor = processor
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.colorDepth = colorDepth
    }

    /// Processor name for the `gestaltProcessorType` (`1...5`) and `gestaltNativeCPUtype`
    /// (`0x101...`) values in Universal Interfaces 3.4.2 `Gestalt.h`, or `nil` if unknown.
    public var processorName: String? {
        switch processor {
        case 1: "68000"
        case 2: "68010"
        case 3: "68020"
        case 4: "68030"
        case 5: "68040"
        case 0x101: "PowerPC 601"
        case 0x103: "PowerPC 603"
        case 0x104: "PowerPC 604"
        case 0x106: "PowerPC 603e"
        case 0x107: "PowerPC 603ev"
        case 0x108: "PowerPC 750 (G3)"
        case 0x109: "PowerPC 604e"
        case 0x10A: "PowerPC 604ev"
        case 0x10C: "PowerPC 7400 (G4)"
        default: nil
        }
    }
}

/// One volume of a Hard Disk report, opcode `0x3A`, the answer to `0x39`.
///
/// The report is `UInt32` 1, a `UInt16` volume count, then 80-byte records: a Pascal `Str27` name
/// at `+0x00`, and the size and free space in KB at `+0x20` and `+0x24`. Clients 3.6.1 and 4.0.3 on
/// Mac OS 8.1 sent it, and its sizes add up to the totals in their ``ANASystemInformation``.
public struct ANAVolumeInformation: Sendable, Equatable {
    public var name: String
    public var totalKilobytes: UInt32
    public var freeKilobytes: UInt32

    public init(name: String, totalKilobytes: UInt32 = 0, freeKilobytes: UInt32 = 0) {
        self.name = name
        self.totalKilobytes = totalKilobytes
        self.freeKilobytes = freeKilobytes
    }
}

/// Administrator text message for opcode `0x1E` (`Handler_0x1e @ 0x0003b8e8`,
/// requires `naprivs & 0x80000001`).
///
/// Fixed 320-byte (`0x140`) layout, captured from Network Assistant 4.0 on Mac OS 9.0.4 sending to
/// client 3.6.1 on Mac OS 8.1. The admin leaves stack garbage after each string:
/// - `+0x00..+0x1F` (32 B): Pascal `Str31` administrator user name, normally empty
/// - `+0x20..+0x3F` (32 B): Pascal `Str31` administrator computer name
/// - `+0x40..+0x13F` (256 B): Pascal `Str255` message text
///
/// The client's window is always titled "Important message for you…". Its "From:" line shows
/// `Administrator (workstation “<computer>”)`, or `Administrator (<user>)` when a user name is set.
public struct ANAMessageRequest: Sendable, Equatable {
    /// Longest message text, in MacRoman bytes (`Str255`).
    public static let maxBodyLength = 255

    /// Administrator user name. When set, it is shown instead of the computer name.
    public let senderUserName: String
    /// Name of the administrator's computer.
    public let senderComputerName: String
    /// Text shown to the workstation user.
    public let body: String

    public init(senderUserName: String = "", senderComputerName: String = "AfterTalk", body: String) {
        self.senderUserName = senderUserName
        self.senderComputerName = senderComputerName
        self.body = body
    }

    /// The sender as the classic client writes it on its "From:" line.
    public var senderDescription: String {
        "Administrator (\(senderUserName.isEmpty ? "workstation “\(senderComputerName)”" : senderUserName))"
    }
}

/// Locks a Mac's screen behind a curtain with a message, or unlocks it (opcode `0x1F`).
///
/// It needs the privilege `naprivs & 0x80000002`. From `ARD Agent` `Handler_0x1f @ 0x00014fd4` and `Network
/// Assistant Startup` v4.0.3 `INIT 26` `Handler_0x1f @ 0x23ac` with the curtain loop `@ 0x14c0..0x1518`.
///
/// Exact 578-byte (`0x242`) big-endian wire layout verified directly from 68k `INIT 26`:
/// - `+0x000`: `UInt8` `locked` (`0x00` = unlock, `0x01` = lock)
/// - `+0x001`: `UInt8` alignment padding (`0x00`)
/// - `+0x002..+0x101` (256 B): Pascal `Str255` main/suffix curtain text (copied after `+0x102`)
/// - `+0x102..+0x201` (256 B): Pascal `Str255` prefix curtain text (copied first; used when message > 255 B)
/// - `+0x202..+0x241` (64 B): Pascal `Str63` optional PICT filename in `Preferences` folder
public struct ANAScreenLockRequest: Sendable, Equatable {
    /// `true` to engage Screen Curtain (byte `0 = 0x01`), `false` to release (byte `0 = 0x00`).
    public let locked: Bool
    /// Curtain message displayed on the locked workstation screen (up to 510 MacRoman bytes across both `Str255` slots).
    public let curtainMessage: String
    /// Optional `PICT` filename in the workstation's `Preferences` folder (empty = solid black curtain with centered text).
    public let pictureName: String

    public init(locked: Bool, curtainMessage: String = "", pictureName: String = "") {
        self.locked = locked
        self.curtainMessage = curtainMessage
        self.pictureName = pictureName
    }
}

/// Authentic Power Control actions for opcode `0x3D` (`Handler_0x3d @ 0x0002e2cc`,
/// `FUN_0000e904 @ 0x0000e904`; requires `naprivs & 0x80000080`).
///
/// Encoded as `Int16` BE at payload offset `+2..+3` of a 4-byte payload (`[0x00, 0x00, hi, lo]`).
public enum ANAPowerAction: Int16, Sendable, Equatable, CaseIterable, CustomStringConvertible {
    /// Graceful Restart (`1`).
    case restart = 1
    /// Graceful Shut Down (`2`).
    case shutDown = 2
    /// Force Restart (`3`).
    case forceRestart = 3
    /// Force Shut Down (`4`).
    case forceShutDown = 4
    /// Wake Up (`5`, requires Power Manager support).
    case wake = 5
    /// Sleep (`6`, requires Power Manager support).
    case sleep = 6

    public var description: String {
        switch self {
        case .restart: return "Restart"
        case .shutDown: return "Shut Down"
        case .forceRestart: return "Force Restart"
        case .forceShutDown: return "Force Shut Down"
        case .wake: return "Wake Up"
        case .sleep: return "Sleep"
        }
    }
}

/// Opens a program or a document on the Mac (opcode `0x42`, 602 bytes).
///
/// It needs the privilege `naprivs & 0x80000020` (`ARD Agent` `Handler_0x42 @ 0x00029298`, `FUN_0000d8bc`,
/// `FUN_0000da28`).
///
/// Clients 3.6.1 and 4.0.3 on Mac OS 8.1 do one of two things, chosen by the flag at `+53`. If set,
/// they open whichever application has the creator and ignore the name. If clear, they open the
/// application with the name, and the creator must be 0 or match. They answer status 3 or 4 when they
/// find nothing, and do not answer at all when the file type is 0.
public struct ANAOpenItemRequest: Sendable, Equatable {
    /// Application creator OSType (`+0..+3`, e.g. `'ttxt'` for SimpleText, `0` for any when opening by name).
    public let creator: UInt32
    /// File type OSType (`+4..+7`, e.g. `'APPL'` = `0x4150504C`, or `0` for open-item mode).
    public let fileType: UInt32
    /// Item or application name (Pascal `Str31` at `+20..+51`).
    public let itemName: String
    /// When `true` (`+52 != 0`), agent opens the exact path directly; when `false`, searches volumes.
    public let useExactPath: Bool
    /// When `true` (`+53 != 0`), find the application by ``creator``; when `false`, by ``itemName``.
    public let findsByCreator: Bool
    /// Deduplication transaction ID (`+86..+89`, must increment per request).
    public let transactionID: UInt32
    /// Full path or item string (`+90..+601`, up to 512 bytes).
    public let path: String

    public init(
        applicationName: String,
        path: String? = nil,
        creator: UInt32 = 0,
        fileType: UInt32 = 0x4150_504C, // 'APPL'
        useExactPath: Bool = false,
        findsByCreator: Bool = false,
        transactionID: UInt32 = 1
    ) {
        self.creator = creator
        self.fileType = fileType
        self.itemName = applicationName
        self.useExactPath = useExactPath
        self.findsByCreator = findsByCreator
        self.transactionID = transactionID
        self.path = path ?? applicationName
    }
}

// MARK: - Codec

extension ANAWireCodec {

    // MARK: - Discovery (`0x15` → `0x06`) & Workstation Status (`0x14` → `0x01`)

    /// Encode opcode `0x15` subnet discovery probe (`1` byte: `1` = backoff broadcast, `2` = direct immediate).
    public static func encodeDiscoveryProbe(immediate: Bool = true) -> Data {
        Data([immediate ? 0x02 : 0x01])
    }

    /// Decode opcode `0x06` IP Discovery Poll reply (`42` bytes = `0x2A`).
    public static func decodeDiscoveryReply(_ payload: Data) throws -> ANADiscoveryReply {
        guard payload.count >= ANAConstants.discoveryReplySize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.discoveryReplySize, available: payload.count)
        }
        return ANADiscoveryReply(
            versionTag: readBE16(payload, at: 0),
            ipv4Address: readBE32(payload, at: 2),
            subnetMask: readBE32(payload, at: 6),
            computerName: readPascalStr31(payload, at: 10)
        )
    }

    /// Encode opcode `0x14` workstation status poll (`1` byte priority `1..3`, default `3` = force reply).
    public static func encodeStatusPoll(priority: UInt8 = 3) -> Data {
        Data([max(1, min(3, priority))])
    }

    /// Decode opcode `0x01` Workstation Status Beacon (`222` bytes on Classic ANA 4.0.x `structVersion = 0x002C`,
    /// or `226` bytes = `0xE2` on Mac OS X ARD 1.0–1.2 `structVersion = 0x002E`).
    public static func decodeWorkstationStatus(_ payload: Data) throws -> ANAWorkstationStatus {
        guard payload.count >= ANAConstants.classicStatusReplySize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.classicStatusReplySize, available: payload.count)
        }
        let b = payload.startIndex
        return ANAWorkstationStatus(
            structVersion: readBE16(payload, at: 0),
            activity: ANAMachineActivity(rawValue: readBE16(payload, at: 36)),
            frontmostApplication: readPascalStr31(payload, at: 40),
            frontmostCreator: readBE32(payload, at: 72),
            attentionRequested: payload[b + 76] != 0,
            isBusy: payload[b + 77] != 0,
            lastError: Int16(bitPattern: readBE16(payload, at: 78)),
            activePeer: (try? ANANetAddress.decode(from: payload, at: 80)) ?? .empty,
            currentUser: readPascalStr31(payload, at: 90),
            computerName: readPascalStr31(payload, at: 122),
            zoneName: readPascalStr31(payload, at: 154),
            privileges: ANAPrivileges(rawValue: readBE32(payload, at: 186)),
            statusFlags: payload[b + 191],
            adminAddress: (try? ANANetAddress.decode(from: payload, at: 196)) ?? .empty,
            idleTicks: readBE32(payload, at: 206),
            clientVersion: readBE32(payload, at: 210),
            macAddress: Array(payload[(b + 216)..<(b + 222)]),
            osVersionBCD: payload.count >= ANAConstants.statusReplySize ? readBE32(payload, at: 222) : 0
        )
    }

    // MARK: - Admin Opcodes (`0x1E`, `0x1F`, `0x3D`, `0x16`, `0x26`, `0x41`, `0x42`, `0x0C`, `0x12`, `0x2D`, `0x1388`)

    /// Encode opcode `0x1E` Send Message payload (`320` bytes; layout in ``ANAMessageRequest``).
    ///
    /// - Throws: ``ANAWireError/invalidField(_:)`` if the text does not fit its `Str255`.
    public static func encodeSendMessage(_ request: ANAMessageRequest) throws -> Data {
        // Mac text uses CR for line breaks.
        let text = request.body.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        let body = MacRomanCodec.encodeWithReplacement(text)
        guard body.count <= ANAMessageRequest.maxBodyLength else {
            throw ANAWireError.invalidField(
                "The message is \(body.count) characters long. Network Assistant allows \(ANAMessageRequest.maxBodyLength)."
            )
        }
        var out = Data(repeating: 0, count: ANAConstants.sendMessagePacketSize)
        writePascalStr31(request.senderUserName, into: &out, at: 0)
        writePascalStr31(request.senderComputerName, into: &out, at: 32)
        out[64] = UInt8(body.count)
        out.replaceSubrange(65..<(65 + body.count), with: body)
        return out
    }

    /// Encode opcode `0x1F` Lock / Unlock Curtain Screen (`0x242` = `578` bytes).
    ///
    /// Wire layout verified directly from Classic Mac OS `Network Assistant Startup` v4.0.3
    /// (`INIT 26` `Handler_0x1f @ 0x23ac` and curtain display loop `@ 0x14c0..0x1518`):
    /// - `+0x000`: `0x01` (lock) or `0x00` (unlock) (`tst.b (a0)` at `0x2424`)
    /// - `+0x001`: `0x00` struct alignment padding byte (critical: omitting this byte shifts the
    ///   curtain text left by 1 byte so the first character is misinterpreted as the `Str255` length
    ///   byte at `+0x002` and truncated/corrupted with trailing receive-buffer garbage!)
    /// - `+0x002..+0x101` (`256` B): Pascal `Str255` main/suffix text (`move.b (0x2,A0),D4b`, `lea (0x3,A0),A0`)
    /// - `+0x102..+0x201` (`256` B): Pascal `Str255` prefix text (`move.b (0x102,A0),D3b`, `lea (0x103,A0),A0`)
    /// - `+0x202..+0x241` (`64` B): Pascal `Str63` PICT filename (`pea (0x202,A0)`)
    ///
    /// Zero-filling the full 578-byte struct ensures `INIT 26` never reads stale bytes from
    /// `+0x102` or `+0x202` in its reused DDP/UDP receive buffer.
    public static func encodeLockScreen(_ request: ANAScreenLockRequest) -> Data {
        var out = Data(repeating: 0, count: ANAConstants.lockScreenPacketSize)
        out[0] = request.locked ? 0x01 : 0x00
        out[1] = 0x00 // 68k/PPC 2-byte alignment pad before Str255 at +0x002

        guard request.locked else {
            return out
        }

        // INIT 26 @ 0x14c6..0x14fc copies the prefix Str255 at +0x102 first (len D3), then appends
        // the Str255 at +0x002 (len D4). For messages <= 255 bytes we place the entire message at
        // +0x002 (leaving +0x102 empty); for 256..510 bytes we place the first 255 bytes at +0x102
        // and the remainder at +0x002 so the concatenated curtain displays in exact order.
        let encoded = Array(MacRomanCodec.encodeWithReplacement(request.curtainMessage).prefix(510))
        if encoded.count <= 255 {
            out[0x002] = UInt8(encoded.count)
            for (idx, byte) in encoded.enumerated() {
                out[0x003 + idx] = byte
            }
        } else {
            let prefixSlice = encoded.prefix(255)
            let suffixSlice = encoded.dropFirst(255)
            out[0x102] = UInt8(prefixSlice.count)
            for (idx, byte) in prefixSlice.enumerated() {
                out[0x103 + idx] = byte
            }
            out[0x002] = UInt8(suffixSlice.count)
            for (idx, byte) in suffixSlice.enumerated() {
                out[0x003 + idx] = byte
            }
        }

        // Optional Preferences-folder PICT filename (Str63 at +0x202..+0x241).
        let pictBytes = Array(MacRomanCodec.encodeWithReplacement(request.pictureName).prefix(63))
        if !pictBytes.isEmpty {
            out[0x202] = UInt8(pictBytes.count)
            for (idx, byte) in pictBytes.enumerated() {
                out[0x203 + idx] = byte
            }
        }
        return out
    }

    /// Encode opcode `0x3D` Power Control (`4` bytes: `+0..+1` zero, `+2..+3` `Int16` BE `ANAPowerAction`;
    /// `ARD Agent` `Handler_0x3d @ 0x0002e2cc`, `FUN_0000e904 @ 0x0000e904`).
    public static func encodePowerControl(_ action: ANAPowerAction) -> Data {
        var out = Data(repeating: 0, count: 4)
        writeBE16(&out, at: 2, UInt16(bitPattern: action.rawValue))
        return out
    }

    /// Encode opcode `0x16` System Information request: a `UInt32` mask of extra items to collect.
    ///
    /// Network Assistant 4.0 sends `0` for items the client already knows and `0x0F` when every
    /// item is selected. Every field that ``ANASystemInformation`` decodes is filled in for `0`.
    public static func encodeSystemInfoRequest(extraItems: UInt32 = 0) -> Data {
        var out = Data(capacity: 4)
        appendBE32(&out, extraItems)
        return out
    }

    /// Decode an opcode `0x17` System Information report (layout in ``ANASystemInformation``).
    public static func decodeSystemInformation(_ payload: Data) throws -> ANASystemInformation {
        guard payload.count >= ANAConstants.systemInfoReplySize else {
            throw ANAWireError.truncatedData(expected: ANAConstants.systemInfoReplySize, available: payload.count)
        }
        return ANASystemInformation(
            systemVersion: readBE16(payload, at: 0x04),
            memoryBytes: readBE32(payload, at: 0x08),
            processor: readBE16(payload, at: 0x1C),
            screenWidth: readBE16(payload, at: 0x20),
            screenHeight: readBE16(payload, at: 0x1E),
            colorDepth: readBE16(payload, at: 0x22)
        )
    }

    /// Decode an opcode `0x3A` Hard Disk report (layout in ``ANAVolumeInformation``).
    public static func decodeHardDiskReport(_ payload: Data) throws -> [ANAVolumeInformation] {
        guard payload.count >= 6 else { throw ANAWireError.truncatedData(expected: 6, available: payload.count) }
        let count = Int(readBE16(payload, at: 4))
        let expected = 6 + count * ANAConstants.hardDiskRecordSize
        guard payload.count >= expected else {
            throw ANAWireError.truncatedData(expected: expected, available: payload.count)
        }
        return (0..<count).map { index in
            let start = 6 + index * ANAConstants.hardDiskRecordSize
            return ANAVolumeInformation(
                name: readPascalStr31(payload, at: start),
                totalKilobytes: readBE32(payload, at: start + 0x20),
                freeKilobytes: readBE32(payload, at: start + 0x24)
            )
        }
    }

    /// Encode opcode `0x42` Open Application / Open Item (`602` bytes = `0x25A` over UDP,
    /// clamped to `maxSize` such as `582` B over AppleTalk DDP; `ARD Agent` `Handler_0x42 @ 0x00029298`).
    public static func encodeOpenItem(_ request: ANAOpenItemRequest, maxSize: Int = ANAConstants.openItemPacketSize) -> Data {
        let totalLen = max(92, min(ANAConstants.openItemPacketSize, maxSize))
        var out = Data(repeating: 0, count: totalLen)
        writeBE32(&out, at: 0, request.creator)
        writeBE32(&out, at: 4, request.fileType)
        writePascalStr31(request.itemName, into: &out, at: 20)
        out[52] = request.useExactPath ? 1 : 0
        out[53] = request.findsByCreator ? 1 : 0
        writeBE32(&out, at: 86, request.transactionID)
        writeCString(request.path, into: &out, at: 90, maxLength: totalLen - 90)
        return out
    }

    /// Encode opcode `0x0C` Rename Workstation (`32` bytes Pascal `Str31`; `Handler_0x0c @ 0x0002d504`).
    public static func encodeRename(_ newName: String) -> Data {
        var out = Data(repeating: 0, count: 32)
        writePascalStr31(newName, into: &out, at: 0)
        return out
    }

    /// Encode opcode `0x2D` Ping Request (`20` bytes for AppleTalk DDP: ICMP-like header with
    /// ID `0x029A` (666), `"ANA "` signature, and 8-byte timestamp; `PROC_600.bin` `FUN_10005608`).
    public static func encodePingRequest(sequence: UInt16, timestampMicroseconds: UInt64) -> Data {
        var out = Data(capacity: 20)
        out.append(0x08) // Echo request type
        out.append(0x00) // Code 0
        appendBE16(&out, 0x0000) // Checksum placeholder
        appendBE16(&out, 0x029A) // ANA ping ID = 666
        appendBE16(&out, sequence)
        out.append(contentsOf: [0x41, 0x4E, 0x41, 0x20]) // "ANA "
        appendBE32(&out, UInt32((timestampMicroseconds >> 32) & 0xFFFF_FFFF))
        appendBE32(&out, UInt32(timestampMicroseconds & 0xFFFF_FFFF))
        return out
    }

    /// Encode opcode `0x1388` (`5000`) Wake-on-LAN Magic Packet (`106` bytes = `0x6A` over UDP 3283;
    /// `Remote Desktop` `FUN_000145f4`: 4-byte header + 102-byte AMD Magic Packet `6×0xFF + 16×MAC`).
    public static func encodeWakeOnLAN(macAddress: [UInt8]) throws -> Data {
        guard macAddress.count == 6 else {
            throw ANAWireError.invalidField("Wake-on-LAN requires a 6-byte Ethernet MAC address")
        }
        var out = Data(capacity: ANAConstants.wakeOnLANPacketSize)
        out.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        out.append(contentsOf: repeatElement(UInt8(0xFF), count: 6))
        for _ in 0..<16 {
            out.append(contentsOf: macAddress)
        }
        return out
    }
}
