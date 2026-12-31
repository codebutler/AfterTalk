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
import XCTest
@testable import AfterTalkClient

final class VintageHardwareIconCatalogTests: XCTestCase {

    // MARK: - Bonjour `_device-info._tcp` TXT & Model Mapping

    func testBonjourTXTRecordParsingAndModelExtraction() {
        // RFC 6763 length-prefixed TXT record: `model=PowerMac10,1` + `osxvers=8`
        func txtEntry(_ s: String) -> [UInt8] {
            let b = Array(s.utf8)
            return [UInt8(b.count)] + b
        }
        let raw = Data(txtEntry("osxvers=8") + txtEntry("model=PowerMac10,1") + txtEntry("flagonly"))
        let parsed = VintageHardwareIconCatalog.parseTXTRecordData(raw)
        XCTAssertEqual(parsed["osxvers"], "8")
        XCTAssertEqual(parsed["model"], "PowerMac10,1")
        XCTAssertEqual(parsed["flagonly"], "")
        XCTAssertEqual(VintageHardwareIconCatalog.extractBonjourModel(fromTXTRecordData: raw), "PowerMac10,1")

        // Case-insensitive dictionary extraction
        XCTAssertEqual(
            VintageHardwareIconCatalog.extractBonjourModel(fromTXTDictionary: ["Model": " PowerBook6,5 "]),
            "PowerBook6,5"
        )
    }

    func testBonjourModelIdentifierMappings() {
        // PowerMac G3 B&W / G4 / G5 Towers & Xserve
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac1,1"), .macTowerG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac3,6"), .macTowerG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac7,3"), .macTowerG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac11,2"), .macTowerG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "Xserve"), .macTowerG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "RackMac3,1"), .macTowerG4)

        // Mac mini G4 (`PowerMac10,1`, `PowerMac10,2`) & `Macmini`
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac10,1"), .macMiniG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac10,2"), .macMiniG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "Macmini1,1"), .macMiniG4)

        // iMac G3 / G4 / G5 & eMac
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac2,1"), .macIMacG3)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac4,1"), .macIMacG3)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "iMac"), .macIMacG3)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "iMac,1"), .macIMacG3)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac4,4"), .macAllInOne) // eMac
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerMac6,4"), .macAllInOne) // eMac USB 2.0

        // iBook G3/G4 (`PowerBook2,1`, `PowerBook4,x`, `PowerBook6,3/6,5/6,7`) vs PowerBook (`PowerBook3,1`, `PowerBook5,x`, `PowerBook6,1`)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook2,1"), .macIBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook4,3"), .macIBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook6,5"), .macIBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "iBook"), .macIBook)

        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook1,1"), .macPowerBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook3,1"), .macPowerBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook5,6"), .macPowerBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "PowerBook6,1"), .macPowerBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "MacBookPro1,1"), .macPowerBook)

        // Unrecognized string returns nil
        XCTAssertNil(VintageHardwareIconCatalog.hardwareIcon(forBonjourModel: "UnknownDevice"))
    }

    // MARK: - Apple `Gestalt('mach')` Machine ID Mapping

    func testGestaltMachineIDMappings() {
        // Compact Macs (Plus=4, SE=5, SE/30=9, Classic=17, Classic II=23)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 4), .macCompact)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 5), .macCompact)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 9), .macCompact)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 17), .macCompact)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 23), .macCompact)

        // LC Pizza Box (LC=19, LC III=27, LC II=37, LC 475=89, Quadra 605=94)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 19), .macPizzaBox)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 27), .macPizzaBox)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 37), .macPizzaBox)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 89), .macPizzaBox)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 94), .macPizzaBox)

        // Horizontal Desktop (Mac II=6, IIci=11, Centris 650=30, Quadra 650=36, PowerMac 7500=68)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 6), .macDesktop)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 11), .macDesktop)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 30), .macDesktop)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 36), .macDesktop)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 68), .macDesktop)

        // Beige Tower (Quadra 700=22, Quadra 800=35, Performa 6400=58, PM 9500=67, PM 8500=69, Quadra 840AV=78)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 22), .macBeigeTower)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 35), .macBeigeTower)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 58), .macBeigeTower)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 67), .macBeigeTower)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 69), .macBeigeTower)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 78), .macBeigeTower)

        // All-in-One Performa & Color Classic (PM 5200=41, Color Classic=49, LC 575=92, PM 5500=512)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 41), .macAllInOne)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 49), .macAllInOne)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 92), .macAllInOne)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 512), .macAllInOne)

        // PowerBook (PB 100=24, PB 540c=72, PB 5300=128, PB 1400=310, PB G3=312/313/314)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 24), .macPowerBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 72), .macPowerBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 128), .macPowerBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 310), .macPowerBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 312), .macPowerBook)

        // NewWorld (406) & Classic Compatibility (1206) intentionally return nil so model-name / Bonjour resolves exact chassis
        XCTAssertNil(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 406))
        XCTAssertNil(VintageHardwareIconCatalog.hardwareIcon(forGestaltMachineID: 1206))

        // Machine display names
        XCTAssertEqual(VintageHardwareIconCatalog.machineName(forGestaltMachineID: 37), "Macintosh LC II")
        XCTAssertEqual(VintageHardwareIconCatalog.machineName(forGestaltMachineID: 78), "Macintosh Quadra 840AV")
        XCTAssertEqual(VintageHardwareIconCatalog.machineName(forGestaltMachineID: 72), "PowerBook 540c")
    }

    // MARK: - Model Name / Hostname Heuristics & Stock Fallback

    func testClassicModelNameAndHostnameHeuristics() {
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Macintosh SE/30"), .macCompact)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Mac Plus"), .macCompact)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Macintosh LC III"), .macPizzaBox)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Quadra 605"), .macPizzaBox)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Macintosh IIci"), .macDesktop)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "PowerMac 7500"), .macDesktop)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Quadra 800"), .macBeigeTower)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "PowerMac 8500"), .macBeigeTower)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Performa 575"), .macAllInOne)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Color Classic"), .macAllInOne)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "PowerBook G3"), .macPowerBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Bondi iMac"), .macIMacG3)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Tangerine iBook"), .macIBook)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "PowerMac G3 B&W"), .macTowerG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Power Mac G4 (Quicksilver)"), .macTowerG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Mac mini G4"), .macMiniG4)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Apple //gs"), .appleIIgs)
        XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Apple IIgs"), .appleIIgs)

        // Stock generic strings MUST return nil so OS-era icons take over cleanly
        XCTAssertNil(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Macintosh"))
        XCTAssertNil(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Power Macintosh"))
        XCTAssertNil(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Classic Macintosh"))
        XCTAssertNil(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Mac9"))
        XCTAssertNil(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: "Netatalk3.1.18"))
    }

    func testNamesThatOnlyContainAModelName() {
        for name in ["Mac Server", "Macintosh Server", "Levi Mac", "Naomi Mac", "Levi Book", "Theo's Machine", "Mac Ministry", "Kangaroo"] {
            XCTAssertNil(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: name), name)
        }
        for (name, icon): (String, VintageHardwareIcon) in [
            ("PowerMac7500", .macDesktop), ("PowerMac3,6", .macTowerG4), ("PowerMacG4", .macTowerG4), ("PowerMac10,1", .macMiniG4),
            ("EricsiMac", .macIMacG3), ("imac-lab", .macIMacG3), ("iMacG5", .macIMacG3), ("iBookG4", .macIBook), ("Mac SE", .macCompact),
            ("Macintosh IIx", .macDesktop), ("eMac", .macAllInOne), ("MacBookPro", .macPowerBook), ("macmini", .macMiniG4),
        ] {
            XCTAssertEqual(VintageHardwareIconCatalog.hardwareIcon(forModelOrHostName: name), icon, name)
        }
    }

    // MARK: - Printer NBP & PAP `product` Classification

    func testPrinterNBPAndPAPProductClassification() {
        XCTAssertEqual(
            VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["LaserWriter"]),
            .laserWriter
        )
        XCTAssertEqual(
            VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["ImageWriter"]),
            .imageWriter
        )
        XCTAssertEqual(
            VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["LQ"]),
            .imageWriter
        )
        XCTAssertEqual(
            VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["DeskWriter"]),
            .styleWriter
        )
        XCTAssertEqual(
            VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["Color StyleWriter"]),
            .styleWriter
        )
        XCTAssertEqual(
            VintageHardwareIconCatalog.hardwareIconForPrinter(nbpTypes: ["GrayShare"]),
            .styleWriter
        )
        // PAP `product` overrides generic NBP type
        XCTAssertEqual(
            VintageHardwareIconCatalog.hardwareIconForPrinter(
                nbpTypes: ["LaserWriter"],
                papProduct: "(Color StyleWriter 2400)"
            ),
            .styleWriter
        )
        XCTAssertEqual(
            VintageHardwareIconCatalog.hardwareIconForPrinter(
                nbpTypes: ["LaserWriter"],
                papProduct: "(LaserWriter 16/600 PS)"
            ),
            .laserWriter
        )
    }

    // MARK: - Per-Host Manual Override Persistence & Reset

    func testOverrideStorePersistencePriorityAndAutomaticReset() {
        let suiteName = "AfterTalkTests.HardwareIconOverrides.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Unable to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = VintageHardwareIconOverrideStore(defaults: defaults)
        XCTAssertTrue(store.loadAll().isEmpty)

        // MAC address takes priority as primary storage key
        let macHost = VintageHardwareHostIdentity(
            macAddress: "00:05:02:AA:BB:CC",
            appleTalkAddress: "100.42",
            hostname: "Studio Mac"
        )
        XCTAssertEqual(macHost.primaryKey, "mac:000502aabbcc")

        store.setOverride(.macIMacG3, for: macHost)
        XCTAssertEqual(store.override(for: macHost), .macIMacG3)

        // Survives re-instantiation & AppleTalk node change when MAC matches
        let reloaded = VintageHardwareIconOverrideStore(defaults: defaults)
        let movedNode = VintageHardwareHostIdentity(
            macAddress: "00-05-02-aa-bb-cc",
            appleTalkAddress: "100.99",
            hostname: "Renamed Mac"
        )
        XCTAssertEqual(reloaded.override(for: movedNode), .macIMacG3)

        // Resetting to nil ("Automatic") clears the override cleanly
        reloaded.setOverride(nil, for: movedNode)
        XCTAssertNil(reloaded.override(for: macHost))
        XCTAssertTrue(reloaded.loadAll().isEmpty)

        // AppleTalk-only host & hostname fallback
        let atHost = VintageHardwareHostIdentity(appleTalkAddress: "200.88.254", hostname: "Retro Box")
        XCTAssertEqual(atHost.primaryKey, "at:200.88")
        reloaded.setOverride(.appleIIgs, for: atHost)
        XCTAssertEqual(reloaded.override(for: VintageHardwareHostIdentity(appleTalkAddress: "200.88")), .appleIIgs)
    }

    // MARK: - End-to-End NetworkMapSnapshot Integration

    func testNetworkMapSnapshotResolvesHardwareIconsAndAppliesOverrides() {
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
        XCTAssertEqual(mac9?.icon, .macPizzaBox)
        XCTAssertEqual(mac9?.isManualIconOverride, true)

        let mac7 = snap.nodes.first { $0.title == "Mac7" }
        XCTAssertEqual(mac7?.icon, .macSystem7)
        XCTAssertEqual(mac7?.isManualIconOverride, false)

        let sw = snap.nodes.first { $0.title == "Color StyleWriter 2400" }
        XCTAssertEqual(sw?.icon, .styleWriter)
        XCTAssertTrue(sw?.isDedicatedPrinter ?? false)

        let mini = snap.nodes.first { $0.title == "Studio Server" }
        XCTAssertEqual(mini?.icon, .macMiniG4)
        XCTAssertEqual(mini?.bonjourDeviceModel, "PowerMac10,1")

        let q840 = snap.nodes.first { $0.title == "Lab Workstation" }
        XCTAssertEqual(q840?.icon, .macBeigeTower)
        XCTAssertEqual(q840?.gestaltMachineID, 78)
    }

    func testVintageHardwareIconParseAliasesAndAllCasesHaveResourceNames() {
        XCTAssertEqual(VintageHardwareIcon.parse("macMiniG4"), .macMiniG4)
        XCTAssertEqual(VintageHardwareIcon.parse("Pizza Box"), .macPizzaBox)
        XCTAssertEqual(VintageHardwareIcon.parse("apple2gs"), .appleIIgs)
        XCTAssertEqual(VintageHardwareIcon.parse("deskwriter"), .styleWriter)
        XCTAssertNil(VintageHardwareIcon.parse("not-a-real-icon"))

        for icon in VintageHardwareIcon.allCases {
            XCTAssertFalse(icon.resourceName32.isEmpty)
            XCTAssertFalse(icon.displayName.isEmpty)
            XCTAssertFalse(icon.exampleModels.isEmpty)
            XCTAssertEqual(icon.networkMapIconKind.vintageHardwareIcon, icon)
        }
    }
}
