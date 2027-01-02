// RemoteWindowTests.swift
// AfterTalkGUITests

import AfterTalkClient
import AppleTalkCore
import Foundation
import PPCToolbox
import SwiftImGui
import Testing
import TimbuktuProtocol
import ClassicMacFormats
import Utilities
@testable import AfterTalkGUI
@testable import AppleNetworkAssistant

/// A Mac that answers Apple Network Assistant's requests for its screen, and notes them.
private actor ScreenMac: ANADatagramTransport {
    nonisolated var transportKind: ANATransportKind { .udpIPv4 }
    nonisolated var maxPayloadSize: Int { 1450 }
    nonisolated let localNetAddress: ANANetAddress = .ipv4(address: 0x7F00_0001, port: 3283)
    private var inbound: [ANADatagram] = []
    private(set) var isClosed = false
    /// The mode of every request to start sending pictures, without requests sent twice in a row.
    private(set) var startModes: [UInt8] = []
    /// What was asked, except for the screen and a reply to it.
    private(set) var opcodes: Set<UInt16> = []

    func send(_ datagram: ANADatagram) async throws {
        opcodes.insert(UInt16(datagram.handlerID))
        guard datagram.handlerID == ANAOpcodes.screenControl,
              let control = try? ANAWireCodec.decodeScreenControl(datagram.payload) else { return }
        if control.subcommandRaw == ANAScreenShareSubcommand.queryDisplay.rawValue {
            let screen = ANAScreenShareControl(
                sessionID: 0, subcommandRaw: 0, isBusy: false,
                bounds: ANAQuickDrawRect(x: 0, y: 0, width: 64, height: 64), colorDepth: 16, isColor: true
            )
            inbound.append(ANAWireCodec.makeRPCReplyDatagram(
                echoedOpcode: ANAOpcodes.screenControl, body: ANAWireCodec.encodeScreenControl(screen)
            ))
            return
        }
        if control.subcommandRaw == 1, startModes.last != control.controlMode.rawValue {
            startModes.append(control.controlMode.rawValue)
        }
        inbound.append(ANADatagram(handlerID: 0, payload: Data([0, UInt8(datagram.handlerID), 0, 0])))
    }

    /// The Mac ends the screen session.
    func stopScreen() {
        inbound.append(ANADatagram(
            handlerID: ANAOpcodes.screenData, payload: ANAWireCodec.encodeScreenPacket(.stop(sessionID: 0x32))
        ))
    }

    func receive() async throws -> ANADatagram? {
        while inbound.isEmpty, !isClosed, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        return inbound.isEmpty ? nil : inbound.removeFirst()
    }

    func close() async { isClosed = true }
}

@MainActor
@Suite("Windows that show another computer's screen", .serialized)
struct RemoteWindowTests {
    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<3_000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out")
    }

    private func observedMac() async throws -> (service: ANAService, machine: ANALabMachine, mac: ScreenMac) {
        let endpoint = ANAClientEndpoint(name: "Mac", host: "127.0.0.1")
        let mac = ScreenMac()
        let session = ANASession(
            endpoint: endpoint, transport: mac, authTier: .classicANA4,
            loginReply: ANALoginReply(), sessionCipher: nil, requestTimeout: .seconds(30)
        )
        await session.startReaderLoop()
        let service = ANAService()
        let machine = ANALabMachine(endpoint: endpoint)
        machine.activeSession = session
        service.machines = [machine]
        service.openRemoteScreen(for: machine, controlMode: false, useHelper: false)
        try await wait { await session.isObserving }
        return (service, machine, mac)
    }

    @Test("Control on a window opened with Observe asks the Mac for control")
    func controlAfterObserve() async throws {
        let (service, machine, mac) = try await observedMac()
        defer { service.stopAll() }
        service.openRemoteScreen(for: machine, controlMode: true, useHelper: false)
        try await wait { await mac.startModes.count == 2 }
        #expect(await mac.startModes == [
            ANAScreenControlMode.observe.rawValue, ANAScreenControlMode.controlShared.rawValue,
        ])
        #expect(service.remoteWindows.count == 1)
        #expect(service.remoteWindows.first?.statusText == "Controlling")
    }

    @Test("Typing the clipboard stops when the control ends")
    func typingStops() async throws {
        let (service, _, mac) = try await observedMac()
        defer { service.stopAll() }
        let window = try #require(service.remoteWindows.first)
        service.setControlMode(true, of: window)
        try await wait { await mac.startModes.count == 2 }
        service.type(String(repeating: "a", count: 5_000), to: window)
        #expect(window.isClipboardBusy)
        service.setControlMode(false, of: window)
        try await wait { !window.isClipboardBusy }
        #expect(window.clipboardStatusText == "Typing stopped")
    }

    @Test("Quitting logs out of the Macs before it is done")
    func logoutAtQuit() async throws {
        let (service, machine, mac) = try await observedMac()
        await service.stopAll().value
        #expect(machine.activeSession == nil)
        #expect(await mac.opcodes.contains(UInt16(ANAOpcodes.authLogout)))
        #expect(await mac.isClosed)
    }

    @Test("A window says when the Mac ended the screen session, and can start it again")
    func endedByMac() async throws {
        let (service, machine, mac) = try await observedMac()
        defer { service.stopAll() }
        let window = try #require(service.remoteWindows.first)
        await mac.stopScreen()
        try await wait { window.pictures == .ended }
        #expect(window.statusText == "Disconnected")
        service.openRemoteScreen(for: machine, controlMode: false, useHelper: false)
        #expect(window.statusText == "Observing" && window.pictures == .starting(control: false))
    }

    @Test("A recording that reaches its limit stops, says so, and is kept until it is saved")
    func recordingLimit() async throws {
        let capture = RemoteScreenCaptureState()
        defer { capture.cancelRecording() }
        func show(_ shade: UInt8) { capture.updateFramebuffer(rgba: Data(repeating: shade, count: 8 * 8 * 4), width: 8, height: 8) }
        show(0)
        capture.startRecording(limits: .init(minFrameInterval: 0, maxFrames: 1))
        show(1)
        try await wait { capture.hasReachedLimit }
        #expect(!capture.isRecording && capture.showLimitAlert)
        // What comes next doesn't start again or replace the recording.
        show(2)
        capture.startRecording()
        #expect(!capture.isRecording && capture.hasReachedLimit)
    }

    @Test("The applications of one Mac are not offered for another")
    func applicationsOfAnotherMac() {
        let service = PPCService()
        service.transportMode = PPCTransportMode.eppcTCP.rawValue
        service.eppcPort = "1"
        func open(_ host: String) {
            service.eppcHost = host
            service.listPorts { _ in false }
        }
        open("127.0.0.1")
        service.ports = [PortInfoRec(authRequired: false, port: PPCPortRec(name: "Finder"))]
        open("127.0.0.1")
        #expect(service.ports.count == 1)
        open("127.0.0.2")
        #expect(service.ports.isEmpty)
        #expect(service.targetName == "127.0.0.2")
    }

    @Test("Applications are not offered once another address is typed, before it is asked")
    func applicationsOfTypedAddress() {
        let service = PPCService()
        service.transportMode = PPCTransportMode.eppcTCP.rawValue
        service.eppcHost = "127.0.0.1"
        service.ports = [PortInfoRec(authRequired: false, port: PPCPortRec(name: "Finder"))]
        #expect(service.ports.count == 1)
        service.eppcHost = "127.0.0.2"
        #expect(service.ports.isEmpty)
    }

    @Test("The login for a Deep Probe is not kept for the next Mac")
    func deepProbeLogin() {
        let inspector = RemoteHostInspectorController()
        func inspect(_ name: String) {
            inspector.inspect(target: RemoteHostProbeTarget(id: name, title: name), useXPC: false, skipLiveProbe: true)
        }
        inspect("First")
        (inspector.deepUsername, inspector.deepPassword, inspector.deepANAPassword) = ("ann", "secret", "secret")
        inspect("First")
        #expect(inspector.deepPassword == "secret")
        inspect("Second")
        #expect(inspector.deepUsername + inspector.deepPassword + inspector.deepANAPassword == "")
    }

    @Test("Files for a printer wait until the one before them is done")
    func printQueue() async throws {
        let printers = ChooserPrinters()
        var errors = 0, read: [Int] = []
        printers.onError = { _, _ in errors += 1 }
        let printer = AfterTalkGUI.DiscoveredServer(
            object: "Printer", type: "LaserWriter", zone: "*", network: 1, node: 2, socket: 130, interface: "no-such-interface"
        )
        for number in 1...3 {
            printers.printFile(URL(fileURLWithPath: "/no/such/file-\(number).txt"), to: printer) { read.append(number) }
        }
        #expect(printers.isPrinting && read.isEmpty)
        try await wait { errors == 3 }
        #expect(read == [1, 2, 3] && !printers.isPrinting)
    }

    @Test("The details of one LaserWriter are not shown for another")
    func detailsOfAnotherPrinter() {
        let app = AppState()
        app.chooserPrinters.printers = (1...2).map { node in
            AfterTalkGUI.DiscoveredServer(
                object: "Printer \(node)", type: "LaserWriter", zone: "*", network: 1, node: node, socket: 130,
                interface: "no-such-interface"
            )
        }
        let service = LaserWriterUtilityService()
        let ids = service.availablePrinters(from: app).map(\.id)
        #expect(ids.count == 2)
        service.selectedPrinterID = ids[0]
        service.refreshAll(appState: app)
        service.fonts = ["Courier"]
        service.selectedPrinterID = ids[1]
        service.refreshAll(appState: app)
        #expect(service.fonts.isEmpty && service.diagnostics == nil)
    }

    @Test("A chosen printer of this computer stays chosen while it is not listed")
    func missingCUPSPrinter() async throws {
        let service = PrintSharingService()
        service.cupsPrinterName = "Office"
        service.availableCUPSPrinters = ["not asked yet"]
        service.refreshCUPSPrinters()
        try await wait { service.availableCUPSPrinters != ["not asked yet"] }
        #expect(service.cupsPrinterName == "Office")
    }

    @Test("A failed login leaves the login dialog of another Mac alone")
    func loginOfAnotherMac() async throws {
        let service = ANAService()
        defer { service.stopAll() }
        let first = ANALabMachine(endpoint: ANAClientEndpoint(name: "First", host: "127.0.0.1", port: 29_997))
        let second = ANALabMachine(endpoint: ANAClientEndpoint(name: "Second", host: "127.0.0.1", port: 29_998))
        service.machines = [first, second]
        var failures: [String] = []
        service.onFailure = { title, _ in failures.append(title) }
        service.promptPassword(for: first, action: .fetchInventory)
        service.submitPasswordPrompt { _ in false }
        service.promptPassword(for: second, action: .emptyTrash)
        service.passwordDraft = "for the second"
        try await wait { !failures.isEmpty || !service.passwordPromptError.isEmpty }
        #expect(failures.contains { $0.contains("First") })
        #expect(service.passwordPromptError.isEmpty && service.passwordDraft == "for the second")
        #expect(service.pendingAuthMachine === second)
    }

    @Test("A Timbuktu window that failed makes room for a new try")
    func timbuktuAgain() async throws {
        let service = TimbuktuService()
        defer { service.stopAll() }
        let host = service.addManualIPHost(host: "127.0.0.1", port: 29_996)
        service.openRemoteScreen(for: host, controlMode: false, credentials: .guest)
        let failed = try #require(service.remoteWindows.first)
        try await wait { failed.hasEnded }
        service.openRemoteScreen(for: host, controlMode: true, credentials: .guest)
        #expect(service.remoteWindows.filter(\.isOpen).count == 1)
        #expect(service.remoteWindows.last !== failed && service.remoteWindows.last?.isControlMode == true)
    }

    @Test("The Script Editor's menu of targets follows the Macs on the network")
    func scriptTarget() throws {
        let ppc = PPCService()
        let editor = ScriptEditorService()
        func entry(_ name: String, _ node: UInt8) -> PPCHostEntry {
            let address = AppleTalkAddress(network: 1, node: node, socket: 9)
            return PPCHostEntry(host: PPCHost(name: name, zone: "*", address: address), interface: "x")
        }
        func pick(_ name: String) throws {
            let choices = editor.targetChoices(from: ppc)
            editor.targetIndex(in: choices).value = Int32(try #require(choices.firstIndex { $0.label.contains(name) }))
        }
        ppc.applyChooserScan([entry("Quadra", 2)])
        try pick("Quadra")
        for scan in [[entry("Mac Plus", 3), entry("Quadra", 2)], [entry("Mac Plus", 3)], []] {
            ppc.applyChooserScan(scan)
            #expect(editor.activeTargetChoice(from: ppc).label.contains("Quadra"))
        }
        try pick("Custom")
        ppc.applyChooserScan([entry("Mac Plus", 3), entry("SE/30", 4)])
        #expect(editor.activeTargetChoice(from: ppc).kind == .customEPPC)
    }

    @Test("The clipboard goes to the Mac in the window, not to another one with its name")
    func clipboardHost() throws {
        let app = AppState()
        func host(node: UInt8, on interface: String) -> PPCHostEntry {
            PPCHostEntry(host: PPCHost(name: "Lab Mac", address: AppleTalkAddress(network: 100, node: node, socket: 249)), interface: interface)
        }
        let controlled = ANAClientEndpoint(
            name: "Lab Mac", address: AppleTalkAddress(network: 100, node: 21, socket: ANAConstants.ddpSocket), interface: "en0"
        )
        let window = ANARemoteScreenWindow(machine: ANALabMachine(endpoint: controlled), controlMode: true)

        app.ppcService.hosts = [host(node: 2, on: "en0")]
        #expect(app.matchingPPCHost(for: window) == nil)
        app.ppcService.hosts = [host(node: 2, on: "en0"), host(node: 21, on: "en1"), host(node: 21, on: "en0")]
        #expect(app.matchingPPCHost(for: window) == host(node: 21, on: "en0"))
        // Known from another network only: still reached where the window's Mac is.
        app.ppcService.hosts = [host(node: 21, on: "en1")]
        #expect(app.matchingPPCHost(for: window) == host(node: 21, on: "en0"))

        // A Mac under control over TCP/IP has no AppleTalk address to compare.
        let overIP = ANAClientEndpoint(name: "Lab Mac", host: "192.168.1.9")
        #expect(app.matchingPPCHost(for: ANARemoteScreenWindow(machine: ANALabMachine(endpoint: overIP), controlMode: true)) == nil)
    }
}
