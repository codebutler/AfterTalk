// ServiceTogglingTests.swift
// AfterTalkGUITests

import AFPServer
import AFPSession
import AirPrintBridge
import AppleTalkCore
import ARAPServer
import AppleTalkRouter
import Foundation
import PAPProtocol
import RetroProxy
import Shared
import Testing
@testable import AfterTalkGUI

/// One service of the app, on a port of its own on this computer.
@MainActor
private struct ToggledService {
    let start: () -> Void
    let stop: () -> Void
    let isStarting: () -> Bool
    let isRunning: () -> Bool
    let status: () -> String
    let error: () -> String
    var server: () -> AnyObject? = { nil }
}

@MainActor
@Suite("Turning services off and on", .serialized)
struct ServiceTogglingTests {
    enum Kind: String, CaseIterable {
        case time, printers, httpProxy, tlsBridge, appleShare, dialIn, netBoot, router
        #if os(Linux)
        // These need AppleTalk. macOS asks the user before a test may use multicast.
        case macIP, airPrint, chat
        #endif

        var pauses: [Int] {
            #if os(Linux)
            // Finding a free AppleTalk address takes two seconds each time.
            if self == .airPrint || self == .chat { return [0, 5] }
            #endif
            return Array(0..<6)
        }
    }

    @Test("A stopped service says that it is off", arguments: Kind.allCases)
    func stoppedStatus(kind: Kind) async throws {
        try await withService(kind) { service in
            let off = service.status()
            service.start()
            #expect(service.error() == "")
            try await wait { service.isRunning() }
            #expect(service.status() != off)
            service.stop()
            #expect(!service.isRunning() && !service.isStarting())
            try await wait("the status says \(service.status())") { service.status() == off }
        }
    }

    @Test("Whatever the moment, the last click decides", arguments: Kind.allCases)
    func quickToggles(kind: Kind) async throws {
        try await withService(kind) { service in
            let off = service.status()
            // The pause between two clicks moves through the time that starting takes.
            for step in kind.pauses {
                for _ in 0..<3 {
                    service.start()
                    try await Task.sleep(for: .microseconds(step * 800))
                    service.stop()
                }
                service.start()
                try await wait("\(service.error()) \(service.status())") { !service.isStarting() }
                #expect(service.isRunning() && service.error() == "", "pause \(step): \(service.error())")
                try await Task.sleep(for: .milliseconds(20))
                #expect(service.isRunning(), "pause \(step): stopped by an earlier click")
                service.stop()
            }
            try await wait("the status says \(service.status())") { service.status() == off }
            #expect(!service.isRunning() && !service.isStarting())
        }
    }

    @Test("A stopped AppleShare or dial-in server is released", arguments: [Kind.appleShare, .dialIn])
    func releasesServer(kind: Kind) async throws {
        try await withService(kind) { service in
            service.start()
            try await wait { service.isRunning() }
            weak var server: AnyObject?
            server = service.server()
            #expect(server != nil)
            service.stop()
            try await wait("the server is still in memory") { server == nil }
        }
    }

    @Test("A printer keeps its name when others are turned on")
    func printerNames() {
        let printing = PrintSharingService()
        var computer = "Studio"
        printing.computerName = { computer }
        func names(_ laserWriter: Bool, _ styleWriter: Bool) -> [String] {
            printing.enabledPrinters = Set((laserWriter ? [.laserWriter] : []) + (styleWriter ? [.styleWriter] : []))
            return printing.serverConfiguration(lprPort: 515).buildPAPConfigurations().map(\.printerName)
        }
        #expect(names(true, false) == ["Studio LaserWriter"])
        #expect(names(false, true) == ["Studio Color StyleWriter"])
        #expect(names(true, true) == ["Studio LaserWriter", "Studio Color StyleWriter"])

        // The types have different lengths, so a long name is cut in different places.
        computer = "The computer in the back room"
        #expect(names(true, false) + names(false, true) == names(true, true))
    }

    @Test("A printer that is turned on or off in the list counts at once while printing is on")
    func togglingPrinters() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("printers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try await keepingSettings {
            let networks = AppleTalkNetworks(find: { [] }, make: { _ in throw CancellationError() })
            let printing = PrintSharingService()
            printing.enabledPrinters = [.laserWriter]
            printing.enableLPR = false
            printing.outputDirectory = folder.path
            defer { printing.stop() }
            @MainActor func toggle(_ printer: ClassicPrinterType, _ enabled: Bool) {
                printing.togglePrinter(printer, enabled: enabled)
                printing.applyPrinterChange(on: networks, turnedOn: enabled)
            }

            toggle(.deskWriter, true)
            #expect(!printing.isStarting && !printing.isRunning, "a click in the list turned printing on")

            printing.start(on: networks)
            try await wait { printing.isRunning }
            #expect(printing.activePrinterSummary == "LaserWriter, DeskWriter")
            toggle(.laserWriter, false)
            toggle(.imageWriterII, true)
            #expect(printing.isRunning, "the other printers stopped too")
            try await wait("\(printing.errorMessage)") { printing.activePrinterSummary == "ImageWriter II, DeskWriter" }
            #expect(printing.autoStart)

            toggle(.imageWriterII, false)
            toggle(.deskWriter, false)
            #expect(!printing.isStarting && !printing.isRunning && !printing.autoStart)
            #expect(printing.errorMessage.isEmpty)
        }
    }

    @Test("An AppleTalk printer can be added, changed and removed in the list of printers")
    func editingAirPrintPrinters() async throws {
        try await keepingSettings {
            let printing = PrintSharingService()
            printing.airPrintPrinters = []
            printing.computerName = { "Studio" }
            func found(_ name: String) -> AfterTalkGUI.DiscoveredServer {
                AfterTalkGUI.DiscoveredServer(
                    object: name, type: "LaserWriter", zone: "Upstairs", network: 1, node: 9, socket: 130, interface: "eth0"
                )
            }
            printing.mergeDiscoveredPrinters([found("Office")])

            printing.selectedAirPrintPrinterIndex = 0
            printing.editSelectedAirPrintPrinter()
            printing.airPrintDraft.name = "Downstairs"
            printing.airPrintDraft.color = true
            #expect(!printing.saveAirPrintDraft(), "it isn't shared")
            let changed = try #require(printing.airPrintPrinters.first)
            #expect(changed.displayName == "Downstairs" && changed.colorSupported && changed.address == "1.9.130")

            printing.addAirPrintPrinter()
            #expect(!printing.saveAirPrintDraft(), "an empty one was added")
            printing.airPrintDraft.target = "2.7.128"
            #expect(printing.saveAirPrintDraft())
            #expect(printing.airPrintPrinters.map(\.address) == ["1.9.130", "2.7.128"])
            #expect(printing.airPrintPrinters[1].colorSupported == ClassicPrinterType.laserWriter.offersColor)
            #expect(printing.selectedAirPrintPrinterIndex == 1)
            printing.removeSelectedAirPrintPrinter()
            #expect(printing.airPrintPrinters.map(\.displayName) == ["Downstairs"])
            #expect(printing.airPrintPrinters[0].zone == "Upstairs")

            // Another printer can be in another zone.
            printing.selectedAirPrintPrinterIndex = 0
            printing.editSelectedAirPrintPrinter()
            printing.airPrintDraft.target = "Proof:StyleWriterII"
            printing.airPrintDraft.type = .styleWriter
            printing.airPrintDraft.color = AirPrintBridgedPrinterConfig.defaultColorSupport(for: .styleWriter)
            _ = printing.saveAirPrintDraft()
            #expect(printing.airPrintPrinters[0].zone == printing.airPrintZone && printing.airPrintPrinters[0].address.isEmpty)
            #expect(!printing.airPrintPrinters[0].colorSupported, "a StyleWriter II prints in black only")
        }
    }

    @Test("Refreshing keeps printers with the same name on two networks apart, also while one is off")
    func printersWithTheSameName() async throws {
        try await keepingSettings {
            func found(on interface: String, node: UInt8) -> AfterTalkGUI.DiscoveredServer {
                AfterTalkGUI.DiscoveredServer(
                    object: "Office", type: "LaserWriter", zone: "*", network: 1, node: node, socket: 130, interface: interface
                )
            }
            @MainActor func shown(_ printing: PrintSharingService) -> [String] {
                printing.airPrintPrinters.map { "\($0.interface) \($0.address) \($0.enabled)" }
            }
            let printing = PrintSharingService()
            printing.airPrintPrinters = []
            printing.mergeDiscoveredPrinters([found(on: "eth0", node: 10), found(on: "eth1", node: 20)])
            printing.toggleAirPrintPrinter(at: 0, enabled: true)
            printing.mergeDiscoveredPrinters([found(on: "eth1", node: 21)])
            #expect(shown(printing) == ["eth0 1.10.130 true", "eth1 1.21.130 false"])

            // A printer that answers only on another network than before has moved.
            printing.airPrintPrinters.removeLast()
            printing.mergeDiscoveredPrinters([found(on: "eth2", node: 30)])
            #expect(shown(printing) == ["eth2 1.30.130 true"])
        }
    }

    // MARK: - The services

    private func withService(_ kind: Kind, _ body: (ToggledService) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("toggle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await keepingSettings {
            let service = try make(kind, folder: folder)
            do {
                try await body(service)
            } catch {
                service.stop()
                throw error
            }
        }
    }

    private func make(_ kind: Kind, folder: URL) throws -> ToggledService {
        switch kind {
        case .time:
            let time = TimeServerService()
            time.enableTimeLord = false
            let networks = try AppleTalkNetworks.only(.appleTalk(LToUDPLink()))
            time.enableSNTP = true
            time.sntpHost = "127.0.0.1"
            time.sntpPortText = "\(try FreePort.udp())"
            return ToggledService(
                start: { time.start(on: networks) }, stop: { time.stop() },
                isStarting: { time.isStarting }, isRunning: { time.isRunning },
                status: { time.statusMessage }, error: { time.errorMessage + time.sntpWarning }
            )
        case .printers:
            let printing = PrintSharingService()
            printing.enabledPrinters = []
            printing.enableLPR = true
            printing.lprBindHost = "127.0.0.1"
            printing.lprPort = "\(try FreePort.tcp())"
            printing.outputDirectory = folder.path
            return ToggledService(
                start: { printing.start(on: AppleTalkNetworks(find: { [] }, make: { _ in throw CancellationError() })) }, stop: { printing.stop() },
                isStarting: { printing.isStarting }, isRunning: { printing.isRunning },
                status: { printing.statusMessage }, error: { printing.errorMessage }
            )
        case .httpProxy:
            let proxy = RetroProxyService()
            proxy.httpBindHost = "127.0.0.1"
            proxy.httpPort = "\(try FreePort.tcp())"
            return ToggledService(
                start: { proxy.startHTTPProxy() }, stop: { proxy.stopHTTPProxy() },
                isStarting: { proxy.isHTTPStarting }, isRunning: { proxy.isHTTPRunning },
                status: { proxy.httpStatusMessage }, error: { proxy.httpErrorMessage }
            )
        case .tlsBridge:
            let proxy = RetroProxyService()
            proxy.tlsRules = [TLSBridgeForwardRule(
                name: "Test", localPort: try FreePort.tcp(), remoteHost: "127.0.0.1", remotePort: 9, startTLS: .none
            )]
            return ToggledService(
                start: { proxy.startTLSBridge() }, stop: { proxy.stopTLSBridge() },
                isStarting: { proxy.isTLSStarting }, isRunning: { proxy.isTLSRunning },
                status: { proxy.tlsStatusMessage }, error: { proxy.tlsErrorMessage }
            )
        case .appleShare:
            let sharing = FileSharingService()
            sharing.volumes = [SharedVolumeConfig(name: "Files", path: folder.path)]
            sharing.enableTCP = true
            sharing.tcpHost = "127.0.0.1"
            sharing.tcpPort = "\(try FreePort.tcp())"
            sharing.enableBonjour = false
            sharing.enableSLP = false
            sharing.allowGuest = true
            let networks = try AppleTalkNetworks.only(.appleTalk(LToUDPLink(port: try FreePort.udp())))
            return ToggledService(
                start: { sharing.start(on: networks) },
                stop: { sharing.stop() },
                isStarting: { sharing.isStarting }, isRunning: { sharing.isRunning },
                status: { sharing.statusMessage }, error: { sharing.errorMessage },
                server: { sharing.serverCore }
            )
        case .dialIn:
            let dialIn = ARAPSharingService()
            dialIn.setProtocolMode(.arap)
            dialIn.enableSerial = false
            dialIn.enableTCP = true
            dialIn.tcpBindHost = "127.0.0.1"
            dialIn.tcpPortText = "\(try FreePort.tcp())"
            dialIn.allowGuest = true
            return ToggledService(
                start: { dialIn.start() }, stop: { dialIn.stop() },
                isStarting: { dialIn.isStarting }, isRunning: { dialIn.isRunning },
                status: { dialIn.statusMessage }, error: { dialIn.errorMessage },
                server: { dialIn.platformRuntime }
            )
        case .netBoot:
            let netBoot = NetBootSharingService()
            netBoot.imagesDirectory = folder.path
            netBoot.serverIPText = "127.0.0.1"
            netBoot.bindHost = "127.0.0.1"
            netBoot.tftpPortText = "\(try FreePort.udp())"
            netBoot.bsdpPortText = "\(try FreePort.udp())"
            netBoot.afpPortText = "\(try FreePort.tcp())"
            netBoot.startAFPServer = true
            netBoot.enableNetBoot1 = false
            netBoot.enableApple2 = false
            return ToggledService(
                start: { netBoot.start(on: .all()) }, stop: { netBoot.stop() },
                isStarting: { netBoot.isStarting }, isRunning: { netBoot.isRunning },
                status: { netBoot.statusMessage }, error: { netBoot.errorMessage }
            )
        case .router:
            let router = AppleTalkRouterService()
            router.ports = [RouterPortDraft(
                kind: .udpEthernet, interface: "udp://127.0.0.1:\(try FreePort.udp())",
                seedMode: .seed, rangeStart: "100", rangeEnd: "105", zones: "Test"
            )]
            return ToggledService(
                start: { router.start() }, stop: { router.stop() },
                isStarting: { router.isStarting }, isRunning: { router.isRunning },
                // The router has no status line of its own.
                status: { router.isRunning ? "on" : "off" }, error: { router.errorMessage }
            )
        #if os(Linux)
        case .macIP:
            let macIP = MacIPGatewayService()
            let networks = try AppleTalkNetworks.only(.appleTalk(LToUDPLink(port: try FreePort.udp())))
            return ToggledService(
                start: { macIP.start(on: networks) }, stop: { macIP.stop() },
                isStarting: { macIP.isStarting }, isRunning: { macIP.isRunning },
                status: { macIP.statusMessage }, error: { macIP.errorMessage }
            )
        case .chat:
            let chat = ChatRoomService()
            let networks = try AppleTalkNetworks.only(.appleTalk(LToUDPLink(port: try FreePort.udp())))
            return ToggledService(
                start: { chat.start(on: networks) }, stop: { chat.stop() },
                isStarting: { chat.isStarting }, isRunning: { chat.isRunning },
                status: { chat.statusLine }, error: { chat.errorMessage }
            )
        case .airPrint:
            let printing = PrintSharingService()
            let networks = try AppleTalkNetworks.only(.appleTalk(LToUDPLink(port: try FreePort.udp())))
            printing.airPrintBindHost = "127.0.0.1"
            printing.airPrintPort = "\(try FreePort.tcp())"
            printing.airPrintEnableBonjour = false
            printing.airPrintPrinters = [AirPrintBridgedPrinterConfig(
                displayName: "Test", appleTalkTarget: "Test:LaserWriter@*", printerType: .laserWriter,
                zone: "*", enabled: true
            )]
            return ToggledService(
                start: { printing.startAirPrintBridge(on: networks) },
                stop: { printing.stopAirPrintBridge() },
                isStarting: { printing.isAirPrintStarting }, isRunning: { printing.isAirPrintRunning },
                status: { printing.airPrintStatusMessage }, error: { printing.airPrintErrorMessage }
            )
        #endif
        }
    }

    private func wait(_ problem: @autoclosure () -> String = "", until condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(120)
        while try !condition() {
            try #require(ContinuousClock.now < deadline, "Nothing happened for 2 minutes. \(problem())")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("Clear in the time server's activity keeps old lines away, and new ones show")
    func clearedTimeActivity() {
        let time = TimeServerService()
        func row(_ id: String, _ when: Date) -> UnifiedTimeSyncRow {
            UnifiedTimeSyncRow(id: id, protocolLabel: "SNTP", clientLabel: id, detailLabel: "", timestamp: when)
        }
        let old = row("old", Date(timeIntervalSinceNow: -5)), new = row("new", Date(timeIntervalSinceNow: 5))
        time.showActivity(timeLord: nil, sntpRequests: 1, sntpSyncs: [old])
        #expect(time.recentSyncs.map(\.id) == ["old"])
        time.clearActivityLog()
        time.showActivity(timeLord: nil, sntpRequests: 2, sntpSyncs: [new, old])
        #expect(time.recentSyncs.map(\.id) == ["new"])
    }
}

/// Ports of 127.0.0.1 that nothing uses.
enum FreePort {
    static func tcp() throws -> UInt16 { try unused(stream: true) }
    static func udp() throws -> UInt16 { try unused(stream: false) }

    private static func unused(stream: Bool) throws -> UInt16 {
        let (descriptor, port) = try bind(stream: stream)
        close(descriptor)
        return port
    }

    private static func bind(stream: Bool) throws -> (Int32, UInt16) {
        #if canImport(Glibc)
        let kind = Int32((stream ? SOCK_STREAM : SOCK_DGRAM).rawValue)
        #else
        let kind = stream ? SOCK_STREAM : SOCK_DGRAM
        #endif
        let descriptor = socket(AF_INET, kind, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                #if canImport(Glibc)
                Glibc.bind(descriptor, generic, size) | getsockname(descriptor, generic, &size)
                #else
                Darwin.bind(descriptor, generic, size) | getsockname(descriptor, generic, &size)
                #endif
            }
        }
        try #require(result == 0)
        return (descriptor, UInt16(bigEndian: address.sin_port))
    }
}
