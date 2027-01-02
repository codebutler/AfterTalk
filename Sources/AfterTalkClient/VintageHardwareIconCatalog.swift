// VintageHardwareIconCatalog.swift
// AfterTalkClient
//
// Shared vintage Macintosh and AppleTalk printer hardware icon catalog, automatic
// hardware detection pipeline (Bonjour `_device-info._tcp` TXT `model=...`, Apple
// `Gestalt('mach')` machine IDs, classic model/hostname heuristics, NBP & PAP
// `product` printer classification), and persisted per-host manual override store.
//
// Pure Swift + Foundation (`UserDefaults` / JSON) with zero SwiftImGui or
// ArgumentParser dependencies so GUI, CLI, MCP, and WASI share one implementation.

public import Foundation

// MARK: - Selectable Vintage Hardware Icons

/// Hardware-specific 32×32 Classic Mac Platinum silhouettes available for automatic
/// detection and manual selection inside the Get Info **Choose Icon** picker.
///
/// Every case corresponds to a bundled 32×32 PNG asset in
/// `Sources/AfterTalkGUI/Resources/Icons/` (matching `SystemIconTextures`).
public enum VintageHardwareIcon: String, CaseIterable, Codable, Sendable, Hashable {
    /// Compact all-in-one 9" CRT Macs: Macintosh 128K / 512K / Plus / SE / SE/30 / Classic / Classic II.
    case macCompact
    /// Ultra-low-profile "pizza box" desktops: LC / LC II / LC III / Quadra 605 / 610 / Performa 4xx / PowerMac 6100.
    case macPizzaBox
    /// Full-height horizontal desktops: Mac II / IIci / IIfx / Centris & Quadra 650 / PowerMac 7100–7600 / Beige G3 Desktop.
    case macDesktop
    /// Classic beige mini/full towers: Quadra 700 / 800 / 840AV / 900 / 950 / Performa 6400 / PowerMac 8100–9600.
    case macBeigeTower
    /// Curvy integrated all-in-one Performas & Color Classic: Performa 575 / 5200–5500 / LC 520–580 / Color Classic.
    case macAllInOne
    /// Classic dark-charcoal PowerBook laptops: PowerBook 100 / 500 / 1400 / 3400 / 5300 / G3 Wallstreet / Pismo / G4.
    case macPowerBook
    /// Translucent Bondi Blue / slot-loading iMac G3 CRT all-in-one.
    case macIMacG3
    /// Clamshell (Tangerine / Blueberry / Graphite) and Snow iBook G3 / G4 laptops.
    case macIBook
    /// El Capitan / Quicksilver / MDD / Aluminum G5 towers: PowerMac G3 B&W / G4 / G5.
    case macTowerG4
    /// Brushed-aluminum & glossy-white Mac mini G4 (and Intel Mac mini).
    case macMiniG4
    /// Apple IIgs (Snow White Platinum console, RGB monitor, and detached keyboard).
    case appleIIgs
    /// Apple LaserWriter and PostScript laser printers (reuses existing `laserWriter_32.png`).
    case laserWriter
    /// Apple ImageWriter II / ImageWriter LQ tractor-feed dot-matrix printers (reuses existing `imageWriter_32.png`).
    case imageWriter
    /// Apple StyleWriter / Color StyleWriter / GrayShare and HP DeskWriter inkjet printers (`styleWriter_32.png`).
    case styleWriter

    /// Grouping category used by the Get Info **Choose Icon** picker.
    public enum Category: String, CaseIterable, Sendable, Hashable {
        case computers
        case printers

        /// Classic Mac group label for UI display.
        public var displayName: String {
            switch self {
            case .computers: return "Vintage Computers"
            case .printers: return "Printers"
            }
        }
    }

    /// Whether this hardware silhouette depicts a computer chassis or a printer.
    public var category: Category {
        switch self {
        case .laserWriter, .imageWriter, .styleWriter:
            return .printers
        default:
            return .computers
        }
    }

    /// Bundled 32×32 PNG asset base name (without `.png` extension).
    public var resourceName32: String {
        switch self {
        case .macCompact: return "macCompact_32"
        case .macPizzaBox: return "macPizzaBox_32"
        case .macDesktop: return "macDesktop_32"
        case .macBeigeTower: return "macBeigeTower_32"
        case .macAllInOne: return "macAllInOne_32"
        case .macPowerBook: return "macPowerBook_32"
        case .macIMacG3: return "macIMacG3_32"
        case .macIBook: return "macIBook_32"
        case .macTowerG4: return "macTowerG4_32"
        case .macMiniG4: return "macMiniG4_32"
        case .appleIIgs: return "appleIIgs_32"
        case .laserWriter: return "laserWriter_32"
        case .imageWriter: return "imageWriter_32"
        case .styleWriter: return "styleWriter_32"
        }
    }

    /// Bundled 16×16 PNG asset base name (without `.png` extension).
    public var resourceName16: String { resourceName32.replacing("_32", with: "_16") }

    /// Concise display name shown beneath each tile in the Get Info **Choose Icon** picker.
    public var displayName: String {
        switch self {
        case .macCompact: return "Compact Mac"
        case .macPizzaBox: return "LC Pizza Box"
        case .macDesktop: return "Desktop Mac"
        case .macBeigeTower: return "Beige Tower"
        case .macAllInOne: return "All-in-One"
        case .macPowerBook: return "PowerBook"
        case .macIMacG3: return "iMac G3"
        case .macIBook: return "iBook"
        case .macTowerG4: return "G3/G4/G5 Tower"
        case .macMiniG4: return "Mac mini G4"
        case .appleIIgs: return "Apple IIgs"
        case .laserWriter: return "LaserWriter"
        case .imageWriter: return "ImageWriter"
        case .styleWriter: return "StyleWriter"
        }
    }

    /// Short representative hardware examples shown in tooltips inside the picker.
    public var exampleModels: String {
        switch self {
        case .macCompact: return "Plus, SE, SE/30, Classic"
        case .macPizzaBox: return "LC, LC II/III, Quadra 605, Performa 4xx"
        case .macDesktop: return "Mac II, IIci, Centris/Quadra 650, PowerMac 7500"
        case .macBeigeTower: return "Quadra 700/800/840AV, Performa 6400, PM 8500–9600"
        case .macAllInOne: return "Performa 575/5200, Color Classic"
        case .macPowerBook: return "PowerBook 100/500/G3/G4"
        case .macIMacG3: return "iMac G3 (Bondi / Slot-Loading)"
        case .macIBook: return "iBook Clamshell / Snow"
        case .macTowerG4: return "PowerMac G3 B&W, G4, G5"
        case .macMiniG4: return "Mac mini G4"
        case .appleIIgs: return "Apple IIgs / GS/OS"
        case .laserWriter: return "LaserWriter, PostScript Laser"
        case .imageWriter: return "ImageWriter II, ImageWriter LQ"
        case .styleWriter: return "StyleWriter, Color StyleWriter, DeskWriter"
        }
    }

    /// Maps this hardware silhouette onto its corresponding `NetworkMapIconKind`.
    public var networkMapIconKind: NetworkMapIconKind {
        switch self {
        case .macCompact: return .macCompact
        case .macPizzaBox: return .macPizzaBox
        case .macDesktop: return .macDesktop
        case .macBeigeTower: return .macBeigeTower
        case .macAllInOne: return .macAllInOne
        case .macPowerBook: return .macPowerBook
        case .macIMacG3: return .macIMacG3
        case .macIBook: return .macIBook
        case .macTowerG4: return .macTowerG4
        case .macMiniG4: return .macMiniG4
        case .appleIIgs: return .appleIIgs
        case .laserWriter: return .printer
        case .imageWriter: return .imageWriter
        case .styleWriter: return .styleWriter
        }
    }

    /// Ordered computer chassis icons for picker presentation.
    public static var computerCases: [VintageHardwareIcon] {
        allCases.filter { $0.category == .computers }
    }

    /// Ordered printer icons for picker presentation.
    public static var printerCases: [VintageHardwareIcon] {
        allCases.filter { $0.category == .printers }
    }

    /// Parses a user-supplied token (raw value, display name, or CLI/MCP alias) into a `VintageHardwareIcon`.
    public static func parse(_ raw: String) -> VintageHardwareIcon? {
        let trimmed = VintageHardwareStringHelpers.asciiTrim(raw)
        guard !trimmed.isEmpty else { return nil }
        if let exact = VintageHardwareIcon(rawValue: trimmed) {
            return exact
        }
        let normalized = VintageHardwareStringHelpers.alphanumericLowercase(trimmed)
        for icon in allCases {
            if VintageHardwareStringHelpers.alphanumericLowercase(icon.rawValue) == normalized
                || VintageHardwareStringHelpers.alphanumericLowercase(icon.displayName) == normalized {
                return icon
            }
        }
        switch normalized {
        case "compact", "macplus", "se30", "classic": return .macCompact
        case "pizzabox", "lc", "lcii", "lciii", "quadra605": return .macPizzaBox
        case "desktop", "macii", "beigedesktop": return .macDesktop
        case "tower", "beigetower", "quadra800": return .macBeigeTower
        case "allinone", "aio", "performa", "colorclassic": return .macAllInOne
        case "powerbook", "pb": return .macPowerBook
        case "imac", "imacg3": return .macIMacG3
        case "ibook", "clamshell": return .macIBook
        case "g4", "g4tower", "g3tower", "g5tower", "powermacg4", "powermacg5": return .macTowerG4
        case "macmini", "macminig4", "mini": return .macMiniG4
        case "iigs", "apple2gs", "appleiigs": return .appleIIgs
        case "printer", "laser", "laserwriter": return .laserWriter
        case "imagewriter", "imagewriterii", "dotmatrix": return .imageWriter
        case "stylewriter", "colorstylewriter", "deskwriter", "inkjet": return .styleWriter
        default: return nil
        }
    }
}

// MARK: - Stable Per-Host Identity & Persisted Override Store

/// Stable multi-key identity for a discovered host or printer used to persist and
/// resolve manual hardware icon overrides across Network Map, Chooser, and MCP.
///
/// Keys are prioritized from most hardware-stable to most portable:
/// 1. Ethernet MAC address (`mac:<12 hex digits>`, e.g. from ANA `0x01` status)
/// 2. AppleTalk `network.node` address (`at:<net>.<node>`)
/// 3. TCP/IP host address (`tcp:<lowercased host>`)
/// 4. Normalized hostname / entity name (`host:<lowercased name>`)
/// 5. Fallback node identifier (`node:<id>`)
public struct VintageHardwareHostIdentity: Sendable, Equatable, Hashable {
    public let macAddress: String?
    public let appleTalkAddress: String?
    public let tcpHost: String?
    public let hostname: String?
    public let nodeID: String?

    public init(
        macAddress: String? = nil,
        appleTalkAddress: String? = nil,
        tcpHost: String? = nil,
        hostname: String? = nil,
        nodeID: String? = nil
    ) {
        self.macAddress = macAddress
        self.appleTalkAddress = appleTalkAddress
        self.tcpHost = tcpHost
        self.hostname = hostname
        self.nodeID = nodeID
    }

    /// Ordered candidate lookup keys from highest stability (MAC) to lowest (`node:`).
    ///
    /// AppleTalk addresses are given out again (*Inside AppleTalk, 2nd Ed.*, Ch. 4), so a host that has one is
    /// known by its name, and by the address only without a name.
    public var candidateKeys: [String] {
        var keys: [String] = []
        if let mac = Self.normalizedMAC(macAddress) {
            keys.append("mac:\(mac)")
        }
        let name = Self.normalizedHost(hostname).map { "host:\($0)" }
        let address = Self.normalizedAppleTalkAddress(appleTalkAddress)
        if let address { keys.append(name ?? "at:\(address)") }
        if let tcp = Self.normalizedHost(tcpHost) {
            keys.append("tcp:\(tcp)")
        }
        if address == nil, let name { keys.append(name) }
        if let id = nodeID.map(VintageHardwareStringHelpers.asciiTrim), !id.isEmpty {
            keys.append("node:\(id)")
        }
        return keys
    }

    /// Most stable single storage key for persisting a manual override for this host.
    public var primaryKey: String? {
        candidateKeys.first
    }

    /// Strips separators (`:`, `-`, `.`, spaces) and validates a non-zero 6-byte MAC address.
    public static func normalizedMAC(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var hex = ""
        hex.reserveCapacity(12)
        for ch in raw {
            if let v = ch.asciiValue {
                if (v >= 48 && v <= 57) || (v >= 97 && v <= 102) {
                    hex.append(ch)
                } else if v >= 65 && v <= 70 {
                    hex.append(Character(UnicodeScalar(v + 32)))
                }
            }
        }
        guard hex.count == 12, hex != "000000000000" else { return nil }
        return hex
    }

    /// Extracts canonical `<network>.<node>` from either `net.node` or `net.node.socket`.
    public static func normalizedAppleTalkAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = VintageHardwareStringHelpers.asciiTrim(raw)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: true)
        guard parts.count >= 2,
              let net = UInt16(parts[0]),
              let node = UInt8(parts[1]) else {
            return nil
        }
        return "\(net).\(node)"
    }

    /// Normalizes a hostname or IP string to lowercase ASCII-trimmed text.
    public static func normalizedHost(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = VintageHardwareStringHelpers.asciiTrim(raw).lowercased()
        guard !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// Persisted store for user-selected per-host vintage hardware icon overrides.
///
/// Backed by `UserDefaults` (JSON dictionary `[String: String]`) so overrides persist
/// identically on macOS, Linux, and WASI (where `WASIUserDefaultsPersistence` mirrors
/// `UserDefaults.standard` into IndexedDB).
public struct VintageHardwareIconOverrideStore: @unchecked Sendable {
    /// `UserDefaults` key storing the JSON-encoded `[String: String]` override map.
    public static let userDefaultsKey = "AfterTalkGUI.HardwareIconOverrides.v1"

    private let defaults: UserDefaults
    private let key: String

    /// Creates an override store backed by the given `UserDefaults` suite.
    public init(
        defaults: UserDefaults = .standard,
        key: String = VintageHardwareIconOverrideStore.userDefaultsKey
    ) {
        self.defaults = defaults
        self.key = key
    }

    /// Loads the complete persisted map of identity key -> `VintageHardwareIcon`.
    public func loadAll() -> [String: VintageHardwareIcon] {
        guard let data = defaults.data(forKey: key),
              let rawMap = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        var result: [String: VintageHardwareIcon] = [:]
        result.reserveCapacity(rawMap.count)
        for (k, v) in rawMap {
            if let icon = VintageHardwareIcon(rawValue: v) {
                result[k] = icon
            }
        }
        return result
    }

    /// Replaces the entire persisted override map.
    public func saveAll(_ overrides: [String: VintageHardwareIcon]) {
        if overrides.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        var rawMap: [String: String] = [:]
        rawMap.reserveCapacity(overrides.count)
        for (k, v) in overrides {
            rawMap[k] = v.rawValue
        }
        if let data = try? JSONEncoder().encode(rawMap) {
            defaults.set(data, forKey: key)
        }
    }

    /// Looks up a manual override for `identity` across all candidate keys in priority order.
    public func override(for identity: VintageHardwareHostIdentity) -> VintageHardwareIcon? {
        Self.resolveOverride(for: identity, in: loadAll())
    }

    /// Pure lookup helper for resolving an override from an already-loaded dictionary.
    public static func resolveOverride(
        for identity: VintageHardwareHostIdentity,
        in overrides: [String: VintageHardwareIcon]
    ) -> VintageHardwareIcon? {
        guard !overrides.isEmpty else { return nil }
        for candidate in identity.candidateKeys {
            if let icon = overrides[candidate] {
                return icon
            }
        }
        return nil
    }

    /// Sets or clears (`nil` = Automatic) the manual hardware icon override for `identity`,
    /// returning the updated override map.
    @discardableResult
    public func setOverride(
        _ icon: VintageHardwareIcon?,
        for identity: VintageHardwareHostIdentity
    ) -> [String: VintageHardwareIcon] {
        var map = loadAll()
        // Remove any previous override stored under any candidate key for this host
        // so resetting to Automatic (`nil`) always cleanly clears stale keys.
        for candidate in identity.candidateKeys {
            map.removeValue(forKey: candidate)
        }
        if let icon, let primary = identity.primaryKey {
            map[primary] = icon
        }
        saveAll(map)
        return map
    }
}

// MARK: - Automatic Vintage Hardware Detection Catalog

/// Shared hardware detection pipeline mapping Bonjour `_device-info._tcp` TXT records,
/// Apple `Gestalt('mach')` machine IDs, classic model/hostname strings, and AppleTalk
/// NBP / PostScript PAP `product` strings to `VintageHardwareIcon` silhouettes.
///
/// Authoritative references:
/// - **Apple Universal Interfaces 3.4.2 (`Gestalt.h`, `gestaltMachineType = 'mach'`)**:
///   Official 68k and PowerPC Macintosh machine type IDs (`1..515`, `1206`).
/// - **RFC 6763 §6 (DNS-SD TXT Records) & Apple Bonjour `_device-info._tcp`**:
///   Length-prefixed `model=<AppleModelIdentifier>` TXT entries (e.g. `PowerMac3,6`,
///   `PowerMac10,1`, `PowerBook6,5`, `iMac`, `Xserve`).
/// - **Inside AppleTalk, 2nd Ed. Ch. 7 (NBP) & Ch. 10 (PAP) / PostScript DSC 2.0**:
///   AppleTalk printer NBP entity types (`LaserWriter`, `ImageWriter`, `LQ`, `DeskWriter`,
///   `Color StyleWriter`, `GrayShare`) and PostScript `product` identification strings.
public enum VintageHardwareIconCatalog {
    /// Standard Bonjour device-info service type advertising hardware `model=...` TXT records.
    public static let bonjourDeviceInfoServiceType = "_device-info._tcp"

    // MARK: - 1. Bonjour `_device-info._tcp` TXT Parsing & Model Mapping

    /// Parses a raw RFC 6763 §6 DNS-SD TXT record byte sequence (`[len][key=value]...`)
    /// into a case-preserving dictionary of key/value pairs.
    ///
    /// Per RFC 6763 §6.4:
    /// - Each entry is prefixed by a 1-byte unsigned length (`0..255`).
    /// - The first `=` (0x3D) splits key and value; entries without `=` represent boolean flags.
    /// - Duplicate keys keep the first occurrence (RFC 6763 §6.4).
    public static func parseTXTRecordData(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        let bytes = [UInt8](data)
        var offset = 0
        while offset < bytes.count {
            let entryLen = Int(bytes[offset])
            offset += 1
            if entryLen == 0 { continue }
            let end = min(offset + entryLen, bytes.count)
            let slice = bytes[offset..<end]
            offset = end

            if let eqIdx = slice.firstIndex(of: 0x3D) { // '='
                let key = String(decoding: slice[slice.startIndex..<eqIdx], as: UTF8.self)
                let valStart = slice.index(after: eqIdx)
                let val = String(decoding: slice[valStart..<slice.endIndex], as: UTF8.self)
                let lowerKey = VintageHardwareStringHelpers.asciiTrim(key).lowercased()
                if !lowerKey.isEmpty, result[lowerKey] == nil {
                    result[lowerKey] = VintageHardwareStringHelpers.asciiTrim(val)
                }
            } else {
                let key = VintageHardwareStringHelpers.asciiTrim(String(decoding: slice, as: UTF8.self)).lowercased()
                if !key.isEmpty, result[key] == nil {
                    result[key] = ""
                }
            }
        }
        return result
    }

    /// Extracts the `model` value from a parsed `_device-info._tcp` TXT dictionary
    /// (case-insensitive key match per RFC 6763 §6.4).
    public static func extractBonjourModel(fromTXTDictionary dict: [String: String]) -> String? {
        for (k, v) in dict where VintageHardwareStringHelpers.asciiTrim(k).lowercased() == "model" {
            let trimmed = VintageHardwareStringHelpers.asciiTrim(v)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// Extracts the `model=...` value directly from raw RFC 6763 TXT record bytes.
    public static func extractBonjourModel(fromTXTRecordData data: Data) -> String? {
        extractBonjourModel(fromTXTDictionary: parseTXTRecordData(data))
    }

    /// Maps an Apple Bonjour `_device-info._tcp` `model=...` identifier (e.g. `"PowerMac3,6"`,
    /// `"PowerMac10,1"`, `"PowerBook6,5"`, `"iMac"`, `"Xserve"`) to its vintage hardware silhouette.
    ///
    /// Reference: Apple `CoreTypes.bundle` / `UTType` hardware model identifier table.
    public static func hardwareIcon(forBonjourModel rawModel: String) -> VintageHardwareIcon? {
        let trimmed = VintageHardwareStringHelpers.asciiTrim(rawModel)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        // Split `<Family><major>,<minor>` when present (e.g. `powermac3,6` -> family="powermac", major=3, minor=6)
        let (family, major, minor) = parseAppleModelIdentifier(lower)

        switch family {
        case "powermac":
            // PowerMac10,1 / PowerMac10,2 = Mac mini G4 (2005)
            if major == 10 {
                return .macMiniG4
            }
            // PowerMac2,1 / 2,2 (iMac G3 Slot-Loading) & PowerMac4,1 / 4,2 / 4,5 / 6,1 / 6,3 (iMac G3/G4)
            // & PowerMac8,1 / 8,2 (iMac G5)
            if major == 2 || major == 8 {
                return .macIMacG3
            }
            if major == 4 {
                // PowerMac4,4 = eMac (all-in-one CRT); 4,1/4,2/4,5 = iMac G3/G4
                return minor == 4 ? .macAllInOne : .macIMacG3
            }
            if major == 6 {
                // PowerMac6,4 = eMac USB 2.0; 6,1 / 6,3 = iMac G4
                return minor == 4 ? .macAllInOne : .macIMacG3
            }
            // PowerMac5,1 = PowerMac G4 Cube; PowerMac1,1 (G3 B&W), 1,2 (G4 PCI), 3,x (G4), 7,x/9,x/11,x (G5)
            return .macTowerG4

        case "macmini":
            return .macMiniG4

        case "imac":
            return .macIMacG3

        case "emac":
            return .macAllInOne

        case "ibook":
            return .macIBook

        case "powerbook":
            // Apple reused the `PowerBook` model prefix for iBooks:
            // - PowerBook2,1 / 2,2 = iBook G3 Clamshell (1999-2000)
            // - PowerBook4,1 / 4,2 / 4,3 = iBook G3 Dual USB / Snow (2001-2003)
            // - PowerBook6,3 / 6,5 / 6,7 = iBook G4 (2003-2005)
            if major == 2 || major == 4 {
                return .macIBook
            }
            if major == 6, let minor, minor == 3 || minor == 5 || minor == 7 {
                return .macIBook
            }
            // PowerBook1,1 (Lombard), 3,1 (Pismo), 3,2..3,5 (TiBook), 5,x / 6,1/6,2/6,4/6,8 (AlBook)
            return .macPowerBook

        case "macbook", "macbookpro", "macbookair":
            return .macPowerBook

        case "macpro", "rackmac", "xserve":
            // G4/G5 Tower & Xserve aluminum server silhouette
            return .macTowerG4

        default:
            break
        }

        // Handle Bonjour compact model aliases (e.g. `iMac,1`, `PowerMacG4`, `Xserve`) —
        // skip strings containing spaces so human model names like `"PowerMac 7500"` or
        // `"PowerMac 8500"` are classified by exact chassis heuristics instead.
        guard !lower.contains(" ") else { return nil }
        if lower.hasPrefix("imac") { return .macIMacG3 }
        if lower.hasPrefix("ibook") { return .macIBook }
        if lower.hasPrefix("macmini") { return .macMiniG4 }
        if lower.hasPrefix("powerbook") || lower.hasPrefix("macbook") { return .macPowerBook }
        if lower.hasPrefix("powermac") || lower.hasPrefix("macpro") || lower.hasPrefix("xserve") || lower.hasPrefix("rackmac") {
            return .macTowerG4
        }
        return nil
    }

    // MARK: - 2. Apple `Gestalt('mach')` Machine ID Mapping

    /// Maps an official Apple `Gestalt('mach')` (`gestaltMachineType`) ID from
    /// *Universal Interfaces 3.4.2 (`Gestalt.h`)* to its vintage Mac chassis silhouette.
    ///
    /// Returns `nil` for `gestaltPowerMacNewWorld` (`406`) and `gestaltMacOSCompatibility` (`1206`)
    /// so caller heuristics (Bonjour model, ANA model string, or OS-era fallback) resolve the
    /// exact NewWorld chassis (iMac G3, iBook, G3 B&W, G4 Tower, etc.).
    public static func hardwareIcon(forGestaltMachineID machineID: Int32) -> VintageHardwareIcon? {
        switch machineID {
        // Compact Macs (Plus / SE / SE/30 / Classic / Classic II / XL)
        case 1,   // gestaltClassic (Mac 128K/512K)
             2,   // gestaltMacXL
             3,   // gestaltMac512KE
             4,   // gestaltMacPlus
             5,   // gestaltMacSE
             9,   // gestaltMacSE030
             17,  // gestaltMacClassic
             23:  // gestaltClassicII
            return .macCompact

        // LC Pizza Box & Low-Profile Desktops (LC / LC II / LC III / LC 475 / Quadra 605 / 610 / 660AV / PM 6100)
        case 18,  // gestaltMacIIsi
             19,  // gestaltMacLC
             27,  // gestaltMacLCIII / gestaltPerforma450
             37,  // gestaltMacLCII
             52,  // gestaltMacCentris610
             53,  // gestaltMacQuadra610
             60,  // gestaltMacCentris660AV / gestaltMacQuadra660AV
             62,  // gestaltPerforma46x
             75,  // gestaltPowerMac6100_60
             89,  // gestaltMacLC475 / gestaltPerforma47x
             94,  // gestaltMacQuadra605
             100, // gestaltPowerMac6100_66
             104, // gestaltPowerMacLC475
             119, // gestaltPowerMacCentris610
             121: // gestaltPowerMacQuadra610
            return .macPizzaBox

        // Horizontal Desktops (Mac II / IIx / IIcx / IIci / IIfx / IIvx / Centris & Quadra 650 / 630 / PM 7100-7600 / G3 Beige)
        case 6,   // gestaltMacII
             7,   // gestaltMacIIx
             8,   // gestaltMacIIcx
             11,  // gestaltMacIIci
             13,  // gestaltMacIIfx
             30,  // gestaltMacCentris650
             36,  // gestaltMacQuadra650
             42,  // gestaltPowerMac6200 / gestaltPerforma6300
             44,  // gestaltMacIIvi
             45,  // gestaltMacIIvm / gestaltPerforma600
             47,  // gestaltPowerMac7100_80
             48,  // gestaltMacIIvx
             68,  // gestaltPowerMac7500 / 7600
             98,  // gestaltMacQuadra630
             106, // gestaltPowerMacQuadra630 / LC 630
             108, // gestaltPowerMac7200
             109, // gestaltPowerMac7300
             112, // gestaltPowerMac7100_66
             120, // gestaltPowerMacCentris650
             122, // gestaltPowerMacQuadra650
             510, // gestaltPowerMacG3 (Beige G3 Desktop / MT)
             514, // gestaltPowerMac4400_160
             515: // gestaltPowerMac4400
            return .macDesktop

        // Beige Towers (Quadra 700 / 800 / 840AV / 900 / 950 / Performa 6400 / PM 6500 / 8100 / 8500 / 8600 / 9500 / 9600)
        case 12,  // gestaltPowerMac8100_120
             20,  // gestaltMacQuadra900
             22,  // gestaltMacQuadra700
             26,  // gestaltMacQuadra950
             35,  // gestaltMacQuadra800
             39,  // gestaltAWS9150_80
             40,  // gestaltPowerMac8100_110
             55,  // gestaltPowerMac8100_100
             57,  // gestaltAWS9150_120
             58,  // gestaltPowerMac6400 / gestaltPerforma6400
             65,  // gestaltPowerMac8100_80
             67,  // gestaltPowerMac9500 / 9600
             69,  // gestaltPowerMac8500 / 8600
             78,  // gestaltMacQuadra840AV
             116, // gestaltPowerMacQuadra700
             117, // gestaltPowerMacQuadra900
             118, // gestaltPowerMacQuadra950
             123, // gestaltPowerMacQuadra800
             513: // gestaltPowerMac6500
            return .macBeigeTower

        // All-in-One Performa / Color Classic / LC 5xx / PowerMac 5200-5500
        case 41,  // gestaltPowerMac5200 / 5260 / Performa 5300
             49,  // gestaltMacColorClassic / Performa 250
             56,  // gestaltMacLC520
             74,  // gestaltPowerMac5400
             80,  // gestaltPerforma550
             88,  // gestaltMacTV
             92,  // gestaltMacLC575
             99,  // gestaltMacLC580 / Performa 580
             105, // gestaltPowerMacLC575
             512: // gestaltPowerMac5500 / 20th Anniversary Mac
            return .macAllInOne

        // PowerBook & PowerBook Duo series (100 / 140-190 / Duo 210-2300 / 520-540c / 1400 / 2400 / 3400 / 5300 / G3)
        case 21,  // gestaltPowerBook170
             24,  // gestaltPowerBook100
             25,  // gestaltPowerBook140
             29,  // gestaltPowerBookDuo210
             32,  // gestaltPowerBookDuo230
             33,  // gestaltPowerBook180
             34,  // gestaltPowerBook160
             38,  // gestaltPowerBookDuo250
             50,  // gestaltPowerBook165c
             54,  // gestaltPowerBook145
             71,  // gestaltPowerBook180c
             72,  // gestaltPowerBook520 / 520c / 540 / 540c
             77,  // gestaltPowerBookDuo270c
             84,  // gestaltPowerBook165
             85,  // gestaltPowerBook190
             102, // gestaltPowerBookDuo280
             103, // gestaltPowerBookDuo280c
             115, // gestaltPowerBook150
             124, // gestaltPowerBookDuo2300
             126, // gestaltPowerBook500PPCUpgrade
             128, // gestaltPowerBook5300
             306, // gestaltPowerBook3400
             307, // gestaltPowerBook2400
             310, // gestaltPowerBook1400
             312, // gestaltPowerBookG3Series (Wallstreet)
             313, // gestaltPowerBookG3 (Kanga)
             314: // gestaltPowerBookG3Series2 (PDQ / Wallstreet II)
            return .macPowerBook

        default:
            return nil
        }
    }

    /// Returns the human-readable Classic Mac model name for an official `Gestalt('mach')` ID
    /// (from *Universal Interfaces 3.4.2 `Gestalt.h`*), or `nil` for unknown/generic IDs.
    public static func machineName(forGestaltMachineID machineID: Int32) -> String? {
        switch machineID {
        case 3: return "Macintosh 512Ke"
        case 4: return "Macintosh Plus"
        case 5: return "Macintosh SE"
        case 6: return "Macintosh II"
        case 7: return "Macintosh IIx"
        case 8: return "Macintosh IIcx"
        case 9: return "Macintosh SE/30"
        case 11: return "Macintosh IIci"
        case 13: return "Macintosh IIfx"
        case 17: return "Macintosh Classic"
        case 18: return "Macintosh IIsi"
        case 19: return "Macintosh LC"
        case 20: return "Macintosh Quadra 900"
        case 21: return "PowerBook 170"
        case 22: return "Macintosh Quadra 700"
        case 23: return "Macintosh Classic II"
        case 24: return "PowerBook 100"
        case 25: return "PowerBook 140"
        case 26: return "Macintosh Quadra 950"
        case 27: return "Macintosh LC III"
        case 30: return "Macintosh Centris 650"
        case 33: return "PowerBook 180"
        case 34: return "PowerBook 160"
        case 35: return "Macintosh Quadra 800"
        case 36: return "Macintosh Quadra 650"
        case 37: return "Macintosh LC II"
        case 41: return "Power Macintosh 5200"
        case 42: return "Power Macintosh 6200"
        case 48: return "Macintosh IIvx"
        case 49: return "Macintosh Color Classic"
        case 52: return "Macintosh Centris 610"
        case 53: return "Macintosh Quadra 610"
        case 56: return "Macintosh LC 520"
        case 58: return "Performa 6400"
        case 60: return "Macintosh Quadra 660AV"
        case 67: return "Power Macintosh 9500"
        case 68: return "Power Macintosh 7500"
        case 69: return "Power Macintosh 8500"
        case 71: return "PowerBook 180c"
        case 72: return "PowerBook 540c"
        case 74: return "Power Macintosh 5400"
        case 75, 100: return "Power Macintosh 6100"
        case 78: return "Macintosh Quadra 840AV"
        case 89: return "Macintosh LC 475"
        case 92: return "Macintosh LC 575"
        case 94: return "Macintosh Quadra 605"
        case 98: return "Macintosh Quadra 630"
        case 108: return "Power Macintosh 7200"
        case 109: return "Power Macintosh 7300"
        case 112, 47: return "Power Macintosh 7100"
        case 128: return "PowerBook 5300"
        case 306: return "PowerBook 3400"
        case 310: return "PowerBook 1400"
        case 312, 313, 314: return "PowerBook G3"
        case 510: return "Power Macintosh G3 (Beige)"
        case 512: return "Power Macintosh 5500"
        case 513: return "Power Macintosh 6500"
        default: return nil
        }
    }

    // MARK: - 3. Printer Detection (Zero Auth via NBP & PAP `product`)

    /// Classifies an AppleTalk printer into `.imageWriter`, `.styleWriter`, or `.laserWriter`
    /// using its NBP entity type, optional PostScript PAP `product` string, and optional name.
    ///
    /// Priority:
    /// 1. Explicit PAP `product` string (when available from PostScript query)
    /// 2. AppleTalk NBP entity type (`ImageWriter`, `ImageWriter II`, `LQ`, `DeskWriter`,
    ///    `Color StyleWriter`, `GrayShare`, `LaserWriter`)
    /// 3. Printer display/object name fallback
    public static func hardwareIconForPrinter(
        nbpTypes: [String] = [],
        papProduct: String? = nil,
        displayName: String? = nil
    ) -> VintageHardwareIcon {
        // Check most authoritative signals first: PAP product -> NBP types -> display name
        var signals: [String] = []
        if let prod = papProduct, !VintageHardwareStringHelpers.asciiTrim(prod).isEmpty {
            signals.append(prod)
        }
        signals.append(contentsOf: nbpTypes)
        if let name = displayName, !VintageHardwareStringHelpers.asciiTrim(name).isEmpty {
            signals.append(name)
        }

        for raw in signals {
            if let classified = classifyPrinterSignal(raw) {
                return classified
            }
        }
        return .laserWriter
    }

    /// Returns `true` when an AppleTalk NBP type string identifies a StyleWriter,
    /// Color StyleWriter, GrayShare, HP DeskWriter, or EPSON Stylus inkjet printer.
    public static func isStyleWriterOrDeskWriterNBPType(_ rawType: String) -> Bool {
        classifyPrinterSignal(rawType) == .styleWriter
    }

    private static func classifyPrinterSignal(_ raw: String) -> VintageHardwareIcon? {
        let trimmed = VintageHardwareStringHelpers.asciiTrim(raw).lowercased()
        guard !trimmed.isEmpty else { return nil }

        // Dot-matrix ImageWriter II / LQ (strictly matching NBP types "ImageWriter", "ImageWriter II", "LQ", "ImageWriter LQ")
        if trimmed == "lq"
            || trimmed.contains("imagewriter")
            || trimmed.contains("image writer") {
            return .imageWriter
        }

        // Inkjet StyleWriter / Color StyleWriter / GrayShare / HP DeskWriter
        if trimmed.contains("stylewriter")
            || trimmed.contains("style writer")
            || trimmed.contains("deskwriter")
            || trimmed.contains("desk writer")
            || trimmed.contains("deskjet")
            || trimmed.contains("epson")
            || trimmed.contains("grayshare") {
            return .styleWriter
        }

        // PostScript LaserWriter / LaserJet
        if trimmed.contains("laserwriter")
            || trimmed.contains("laser writer")
            || trimmed.contains("laserjet")
            || trimmed == "lwselect300" {
            return .laserWriter
        }

        return nil
    }

    // MARK: - 4. Classic Model Name & Hostname Heuristics

    /// Maps a descriptive hardware model string or Classic Mac hostname (e.g. `"Macintosh SE/30"`,
    /// `"Quadra 800"`, `"PowerBook G3"`, `"Bondi iMac"`, `"Apple //gs"`, `"LC III"`, `"Mac mini G4"`)
    /// to its chassis silhouette.
    ///
    /// Intentionally returns `nil` for generic stock strings (`"Macintosh"`, `"Power Macintosh"`,
    /// `"Classic Macintosh"`, `"Netatalk"`, `"Mac OS X"`, `"AfterTalk"`) so stock Classic Macs
    /// fall back cleanly to OS-era icons (`System 6`, `System 7`, `Mac OS 8`, `Mac OS 9`).
    public static func hardwareIcon(forModelOrHostName raw: String) -> VintageHardwareIcon? {
        let trimmed = VintageHardwareStringHelpers.asciiTrim(raw)
        guard !trimmed.isEmpty else { return nil }

        let lower = trimmed.lowercased()

        // Bonjour model identifiers (`PowerMac3,6`, `PowerBook6,5`, `PowerMac10,1`) have a comma. Without
        // one it is a name: "PowerMac7500" is a beige desktop, not a tower.
        if parseAppleModelIdentifier(lower).minor != nil, let icon = hardwareIcon(forBonjourModel: trimmed) {
            return icon
        }

        /// Whether one of `words` starts a word of the name and is not cut out of a longer one
        /// ("mac se" is not in "mac server"). `then` lists what may follow without a space.
        func has(_ words: String..., then suffixes: [String] = []) -> Bool {
            words.contains { containsWord(lower, $0, then: suffixes) }
        }
        let compact = VintageHardwareStringHelpers.alphanumericLowercase(lower)

        // Never hijack generic stock AFP / server strings — let OS-era / fileServer fallback handle them.
        if compact == "macintosh"
            || compact == "powermacintosh"
            || compact == "classicmacintosh"
            || compact == "macintoshmacosx"
            || compact == "macosx"
            || compact == "macos"
            || compact == "aftertalk"
            || lower.contains("netatalk")
            || lower.contains("synology")
            || lower.contains("appleshare ip") {
            return nil
        }

        // 1. Apple IIgs (`Apple IIgs`, `Apple //gs`, `IIgs`, `2gs`)
        if compact.contains("iigs")
            || compact.contains("apple2gs")
            || lower.contains("//gs")
            || lower.contains("ii gs") {
            return .appleIIgs
        }

        // 2. Mac mini (`Mac mini`, `Mac mini G4`)
        if has("mac mini", "macmini", then: ["g4"]) {
            return .macMiniG4
        }

        // 3. iBook (`iBook`, `iBook G3`, `iBook G4`, `Clamshell`)
        if has("ibook", then: ["g3", "g4"]) || trimmed.contains("iBook") || lower.contains("clamshell") {
            return .macIBook
        }

        // 4. iMac (`iMac`, `iMac G3`, `Bondi`)
        if has("imac", then: ["g3", "g4", "g5"]) || trimmed.contains("iMac") || has("bondi") {
            return .macIMacG3
        }

        // 5. PowerBook (`PowerBook 140`, `PowerBook 540c`, `PowerBook G3`, `Wallstreet`, `Pismo`, `Lombard`, `TiBook`)
        if compact.contains("powerbook")
            || lower.contains("wallstreet")
            || lower.contains("pismo")
            || lower.contains("lombard")
            || lower.contains("tibook")
            || lower.hasPrefix("macbook")
            || has("kanga") {
            return .macPowerBook
        }

        // 6. All-in-One Performas & Color Classic (check BEFORE generic Compact/Classic and LC!)
        if lower.contains("color classic")
            || lower.contains("colour classic")
            || lower.contains("mac tv")
            || lower.contains("macintosh tv")
            || has("emac") || trimmed.contains("eMac")
            || matchesAnyModelNumber(lower, prefixes: ["performa", "lc", "powermac", "power mac", "power macintosh", "mac"], numbers: [
                "250", "520", "550", "575", "577", "578", "580", "588",
                "5200", "5260", "5300", "5400", "5500",
            ]) {
            return .macAllInOne
        }

        // 7. Compact Macs (`Plus`, `SE/30`, `Mac SE`, `Classic`, `Classic II`, `128K`, `512K`, `512Ke`, `Performa 200`)
        if lower.contains("se/30")
            || lower.contains("se30")
            || has("mac plus", "macintosh plus", "mac se", "macintosh se", "mac classic", "macintosh classic")
            || lower.contains("classic ii")
            || lower.contains("128k")
            || lower.contains("512k")
            || matchesAnyModelNumber(lower, prefixes: ["performa"], numbers: ["200"]) {
            return .macCompact
        }

        // 8. G3 Blue & White / G4 / G5 Towers (check BEFORE Beige G3 Desktop / generic PowerMac!)
        if has("g4", "g5", "powermac g4", "powermacg4", "powermac g5", "powermacg5", "macpro", "rackmac")
            || lower.contains("blue & white")
            || lower.contains("blue and white")
            || lower.contains("b&w")
            || lower.contains("yosemite")
            || lower.contains("sawtooth")
            || lower.contains("quicksilver")
            || lower.contains("mirrored drive")
            || has("mdd")
            || lower.contains("graphite")
            || lower.contains("xserve") {
            return .macTowerG4
        }

        // 9. Beige Towers (Quadra 700 / 800 / 840AV / 900 / 950 / Performa 6400 / PowerMac 6500 / 8100 / 8500 / 8600 / 9500 / 9600)
        if matchesAnyModelNumber(lower, prefixes: ["quadra", "performa", "powermac", "power mac", "power macintosh", "workgroup server", "aws", "mac"], numbers: [
            "700", "800", "840", "840av", "900", "950",
            "6400", "6500", "8100", "8150", "8500", "8550", "8600", "9150", "9500", "9600", "9650",
        ]) {
            return .macBeigeTower
        }

        // 10. LC Pizza Box (`LC`, `LC II`, `LC III`, `LC 475`, `Quadra 605`, `610`, `660AV`, `Centris 610`, `Performa 4xx`, `PowerMac 6100`, `IIsi`)
        if lower.contains("pizza box")
            || lower.contains("pizzabox")
            || lower.contains("iisi")
            || matchesWordToken(lower, token: "lc")
            || lower.contains("lc ii")
            || lower.contains("lc iii")
            || has("lc2", "lc3")
            || matchesAnyModelNumber(lower, prefixes: ["lc", "quadra", "centris", "performa", "powermac", "power mac", "power macintosh", "mac"], numbers: [
                "400", "405", "410", "430", "450", "460", "466", "467", "475", "476",
                "605", "610", "660", "660av", "6100", "6110", "6112", "6115", "6116", "6117", "6118",
            ]) {
            return .macPizzaBox
        }

        // 11. Horizontal Desktops (`Mac II`, `IIx`, `IIcx`, `IIci`, `IIfx`, `IIvi`, `IIvx`, `Centris/Quadra 650`, `630`, `PowerMac 7100-7600`, `4400`, `Beige G3`)
        if lower.contains("iici")
            || lower.contains("iicx")
            || lower.contains("iifx")
            || lower.contains("iivi")
            || lower.contains("iivx")
            || has("mac ii", "macintosh ii", then: ["x"])
            || lower.contains("beige g3")
            || lower.contains("g3 desktop")
            || matchesAnyModelNumber(lower, prefixes: ["centris", "quadra", "performa", "lc", "powermac", "power mac", "power macintosh", "mac"], numbers: [
                "600", "630", "631", "635", "636", "637", "638", "650",
                "4400", "6200", "6300", "6320", "6360", "7100", "7200", "7220", "7300", "7500", "7600",
            ]) {
            return .macDesktop
        }

        return nil
    }

    // MARK: - Unified Resolution Pipeline

    /// Resolves the best `VintageHardwareIcon` from all automatic hardware signals in priority order:
    /// 1. Dedicated printer classification (PAP `product` -> NBP entity type -> name)
    /// 2. Bonjour `_device-info._tcp` `model=...` TXT record
    /// 3. Apple `Gestalt('mach')` machine ID
    /// 4. Explicit hardware model string (ANA `machineModel` / AFP `machineType`)
    /// 5. Classic hostname heuristic (display title / NBP object name)
    ///
    /// Returns `nil` when no specific vintage hardware chassis could be determined so callers
    /// fall back cleanly to OS-era icons (`System 6`, `System 7`, `Mac OS 8`, `Mac OS 9`, or `AppleShare`).
    public static func detectAutomaticHardwareIcon(
        isDedicatedPrinter: Bool,
        bonjourModel: String? = nil,
        gestaltMachineID: Int32? = nil,
        machineType: String? = nil,
        displayName: String? = nil,
        nbpTypes: [String] = [],
        papProduct: String? = nil
    ) -> VintageHardwareIcon? {
        if isDedicatedPrinter {
            return hardwareIconForPrinter(
                nbpTypes: nbpTypes,
                papProduct: papProduct,
                displayName: displayName
            )
        }
        if let bonjourModel, let hit = hardwareIcon(forBonjourModel: bonjourModel) {
            return hit
        }
        if let machID = gestaltMachineID, let hit = hardwareIcon(forGestaltMachineID: machID) {
            return hit
        }
        if let machineType, let hit = hardwareIcon(forModelOrHostName: machineType) {
            return hit
        }
        if let displayName, let hit = hardwareIcon(forModelOrHostName: displayName) {
            return hit
        }
        return nil
    }

    // MARK: - Private Pure-Swift Parsing Helpers (WASI / FoundationEssentials Safe)

    /// Parses `"powermac3,6"` into `("powermac", 3, 6)` without regex or ICU APIs.
    private static func parseAppleModelIdentifier(_ lower: String) -> (family: String, major: Int?, minor: Int?) {
        var family = ""
        var i = lower.startIndex
        while i < lower.endIndex {
            let ch = lower[i]
            if let v = ch.asciiValue, v >= 97 && v <= 122 {
                family.append(ch)
                i = lower.index(after: i)
            } else {
                break
            }
        }
        guard !family.isEmpty else { return ("", nil, nil) }
        if i == lower.endIndex {
            return (family, nil, nil)
        }
        let rest = lower[i...]
        // Accept `<digits>,<digits>` (e.g. `3,6`) or `,<digits>` (e.g. `imac,1`)
        if let commaIdx = rest.firstIndex(of: ",") {
            let majStr = rest[rest.startIndex..<commaIdx]
            let minStr = rest[rest.index(after: commaIdx)...]
            let maj = majStr.isEmpty ? nil : Int(majStr)
            let min = minStr.isEmpty ? nil : Int(minStr)
            if (majStr.isEmpty || maj != nil) && (minStr.isEmpty || min != nil) {
                return (family, maj, min)
            }
        }
        return ("", nil, nil)
    }

    /// Returns `true` when `lower` contains `<prefix> <num>` or `<prefix><num>` on word boundaries.
    private static func matchesAnyModelNumber(
        _ lower: String,
        prefixes: [String],
        numbers: [String]
    ) -> Bool {
        for prefix in prefixes {
            guard lower.contains(prefix) else { continue }
            for num in numbers {
                if matchesPrefixedNumber(lower, prefix: prefix, number: num) {
                    return true
                }
            }
        }
        return false
    }

    private static func matchesPrefixedNumber(_ text: String, prefix: String, number: String) -> Bool {
        let bytes = Array(text.utf8)
        let pBytes = Array(prefix.utf8)
        let nBytes = Array(number.utf8)
        guard pBytes.count + nBytes.count <= bytes.count else { return false }

        var idx = 0
        while idx + pBytes.count <= bytes.count {
            var matchedPrefix = true
            for j in 0..<pBytes.count {
                if bytes[idx + j] != pBytes[j] {
                    matchedPrefix = false
                    break
                }
            }
            if matchedPrefix {
                // Ensure prefix starts on a word boundary
                let beforeOK = (idx == 0) || !isASCIIAlnum(bytes[idx - 1])
                if beforeOK {
                    var after = idx + pBytes.count
                    // Skip optional separator spaces / hyphens / slashes between prefix and number
                    while after < bytes.count && (bytes[after] == 0x20 || bytes[after] == 0x2D || bytes[after] == 0x2F) {
                        after += 1
                    }
                    if after + nBytes.count <= bytes.count {
                        var matchedNum = true
                        for k in 0..<nBytes.count {
                            if bytes[after + k] != nBytes[k] {
                                matchedNum = false
                                break
                            }
                        }
                        let endPos = after + nBytes.count
                        let afterOK = (endPos == bytes.count) || !isASCIIAlnum(bytes[endPos])
                        if matchedNum && afterOK {
                            return true
                        }
                    }
                }
            }
            idx += 1
        }
        return false
    }

    /// Whether `word` starts a word of `text` and no letter follows it, other than one of `suffixes`.
    private static func containsWord(_ text: String, _ word: String, then suffixes: [String]) -> Bool {
        let bytes = Array(text.utf8), word = Array(word.utf8)
        guard bytes.count >= word.count else { return false }
        return (0...(bytes.count - word.count)).contains { start in
            guard bytes[start...].starts(with: word), start == 0 || !isASCIIAlnum(bytes[start - 1]) else { return false }
            let rest = bytes[(start + word.count)...]
            guard let next = rest.first, isASCIIAlnum(next), !(0x30...0x39).contains(next) else { return true }
            return suffixes.contains { rest.starts(with: $0.utf8) }
        }
    }

    /// Returns `true` when `token` appears as a standalone ASCII word inside `lower`.
    private static func matchesWordToken(_ lower: String, token: String) -> Bool {
        let bytes = Array(lower.utf8)
        let tBytes = Array(token.utf8)
        guard !tBytes.isEmpty, tBytes.count <= bytes.count else { return false }
        var idx = 0
        while idx + tBytes.count <= bytes.count {
            var ok = true
            for j in 0..<tBytes.count {
                if bytes[idx + j] != tBytes[j] {
                    ok = false
                    break
                }
            }
            if ok {
                let leftOK = (idx == 0) || !isASCIIAlnum(bytes[idx - 1])
                let rightIdx = idx + tBytes.count
                let rightOK = (rightIdx == bytes.count) || !isASCIIAlnum(bytes[rightIdx])
                if leftOK && rightOK {
                    return true
                }
            }
            idx += 1
        }
        return false
    }

    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
    }
}

// MARK: - Internal WASI-Safe ASCII String Helpers

/// Pure-Swift string helpers avoiding Foundation `trimmingCharacters` / `replacingOccurrences`
/// (which differ or pull extra ICU/Foundation surface on WASI `FoundationEssentials`).
enum VintageHardwareStringHelpers {
    static func asciiTrim(_ s: String) -> String {
        var start = s.startIndex
        var end = s.endIndex
        while start < end, isWhitespace(s[start]) {
            start = s.index(after: start)
        }
        while end > start {
            let prev = s.index(before: end)
            if isWhitespace(s[prev]) {
                end = prev
            } else {
                break
            }
        }
        return String(s[start..<end])
    }

    static func alphanumericLowercase(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            if let v = ch.asciiValue {
                if (v >= 48 && v <= 57) || (v >= 97 && v <= 122) {
                    out.append(ch)
                } else if v >= 65 && v <= 90 {
                    out.append(Character(UnicodeScalar(v + 32)))
                }
            }
        }
        return out
    }

    private static func isWhitespace(_ ch: Character) -> Bool {
        ch == " " || ch == "\t" || ch == "\n" || ch == "\r"
    }
}
