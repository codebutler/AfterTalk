// VintageHardwareIconCatalogTests.swift
// AfterTalkClientTests
//
// Unit tests for Issue #362:
// - Bonjour `_device-info._tcp` TXT record parsing & Apple model identifier mapping
// - Apple `Gestalt('mach')` machine ID mapping (Universal Interfaces 3.4.2 `Gestalt.h`)
// - Classic model name / hostname heuristics & generic stock OS-era fallback
// - Printer zero-auth NBP & PAP `product` classification (LaserWriter, ImageWriter, StyleWriter/DeskWriter)
// - Persisted per-host manual override store (MAC / AppleTalk / TCP / hostname priority + Automatic reset)
// - End-to-end `NetworkMapSnapshot.build(from:)` integration with overrides and automatic detection

import Foundation
import Testing
@testable import AfterTalkClient

struct VintageHardwareIconCatalogTests {

    // MARK: - Bonjour `_device-info._tcp` TXT & Model Mapping

    @Test func bonjourTXTRecordParsingAndModelExtraction() {
        // RFC 6763 length-prefixed TXT record: `model=PowerMac10,1` + `osxvers=8`
        func txtEntry(_ s: String) -> [UInt8] {
            let b = Array(s.utf8)
            return [UInt8(b.count)] + b
        }
        let raw = Data(txtEntry("osxvers=8") + txtEntry("model=PowerMac10,1") + txtEntry("flagonly"))
        let parsed = VintageHardwareIconCatalog.parseTXTRecordData(raw)
        #expect(parsed["osxvers"] == "8")
        #expect(parsed["model"] == "PowerMac10,1")
        #expect(parsed["flagonly"] == "")
        #expect(VintageHardwareIconCatalog.extractBonjourModel(fromTXTRecordData: raw) == "PowerMac10,1")

        // Case-insensitive dictionary extraction
        #expect(VintageHardwareIconCatalog.extractBonjourModel(fromTXTDictionary: ["Model": " PowerBook6,5 "]) == "PowerBook6,5")
    }

    @Test func bonjourModelIdentifierMappings() {
        // PowerMac G3 B&W / G4 / G5 Towers & Xserve
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac1,1") == .macTowerG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac3,6") == .macTowerG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac7,3") == .macTowerG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac11,2") == .macTowerG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "Xserve") == .macTowerG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "RackMac3,1") == .macTowerG4)

        // Mac mini G4 (`PowerMac10,1`, `PowerMac10,2`) & `Macmini`
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac10,1") == .macMiniG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac10,2") == .macMiniG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "Macmini1,1") == .macMiniG4)

        // iMac G3 / G4 / G5 & eMac
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac2,1") == .macIMacG3)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac4,1") == .macIMacG3)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "iMac") == .macIMacG3)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "iMac,1") == .macIMacG3)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac4,4") == .macAllInOne) // eMac
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac6,4") == .macAllInOne) // eMac USB 2.0

        // iBook G3/G4 (`PowerBook2,1`, `PowerBook4,x`, `PowerBook6,3/6,5/6,7`) vs PowerBook (`PowerBook3,1`, `PowerBook5,x`, `PowerBook6,1`)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook2,1") == .macIBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook4,3") == .macIBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook6,5") == .macIBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "iBook") == .macIBook)

        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook1,1") == .macPowerBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook3,1") == .macPowerBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook5,6") == .macPowerBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook6,1") == .macPowerBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "MacBookPro1,1") == .macPowerBook)

        // Unrecognized string returns nil
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "UnknownDevice") == nil)
    }

    // MARK: - Apple `Gestalt('mach')` Machine ID Mapping

    @Test func gestaltMachineIDMappings() {
        // Compact Macs (Plus=4, SE=5, SE/30=9, Classic=17, Classic II=23)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 4) == .macCompact)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 5) == .macCompact)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 9) == .macCompact)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 17) == .macCompact)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 23) == .macCompact)

        // LC Pizza Box (LC=19, LC III=27, LC II=37, LC 475=89, Quadra 605=94)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 19) == .macPizzaBox)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 27) == .macPizzaBox)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 37) == .macPizzaBox)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 89) == .macPizzaBox)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 94) == .macPizzaBox)

        // Horizontal Desktop (Mac II=6, IIci=11, Centris 650=30, Quadra 650=36, PowerMac 7500=68)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 6) == .macDesktop)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 11) == .macDesktop)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 30) == .macDesktop)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 36) == .macDesktop)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 68) == .macDesktop)

        // Beige Tower (Quadra 700=22, Quadra 800=35, Performa 6400=58, PM 9500=67, PM 8500=69, Quadra 840AV=78)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 22) == .macBeigeTower)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 35) == .macBeigeTower)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 58) == .macBeigeTower)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 67) == .macBeigeTower)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 69) == .macBeigeTower)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 78) == .macBeigeTower)

        // All-in-One Performa & Color Classic (PM 5200=41, Color Classic=49, LC 575=92, PM 5500=512)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 41) == .macAllInOne)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 49) == .macAllInOne)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 92) == .macAllInOne)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 512) == .macAllInOne)

        // PowerBook (PB 100=24, PB 540c=72, PB 5300=128, PB 1400=310, PB G3=312/313/314)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 24) == .macPowerBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 72) == .macPowerBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 128) == .macPowerBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 310) == .macPowerBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 312) == .macPowerBook)

        // NewWorld (406) & Classic Compatibility (1206) intentionally return nil so model-name / Bonjour resolves exact chassis
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 406) == nil)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 1206) == nil)

        // Machine display names
        #expect(VintageHardwareIconCatalog.machineName(forGestaltMachineID: 37) == "Macintosh LC II")
        #expect(VintageHardwareIconCatalog.machineName(forGestaltMachineID: 78) == "Macintosh Quadra 840AV")
        #expect(VintageHardwareIconCatalog.machineName(forGestaltMachineID: 72) == "PowerBook 540c")
    }

    // MARK: - Model Name / Hostname Heuristics & Stock Fallback

    @Test func classicModelNameAndHostnameHeuristics() {
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Macintosh SE/30") == .macCompact)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Mac Plus") == .macCompact)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Macintosh LC III") == .macPizzaBox)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Quadra 605") == .macPizzaBox)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Macintosh IIci") == .macDesktop)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "PowerMac 7500") == .macDesktop)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Quadra 800") == .macBeigeTower)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "PowerMac 8500") == .macBeigeTower)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Performa 575") == .macAllInOne)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Color Classic") == .macAllInOne)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "PowerBook G3") == .macPowerBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Bondi iMac") == .macIMacG3)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Tangerine iBook") == .macIBook)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "PowerMac G3 B&W") == .macTowerG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Power Mac G4 (Quicksilver)") == .macTowerG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Mac mini G4") == .macMiniG4)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Apple //gs") == .appleIIgs)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Apple IIgs") == .appleIIgs)

        // Stock generic strings MUST return nil so OS-era icons take over cleanly
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Macintosh") == nil)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Power Macintosh") == nil)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Classic Macintosh") == nil)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Mac9") == nil)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Netatalk3.1.18") == nil)
    }

    @Test func namesThatOnlyContainAModelName() {
        for name in ["Mac Server", "Macintosh Server", "Levi Mac", "Naomi Mac", "Levi Book", "Theo's Machine", "Mac Ministry", "Kangaroo"] {
            #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: name) == nil, "\(name)")
        }
        for (name, icon): (String, VintageHardwareIcon) in [
            ("PowerMac7500", .macDesktop), ("PowerMac3,6", .macTowerG4), ("PowerMacG4", .macTowerG4), ("PowerMac10,1", .macMiniG4),
            ("EricsiMac", .macIMacG3), ("imac-lab", .macIMacG3), ("iMacG5", .macIMacG3), ("iBookG4", .macIBook), ("Mac SE", .macCompact),
            ("Macintosh IIx", .macDesktop), ("eMac", .macAllInOne), ("MacBookPro", .macPowerBook), ("macmini", .macMiniG4),
        ] {
            #expect(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: name) == icon, "\(name)")
        }
    }

    @Test(arguments: [" \t", "\r\n", "\n", "\r"])
    func whiteSpaceAroundAModelDoesNotMatter(space: String) {
        let icon = VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "iMac,1")
        #expect(icon != nil)
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: space + "iMac,1" + space) == icon)
        #expect(VintageHardwareHostIdentity.normalizedHost(space + "Quadra.local" + space)
            == VintageHardwareHostIdentity.normalizedHost("Quadra.local"))
        #expect(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: space) == nil)
    }

    // MARK: - Printer NBP & PAP `product` Classification

    @Test func printerNBPAndPAPProductClassification() {
        #expect(VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["LaserWriter"]) == .laserWriter)
        #expect(VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["ImageWriter"]) == .imageWriter)
        #expect(VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["LQ"]) == .imageWriter)
        #expect(VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["DeskWriter"]) == .styleWriter)
        #expect(VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["Color StyleWriter"]) == .styleWriter)
        #expect(VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["GrayShare"]) == .styleWriter)
        // PAP `product` overrides generic NBP type
        #expect(VintageHardwareIconCatalog.hardwareIconForPrinter(
                nbpTypes: ["LaserWriter"],
                papProduct: "(Color StyleWriter 2400)"
            ) == .styleWriter)
        #expect(VintageHardwareIconCatalog.hardwareIconForPrinter(
                nbpTypes: ["LaserWriter"],
                papProduct: "(LaserWriter 16/600 PS)"
            ) == .laserWriter)
    }

    // MARK: - Per-Host Manual Override Persistence & Reset

    @Test func overrideStorePersistencePriorityAndAutomaticReset() {
        let suiteName = "AfterTalkTests.HardwareIconOverrides.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Unable to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = VintageHardwareIconOverrideStore(defaults: defaults)
        #expect(store.loadAll().isEmpty)

        // MAC address takes priority as primary storage key
        let macHost = VintageHardwareHostIdentity(
            macAddress: "00:05:02:AA:BB:CC",
            appleTalkAddress: "100.42",
            hostname: "Studio Mac"
        )
        #expect(macHost.primaryKey == "mac:000502aabbcc")

        store.setOverride(.macIMacG3, for: macHost)
        #expect(store.override(for: macHost) == .macIMacG3)

        // Survives re-instantiation & AppleTalk node change when MAC matches
        let reloaded = VintageHardwareIconOverrideStore(defaults: defaults)
        let movedNode = VintageHardwareHostIdentity(
            macAddress: "00-05-02-aa-bb-cc",
            appleTalkAddress: "100.99",
            hostname: "Renamed Mac"
        )
        #expect(reloaded.override(for: movedNode) == .macIMacG3)

        // Resetting to nil ("Automatic") clears the override cleanly
        reloaded.setOverride(nil, for: movedNode)
        #expect(reloaded.override(for: macHost) == nil)
        #expect(reloaded.loadAll().isEmpty)

        // Without a MAC address the name counts, since another Mac can get the same AppleTalk address.
        let named = VintageHardwareHostIdentity(appleTalkAddress: "200.88.254", hostname: "Retro Box")
        reloaded.setOverride(.appleIIgs, for: named)
        #expect(reloaded.override(for: VintageHardwareHostIdentity(appleTalkAddress: "200.12", hostname: "Retro Box")) == .appleIIgs)
        #expect(reloaded.override(for: VintageHardwareHostIdentity(appleTalkAddress: "200.88", hostname: "Other")) == nil)

        let unnamed = VintageHardwareHostIdentity(appleTalkAddress: "200.99.254")
        reloaded.setOverride(.macPizzaBox, for: unnamed)
        #expect(reloaded.override(for: VintageHardwareHostIdentity(appleTalkAddress: "200.99")) == .macPizzaBox)
    }

    // MARK: - End-to-End NetworkMapSnapshot Integration

    @Test func networkMapSnapshotResolvesHardwareIconsAndAppliesOverrides() {
        let overrideIdentity = VintageHardwareHostIdentity(appleTalkAddress: "100.10", hostname: "Mac9")
        let overrides: [String: VintageHardwareIcon] = [
            overrideIdentity.primaryKey!: .macPizzaBox,
        ]

        let input = NetworkMapInput(
            hubName: "AfterTalk",
            localPorts: [
                NetworkMapPortInput(id: "port:etherTalk:en0", label: "EtherTalk", fabric: .etherTalk, interfaceName: "en0"),
            ],
            nbpEntities: [
                // Generic stock Mac9 with manual override -> .macPizzaBox
                NetworkMapNBPEntityInput(id: "e1", object: "Mac9", type: "AFPServer", network: 100, node: 10, socket: 250, interfaceName: "en0", isAFP: true, afpVersions: ["AFP2.2"]),
                // Generic stock Mac7 with NO override -> falls back cleanly to OS-era .macSystem7
                NetworkMapNBPEntityInput(id: "e2", object: "Mac7", type: "AFPServer", network: 100, node: 11, socket: 250, interfaceName: "en0", isAFP: true, afpVersions: ["AFPVersion 2.1"]),
                // Color StyleWriter printer -> .styleWriter
                NetworkMapNBPEntityInput(id: "p1", object: "Color StyleWriter 2400", type: "Color StyleWriter", network: 100, node: 72, socket: 130, interfaceName: "en0", isPrinter: true),
            ],
            tcpServers: [
                // Bonjour `_device-info._tcp` Mac mini G4 (`PowerMac10,1`) -> .macMiniG4
                NetworkMapTCPServerInput(
                    id: "b1",
                    name: "Studio Server",
                    host: "192.168.1.40",
                    port: 548,
                    transportKind: "bonjour",
                    bonjourDeviceModel: "PowerMac10,1",
                    afpVersions: ["AFP3.2"]
                ),
            ],
            remoteControlHosts: [
                // ANA host with Gestalt('mach') = 78 (Quadra 840AV) -> .macBeigeTower
                NetworkMapRemoteHostInput(
                    id: "ana-1",
                    name: "Lab Workstation",
                    network: 100,
                    node: 50,
                    interfaceName: "en0",
                    hasANA: true,
                    osVersionBCD: 0x0860,
                    gestaltMachineID: 78
                ),
            ],
            hardwareIconOverrides: overrides
        )

        let snap = NetworkMapSnapshot.build(from: input)

        let mac9 = snap.nodes.first { $0.title == "Mac9" }
        #expect(mac9?.icon == .macPizzaBox)
        #expect(mac9?.isManualIconOverride == true)

        let mac7 = snap.nodes.first { $0.title == "Mac7" }
        #expect(mac7?.icon == .macSystem7)
        #expect(mac7?.isManualIconOverride == false)

        let sw = snap.nodes.first { $0.title == "Color StyleWriter 2400" }
        #expect(sw?.icon == .styleWriter)
        #expect(sw?.isDedicatedPrinter ?? false)

        let mini = snap.nodes.first { $0.title == "Studio Server" }
        #expect(mini?.icon == .macMiniG4)
        #expect(mini?.bonjourDeviceModel == "PowerMac10,1")

        let q840 = snap.nodes.first { $0.title == "Lab Workstation" }
        #expect(q840?.icon == .macBeigeTower)
        #expect(q840?.gestaltMachineID == 78)
    }

    @Test func vintageHardwareIconParseAliasesAndAllCasesHaveResourceNames() {
        #expect(VintageHardwareIcon.parse("macMiniG4") == .macMiniG4)
        #expect(VintageHardwareIcon.parse("Pizza Box") == .macPizzaBox)
        #expect(VintageHardwareIcon.parse("apple2gs") == .appleIIgs)
        #expect(VintageHardwareIcon.parse("deskwriter") == .styleWriter)
        #expect(VintageHardwareIcon.parse("not-a-real-icon") == nil)

        for icon in VintageHardwareIcon.allCases {
            #expect(!icon.resourceName32.isEmpty)
            #expect(icon.resourceName16.hasSuffix("_16"))
            #expect(!icon.displayName.isEmpty)
            #expect(!icon.exampleModels.isEmpty)
            #expect(icon.networkMapIconKind.vintageHardwareIcon == icon)
        }
    }
}
