// RemoteHostInspectorTests.swift
// AfterTalkClientTests
//
// Unit tests for the unified Remote Computer Get Info probing & decoding layer:
// - IEEE OUI vendor lookup (Apple, classic Mac NICs, QEMU, locally administered)
// - PAP printer status decoding (LaserWriter, DeskWriter, ImageWriter 2-byte bitmask, GrayShare skip)
// - ANA 0x01 status + 0x23 display + 0x16 inventory merge
// - Classic Mac OS Finder Apple Event descriptor parsing (`vers`, `sdsk`, `cdis`, `prcs`)
// - AFP FPGetSrvrInfo custom 32x32 ICN# icon preservation & decoding
// - Progressive RemoteHostInfo aggregation, precedence, Codable round-trip & Copy Info formatter

import Testing
import TestSupport
import Foundation
@testable import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import AppleNetworkAssistant
import TimbuktuProtocol
import PAPProtocol
import PPCToolbox
import ClassicMacFormats

@Suite("Remote Host Inspector & Probing")
struct RemoteHostInspectorTests {

    // MARK: - IEEE OUI Vendor Lookup

    @Test("OUI vendor lookup recognizes Apple, classic Mac NICs, printers, and QEMU")
    func testOUIVendorLookupKnownVendors() {
        #expect(OUIVendorLookup.vendor(forMAC: "08:00:07:12:34:56") == "Apple")
        #expect(OUIVendorLookup.vendor(forMAC: "00:05:02:ab:cd:ef") == "Apple")
        #expect(OUIVendorLookup.vendor(forMAC: "00-30-65-11-22-33") == "Apple")
        #expect(OUIVendorLookup.vendor(forMAC: "00:00:94:11:22:33") == "Asante")
        #expect(OUIVendorLookup.vendor(forMAC: "00:00:C5:44:55:66") == "Farallon")
        #expect(OUIVendorLookup.vendor(forMAC: "00:80:19:77:88:99") == "Dayna")
        #expect(OUIVendorLookup.vendor(forMAC: "08:00:09:AA:BB:CC") == "Hewlett-Packard")
        #expect(OUIVendorLookup.vendor(forMAC: "52:54:00:12:34:56") == "QEMU / KVM")
        #expect(OUIVendorLookup.vendor(forMAC: "02:AF:7A:00:00:01") == "Locally Administered")
        #expect(OUIVendorLookup.vendor(forMAC: "00:00:00:00:00:00") == nil)
        #expect(OUIVendorLookup.vendor(forMAC: "FF:FF:FF:FF:FF:FF") == nil)
        #expect(OUIVendorLookup.vendor(forMAC: "not-a-mac") == nil)

        #expect(OUIVendorLookup.formattedMACWithVendor("08-00-07-aa-bb-cc") == "08:00:07:AA:BB:CC (Apple)")
    }

    // MARK: - PAP Status & ImageWriter 2-Byte Bitmask Decoder

    @Test("PAP status decoder handles PostScript, DeskWriter, ImageWriter binary bitmasks, and GrayShare skip")
    func testPAPStatusDecoding() {
        // PostScript LaserWriter
        let lwIdle = RemoteHostPAPInfo.decode(
            reply: PAPStatusReply(status: "status: idle", rawStatus: Data("status: idle".utf8)),
            nbpType: "LaserWriter"
        )
        #expect(lwIdle.isLaserWriter)
        #expect(lwIdle.isBusy == false)
        #expect(lwIdle.hasFault == false)
        #expect(lwIdle.statusText == "status: idle")

        // DeskWriter CR-terminated ASCII
        let dwBusy = RemoteHostPAPInfo.decode(
            reply: PAPStatusReply(status: "status:busy\r", rawStatus: Data("status:busy\r".utf8)),
            nbpType: "DeskWriter"
        )
        #expect(!dwBusy.isLaserWriter)
        #expect(dwBusy.isBusy == true)
        #expect(dwBusy.statusText == "status:busy")

        // ImageWriter II / LQ 2-byte binary bitmask (PDEF 5 FUN_0000137a)
        let iwIdleColor = RemoteHostPAPInfo.decode(
            reply: PAPStatusReply(status: "", rawStatus: ImageWriterStatusBitmask.idleColor),
            nbpType: "ImageWriter"
        )
        #expect(iwIdleColor.isBusy == false)
        #expect(iwIdleColor.hasFault == false)
        #expect(iwIdleColor.statusText == "Idle (Color Ribbon)")

        let iwBusyMono = RemoteHostPAPInfo.decode(
            reply: PAPStatusReply(status: "", rawStatus: ImageWriterStatusBitmask.busyMonochrome),
            nbpType: "LQ"
        )
        #expect(iwBusyMono.isBusy == true)
        #expect(iwBusyMono.statusText == "Busy (Black Ribbon)")

        let iwFaultBytes = ImageWriterStatusBitmask.encode(
            colorRibbon: true,
            sheetFeeder: true,
            outOfPaper: true,
            coverOpen: true,
            offline: false,
            paperJam: false,
            busy: false
        )
        let iwFault = RemoteHostPAPInfo.decodeImageWriterBitmask(raw: iwFaultBytes)
        #expect(iwFault.hasFault == true)
        #expect(iwFault.faultDetails.contains("Out of Paper"))
        #expect(iwFault.faultDetails.contains("Cover Open"))
        #expect(iwFault.statusText.contains("Sheet Feeder"))

        // GrayShare ADSP printers must NOT be probed with PAP SendStatus
        #expect(RemoteHostInspectorService.isPAPStatusSupported(nbpType: "LaserWriter") == true)
        #expect(RemoteHostInspectorService.isPAPStatusSupported(nbpType: "ImageWriter") == true)
        #expect(RemoteHostInspectorService.isPAPStatusSupported(nbpType: "DeskWriter") == true)
        #expect(RemoteHostInspectorService.isPAPStatusSupported(nbpType: "StyleWriter1200") == false)
        #expect(RemoteHostInspectorService.isPAPStatusSupported(nbpType: "ColorStyleWriter2400") == false)
    }

    // MARK: - ANA 0x01 Beacon + 0x23 Display + 0x16 Inventory Merge

    @Test("ANA passive 0x01 + 0x23 merges cleanly with authenticated 0x16 inventory")
    func testANAStatusAndInventoryMerge() {
        let status = ANAWorkstationStatus(
            structVersion: 0x002E,
            activity: .applicationActive,
            frontmostApplication: "SimpleText",
            frontmostCreator: 0x74747874, // 'ttxt'
            currentUser: "Alex",
            computerName: "Quadra 800",
            zoneName: "Studio",
            idleTicks: 60 * 145, // 2m 25s
            clientVersion: 0x0400_8003,
            macAddress: [0x08, 0x00, 0x07, 0x12, 0x34, 0x56],
            osVersionBCD: 0x0922 // Mac OS 9.2.2
        )
        let screen = ANAScreenShareControl(
            sessionID: 0,
            subcommandRaw: 0,
            bounds: ANAQuickDrawRect(top: 0, left: 0, bottom: 768, right: 1024),
            colorDepth: 16,
            isColor: true
        )

        let passive = RemoteHostANAStatusInfo(status: status, screenInfo: screen)
        #expect(passive.computerName == "Quadra 800")
        #expect(passive.osVersion == "Mac OS 9.2.2")
        #expect(passive.currentUser == "Alex")
        #expect(passive.frontmostApp == "SimpleText")
        #expect(passive.frontmostCreator == "ttxt")
        #expect(passive.idleSeconds == 145)
        #expect(passive.macAddress == "08:00:07:12:34:56")
        #expect(passive.displaySummary == "1024 × 768 (16-bit Color)")
        #expect(!passive.isDeepInventory)

        let deepReport = ANAInventoryReport(
            computerName: "Quadra 800",
            machineModel: "Macintosh Quadra 800",
            cpuDescription: "Motorola 68040 @ 33 MHz",
            ramMegabytes: 64,
            osVersion: "Mac OS 9.2.2",
            networkAssistantVersion: "ANA 4.0.3",
            appleTalkAddress: "100.42",
            ipAddress: "",
            macAddress: "08:00:07:12:34:56",
            screenWidth: 1024,
            screenHeight: 768,
            colorDepthBits: 16,
            frontmostApplication: "SimpleText",
            mountedVolumes: ["Macintosh HD", "Apps"],
            isScreenLocked: false,
            curtainMessage: "",
            currentUser: "Alex"
        )
        let merged = RemoteHostANAStatusInfo(inventory: deepReport, merging: passive)
        #expect(merged.isDeepInventory)
        #expect(merged.machineModel == "Macintosh Quadra 800")
        #expect(merged.cpuDescription == "Motorola 68040 @ 33 MHz")
        #expect(merged.ramMegabytes == 64)
        #expect(merged.idleSeconds == 145) // Preserved from passive 0x01 beacon
        #expect(merged.mountedVolumes == ["Macintosh HD", "Apps"])
    }

    // MARK: - Finder Apple Event System Info Parser

    @Test("FinderSystemInfoParser decodes Classic Mac Finder AE replies for OS, disks, and processes")
    func testFinderSystemInfoParser() {
        let info = FinderSystemInfoParser.build(
            versionDesc: .text("9.2.2"),
            startupDiskDesc: .text("Macintosh HD"),
            diskNamesDesc: .list([.text("Macintosh HD"), .text("Backup")]),
            diskCapacitiesDesc: .list([.uint64(4_294_967_296), .float64(2_147_483_648)]),
            diskFreeSpacesDesc: .list([.uint64(1_610_612_736), .int32(536_870_912)]),
            diskLocalFlagsDesc: .list([.boolean(true), .boolean(true)]),
            diskEjectableFlagsDesc: .list([.boolean(false), .boolean(true)]),
            processNamesDesc: .list([.text("Finder"), .text("SimpleText"), .text("HyperCard")])
        )

        #expect(info.finderVersion == "Mac OS 9.2.2")
        #expect(info.startupDisk == "Macintosh HD")
        #expect(info.mountedVolumes.count == 2)
        #expect(info.mountedVolumes[0].name == "Macintosh HD")
        #expect(info.mountedVolumes[0].isStartupDisk == true)
        #expect(info.mountedVolumes[0].displaySummary == "Macintosh HD (4.0 GB, 1.5 GB free)")
        #expect(info.mountedVolumes[1].isEjectable == true)
        #expect(info.runningProcesses == ["Finder", "SimpleText", "HyperCard"])

        // System 7 formatting check
        let sys7 = FinderSystemInfoParser.build(
            versionDesc: .text("7.5.5"),
            startupDiskDesc: .text("System 7"),
            diskNamesDesc: .text("System 7"),
            processNamesDesc: .text("Finder")
        )
        #expect(sys7.finderVersion == "System 7.5.5")
        #expect(sys7.mountedVolumes.count == 1)
        #expect(sys7.runningProcesses == ["Finder"])
    }

    // MARK: - AFP Custom 32x32 Icon & Progressive Aggregation + Copy Info Formatter

    @Test("Progressive RemoteHostInfo aggregates AFP, AARP/OUI, AEP, ANA, Timbuktu, PPC, and Finder cleanly")
    func testProgressiveAggregationAndCopyInfo() throws {
        // Synthesize a valid 256-byte 32x32 1-bit ICN# custom server icon
        let customIcon = Data(repeating: 0xAA, count: 128) + Data(repeating: 0xFF, count: 128)
        let parsedIcon = MacIconParser.parseIcon(data: customIcon, type: MacIconParser.largeIcon1Bit)
        #expect(parsedIcon?.width == 32)
        #expect(parsedIcon?.height == 32)

        let afp = AFPServerProbeResult(
            serverName: "Quadra 800",
            machineType: "Macintosh",
            afpVersions: ["AFPVersion 2.1", "AFP2.2"],
            supportedUAMs: ["No User Authent", "Randnum exchange", "DHCAST128"],
            flags: 0x003F,
            supportsCopyFile: true,
            supportsChangePassword: true,
            supportsServerMessages: true,
            supportsTCP: true,
            supportsReconnect: true,
            supportsUTF8ServerName: false,
            tcpAddresses: ["192.168.1.42:548"],
            volumeIconAndMask: customIcon
        )
        let tb = RemoteHostTimbuktuInfo(
            hostName: "Quadra 800",
            machineInfo: "Quadra 800 Studio",
            platform: "Macintosh",
            protocolVersion: 0x0023,
            authMethod: "challenge",
            guestAllowed: false,
            authRequired: true,
            registeredUserAllowed: true,
            advertisedServices: ["Observe", "Control", "Exchange"]
        )
        let ppcPorts = [
            RemoteHostPPCPort(name: "Finder", creator: "MACS", portType: "ep01", authRequired: true),
            RemoteHostPPCPort(name: "SimpleText", creator: "ttxt", portType: "ep01", authRequired: false),
        ]
        let ping = RemoteHostPingInfo(transmitted: 3, received: 3, lossPercent: 0.0, minMs: 1.1, avgMs: 1.4, maxMs: 1.8)
        let finder = RemoteHostFinderSystemInfo(
            finderVersion: "System 7.5.5",
            startupDisk: "Macintosh HD",
            mountedVolumes: [RemoteHostVolumeInfo(name: "Macintosh HD", capacityBytes: 1_073_741_824, freeBytes: 536_870_912, isStartupDisk: true)],
            runningProcesses: ["Finder", "SimpleText"]
        )

        let info = RemoteHostInfo(
            id: "dev:100.42",
            title: "Quadra 800",
            zone: "Studio",
            fabricLabel: "EtherTalk",
            interfaceName: "en0",
            appleTalkNetwork: 100,
            appleTalkNode: 42,
            macAddress: "08:00:07:12:34:56",
            macIPAddress: "10.42.0.9",
            ping: ping,
            nbpEntities: [
                RemoteHostNBPEntity(object: "Quadra 800", type: "AFPServer", zone: "Studio", network: 100, node: 42, socket: 250),
                RemoteHostNBPEntity(object: "Quadra 800", type: "PPCToolBox", zone: "Studio", network: 100, node: 42, socket: 70),
            ],
            afp: afp,
            timbuktu: tb,
            ppcPorts: ppcPorts,
            finder: finder,
            stage: .complete
        )

        #expect(info.bestMACVendor == "Apple")
        #expect(info.formattedMACWithVendor == "08:00:07:12:34:56 (Apple)")
        #expect(info.bestOSVersion == "System 7.5.5")
        #expect(info.bestMachineType == "Macintosh")
        #expect(info.meaningfulHeaderSubtitle == "Macintosh, System 7.5.5")
        #expect(info.bestIPAddresses == ["192.168.1.42:548", "10.42.0.9"])
        #expect(info.bestRunningApps == ["Finder", "SimpleText"])
        #expect(info.bestMountedVolumes.count == 1)

        // Codable round-trip
        let data = try JSONEncoder().encode(info)
        let roundTripped = try JSONDecoder().decode(RemoteHostInfo.self, from: data)
        #expect(roundTripped == info)

        // Copy Info formatter output
        let text = info.formattedPlainTextSummary()
        #expect(text.contains("Quadra 800 — Macintosh, System 7.5.5"))
        #expect(text.contains("08:00:07:12:34:56 (Apple)"))
        #expect(text.contains("1.4 ms avg"))
        #expect(text.contains("AFPVersion 2.1, AFP2.2"))
        #expect(text.contains("Timbuktu Pro:"))
        #expect(text.contains("Program Linking (PPC): 2 apps"))
        #expect(text.contains("Startup Disk: Macintosh HD"))
        #expect(text.contains("Macintosh HD (1.0 GB, 512.0 MB free)"))
    }

    @Test("RemoteHostInspectorService.probePassive completes cleanly with no transport and emits progress")
    func testProbePassiveCompletesGracefullyWithoutTransport() async {
        let target = RemoteHostProbeTarget(
            id: "test:offline",
            title: "Macintosh Plus",
            zone: "LocalTalk",
            fabricLabel: "LocalTalk (TashTalk)",
            seedMachineType: "Macintosh Plus",
            seedOSVersion: "System 6.0.8"
        )
        let stages = StageRecorder()
        let finalInfo = await RemoteHostInspectorService.probePassive(
            target: target,
            ioFactory: nil
        ) { progress in
            stages.record(progress.stage)
        }
        #expect(finalInfo.stage == .passiveComplete)
        #expect(finalInfo.bestMachineType == "Macintosh Plus")
        #expect(finalInfo.bestOSVersion == "System 6.0.8")
        #expect(stages.values.first == .probingPassive)
        #expect(stages.values.last == .passiveComplete)
    }

    /// A user name makes `ANAClient` refuse the weak classic sign-in, the only one a classic Mac
    /// has. That must not stop a probe with nothing but the public default password.
    @Test("Deep probe signs in to a classic Mac unless that would expose a real password", .timeLimit(.minutes(1)))
    func deepProbeOfClassicMac() async throws {
        for (password, reached) in [("", true), ("private", false)] {
            let agent = ANAMockClientAgent(configuration: .init(
                computerName: "Lab Mac",
                password: password.isEmpty ? ANAConstants.defaultClassicPassword : password,
                authProfile: .classicANA4
            ))
            let port = try await agent.startUDP(bindHost: "127.0.0.1", port: 0)
            let target = RemoteHostProbeTarget(
                id: "test:classic", title: "Lab Mac", zone: "*", fabricLabel: "UDP",
                tcpHost: "127.0.0.1", anaUDPPort: port
            )
            let info = await RemoteHostInspectorService.probeDeep(
                target: target,
                existing: target.initialInfo(),
                credentials: .init(username: "eve", password: password),
                timeout: .seconds(2)
            )
            await agent.stop()
            #expect((info.sourceStatus["ana_deep"] == .succeeded) == reached, "\(String(describing: info.lastError))")
        }
    }

    @Test("A Finder that answers nothing is a failure, one that answers a part is not")
    func finderAnswers() async throws {
        await #expect(throws: PPCError.self) {
            try await RemoteHostInspectorService.askFinder { _ in throw PPCError.protocolError("no") }
        }
        await #expect(throws: PPCError.self) { try await RemoteHostInspectorService.askFinder { _ in nil } }
        var questions = 0
        _ = try await RemoteHostInspectorService.askFinder { event in
            questions += 1
            if questions > 1 { throw PPCError.protocolError("no") }
            return .reply(to: event, directObject: .text("8.1"))
        }
        #expect(questions == 7)
    }
}

private final class StageRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RemoteHostProbeStage] = []
    func record(_ stage: RemoteHostProbeStage) {
        lock.lock()
        recorded.append(stage)
        lock.unlock()
    }
    var values: [RemoteHostProbeStage] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

@Suite("Disk sizes in a Finder reply")
struct FinderByteCountTests {
    @Test("A size that no number can hold is no size")
    func outOfRange() {
        for value in [1e300, 18_446_744_073_709_551_616, -1, .infinity, .nan] as [Double] {
            #expect(FinderSystemInfoParser.decodeByteCount(.float64(value)) == nil)
        }
        #expect(FinderSystemInfoParser.decodeByteCount(.float32(1e30)) == nil)
        #expect(FinderSystemInfoParser.decodeByteCount(.float64(1_234.9)) == 1_234)
    }
}
