// ServiceTogglingTests.swift
// AfterTalkGUITests

import AFPServer
import AirPrintBridge
import ARAPServer
import AppleTalkRouter
import Foundation
import PAPProtocol
import RetroProxy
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
    /// Keys of the settings that starting saves.
    let settingsKeys: [String]
    var server: () -> AnyObject? = { nil }
}

@MainActor
@Suite("Turning services off and on", .serialized)
struct ServiceTogglingTests {
    enum Kind: String, CaseIterable {
        case time, printers, httpProxy, tlsBridge, appleShare, dialIn, netBoot, router
        #if os(Linux)
        // These need AppleTalk. macOS asks the user before a test may use multicast.
        case macIP, airPrint
        #endif

        var pauses: [Int] {
            #if os(Linux)
            // Finding a free AppleTalk address takes two seconds each time.
            if self == .airPrint { return [0, 5] }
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

    @Test("Printers without a name are called AfterTalk")
    func blankPrinterName() {
        let printing = PrintSharingService()
        printing.printerName = " "
        #expect(printing.serverConfiguration(lprPort: 515, appleTalk: true).printerName == "AfterTalk")
    }

    // MARK: - The services

    private func withService(_ kind: Kind, _ body: (ToggledService) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("toggle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = try make(kind, folder: folder)
        try await keepingSettings(service.settingsKeys) {
            do {
                try await body(service)
            } catch {
                service.stop()
                throw error
            }
        }
    }

    private func keepingSettings(_ keys: [String], _ body: () async throws -> Void) async throws {
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) }
        }
        try await body()
    }

    private func make(_ kind: Kind, folder: URL) throws -> ToggledService {
        switch kind {
        case .time:
            let time = TimeServerService()
            time.enableTimeLord = false
            time.enableSNTP = true
            time.sntpHost = "127.0.0.1"
            time.sntpPortText = "\(try FreePort.udp())"
            return ToggledService(
                start: { time.start(availableInterfaces: []) }, stop: { time.stop() },
                isStarting: { time.isStarting }, isRunning: { time.isRunning },
                status: { time.statusMessage }, error: { time.errorMessage + time.sntpWarning },
                settingsKeys: [TimeServerService.settings.key]
            )
        case .printers:
            let printing = PrintSharingService()
            printing.enableLaserWriter = false
            printing.enableImageWriterII = false
            printing.enableImageWriterLQ = false
            printing.enableDeskWriter = false
            printing.enableStyleWriter = false
            printing.enableLPR = true
            printing.lprBindHost = "127.0.0.1"
            printing.lprPort = "\(try FreePort.tcp())"
            printing.outputDirectory = folder.path
            return ToggledService(
                start: { printing.start(availableInterfaces: []) }, stop: { printing.stop() },
                isStarting: { printing.isStarting }, isRunning: { printing.isRunning },
                status: { printing.statusMessage }, error: { printing.errorMessage },
                settingsKeys: [PrintSharingService.settings.key]
            )
        case .httpProxy:
            let proxy = RetroProxyService()
            proxy.httpBindHost = "127.0.0.1"
            proxy.httpPort = "\(try FreePort.tcp())"
            return ToggledService(
                start: { proxy.startHTTPProxy() }, stop: { proxy.stopHTTPProxy() },
                isStarting: { proxy.isHTTPStarting }, isRunning: { proxy.isHTTPRunning },
                status: { proxy.httpStatusMessage }, error: { proxy.httpErrorMessage },
                settingsKeys: [RetroProxyService.settings.key]
            )
        case .tlsBridge:
            let proxy = RetroProxyService()
            proxy.tlsRules = [TLSBridgeForwardRule(
                name: "Test", localPort: try FreePort.tcp(), remoteHost: "127.0.0.1", remotePort: 9, startTLS: .none
            )]
            return ToggledService(
                start: { proxy.startTLSBridge() }, stop: { proxy.stopTLSBridge() },
                isStarting: { proxy.isTLSStarting }, isRunning: { proxy.isTLSRunning },
                status: { proxy.tlsStatusMessage }, error: { proxy.tlsErrorMessage },
                settingsKeys: [RetroProxyService.settings.key]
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
            return ToggledService(
                start: { sharing.start(availableInterfaces: [], enableAppleTalk: false) },
                stop: { sharing.stop() },
                isStarting: { sharing.isStarting }, isRunning: { sharing.isRunning },
                status: { sharing.statusMessage }, error: { sharing.errorMessage },
                settingsKeys: [FileSharingService.settings.key],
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
                settingsKeys: [ARAPSharingService.settings.key],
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
                start: { netBoot.start() }, stop: { netBoot.stop() },
                isStarting: { netBoot.isStarting }, isRunning: { netBoot.isRunning },
                status: { netBoot.statusMessage }, error: { netBoot.errorMessage },
                settingsKeys: [NetBootSharingService.settings.key]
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
                status: { router.isRunning ? "on" : "off" }, error: { router.errorMessage },
                settingsKeys: ["AfterTalkGUI.RouterPorts.v1", "AfterTalkGUI.RouterAutoStart.v1"]
            )
        #if os(Linux)
        case .macIP:
            let macIP = MacIPGatewayService()
            let interface = "ltoudp://239.192.76.84:\(try FreePort.udp())"
            return ToggledService(
                start: { macIP.start(availableInterfaces: [interface]) }, stop: { macIP.stop() },
                isStarting: { macIP.isStarting }, isRunning: { macIP.isRunning },
                status: { macIP.statusMessage }, error: { macIP.errorMessage },
                settingsKeys: [MacIPGatewayService.settings.key]
            )
        case .airPrint:
            let printing = PrintSharingService()
            let interface = "ltoudp://239.192.76.84:\(try FreePort.udp())"
            printing.airPrintBindHost = "127.0.0.1"
            printing.airPrintPort = "\(try FreePort.tcp())"
            printing.airPrintEnableBonjour = false
            printing.airPrintPrinters = [AirPrintBridgedPrinterConfig(
                displayName: "Test", appleTalkTarget: "Test:LaserWriter@*", printerType: .laserWriter,
                zone: "*", enabled: true
            )]
            return ToggledService(
                start: { printing.startAirPrintBridge(availableInterfaces: [interface]) },
                stop: { printing.stopAirPrintBridge() },
                isStarting: { printing.isAirPrintStarting }, isRunning: { printing.isAirPrintRunning },
                status: { printing.airPrintStatusMessage }, error: { printing.airPrintErrorMessage },
                settingsKeys: [PrintSharingService.settings.key]
            )
        #endif
        }
    }

    private func wait(_ problem: @autoclosure () -> String = "", until condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try !condition() {
            try #require(ContinuousClock.now < deadline, "Nothing happened for 20 seconds. \(problem())")
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Ports of 127.0.0.1 that nothing uses.
private enum FreePort {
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
