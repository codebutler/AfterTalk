// RemoteWindowTests.swift
// AfterTalkGUITests

import AppleTalkCore
import Foundation
import PPCToolbox
import SwiftImGui
import Testing
import TimbuktuProtocol
@testable import AfterTalkGUI
@testable import AppleNetworkAssistant

/// A Mac that answers Apple Network Assistant's requests for its screen, and notes them.
private actor ScreenMac: ANADatagramTransport {
    nonisolated var transportKind: ANATransportKind { .udpIPv4 }
    nonisolated var maxPayloadSize: Int { 1450 }
    nonisolated let localNetAddress: ANANetAddress = .ipv4(address: 0x7F00_0001, port: 3283)
    private var inbound: [ANADatagram] = []
    private var isClosed = false
    /// The mode of every request to start sending pictures, without requests sent twice in a row.
    private(set) var startModes: [UInt8] = []

    func send(_ datagram: ANADatagram) async throws {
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

    @Test("A failed login leaves the login dialog of another Mac alone")
    func loginOfAnotherMac() async throws {
        let service = ANAService()
        defer { service.stopAll() }
        let first = ANALabMachine(endpoint: ANAClientEndpoint(name: "First", host: "127.0.0.1", port: 29_997))
        let second = ANALabMachine(endpoint: ANAClientEndpoint(name: "Second", host: "127.0.0.1", port: 29_998))
        service.machines = [first, second]
        service.promptPassword(for: first, action: .fetchInventory)
        service.submitPasswordPrompt { _ in false }
        service.promptPassword(for: second, action: .emptyTrash)
        service.passwordDraft = "for the second"
        try await wait { !service.errorMessage.isEmpty || !service.passwordPromptError.isEmpty }
        #expect(service.errorMessage.contains("First"))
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
}
