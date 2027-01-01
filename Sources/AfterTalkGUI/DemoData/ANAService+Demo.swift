// ANAService+Demo.swift
// AfterTalkGUI
//
// A made-up computer lab, its screens and chats, for previews and screenshots.

import Foundation
import AppleNetworkAssistant
import AppleTalkCore
import SwiftImGui

extension ANAService {
    /// Populate a realistic 4-Mac Classic Mac OS 9 Computer Lab using authentic
    /// `MLS 2.0` / DDP socket `0x27` (39) endpoints for offline preview and screenshot QA.
    func seedDemoLab() {
        stopAll()
        remoteWindows.removeAll()
        isDemoMode = true
        isDiscovering = false
        discoveryError = ""

        let specs: [(name: String, zone: String, addr: AppleTalkAddress, inv: ANAInventoryReport, state: ANASyntheticDesktop.State, status: String)] = [
            (
                name: "Lab PowerMac G3",
                zone: "Computer Lab",
                addr: AppleTalkAddress(network: 100, node: 21, socket: ANAConstants.ddpSocket),
                inv: ANAInventoryReport(
                    computerName: "Lab PowerMac G3",
                    machineModel: "Power Macintosh G3 (Blue & White)",
                    cpuDescription: "PowerPC 750 @ 400 MHz",
                    ramMegabytes: 256,
                    osVersion: "Mac OS 9.2.2",
                    networkAssistantVersion: "Network Assistant Client 4.0.3",
                    appleTalkAddress: "100.21.39",
                    ipAddress: "192.168.10.21",
                    macAddress: "00:0A:95:10:21:01",
                    screenWidth: 640,
                    screenHeight: 480,
                    colorDepthBits: 16,
                    frontmostApplication: "SimpleText",
                    mountedVolumes: ["Macintosh HD", "Lab Server", "Student Work"],
                    isScreenLocked: false,
                    curtainMessage: ""
                ),
                state: ANASyntheticDesktop.State(
                    computerName: "Lab PowerMac G3",
                    frontmostApplication: "SimpleText",
                    documentLines: [
                        "CS 101 - Intro to Macintosh Lab",
                        "Assignment 3: AppleTalk Networking",
                        "",
                        "1. Open Chooser from the Apple menu.",
                        "2. Select AppleShare in Computer Lab.",
                        "3. Save your report to Lab Server.",
                    ],
                    cursorX: 252,
                    cursorY: 184,
                    isScreenLocked: false,
                    desktopTheme: 0,
                    clockText: "2:45 PM"
                ),
                status: "Observing"
            ),
            (
                name: "iMac DV 400",
                zone: "Computer Lab",
                addr: AppleTalkAddress(network: 100, node: 34, socket: ANAConstants.ddpSocket),
                inv: ANAInventoryReport(
                    computerName: "iMac DV 400",
                    machineModel: "iMac (Slot Loading)",
                    cpuDescription: "PowerPC 750 @ 400 MHz",
                    ramMegabytes: 192,
                    osVersion: "Mac OS 9.1",
                    networkAssistantVersion: "Network Assistant Client 4.0.3",
                    appleTalkAddress: "100.34.39",
                    ipAddress: "192.168.10.34",
                    macAddress: "00:0A:95:10:34:02",
                    screenWidth: 640,
                    screenHeight: 480,
                    colorDepthBits: 16,
                    frontmostApplication: "HyperCard",
                    mountedVolumes: ["Macintosh HD", "Lab Server"],
                    isScreenLocked: false,
                    curtainMessage: ""
                ),
                state: ANASyntheticDesktop.State(
                    computerName: "iMac DV 400",
                    frontmostApplication: "HyperCard",
                    documentLines: [
                        "HyperCard Stack: Solar System Tour",
                        "Card 4 of 12 - Mars Overview",
                        "",
                        "Orbit Period: 687 Earth days",
                        "Moons: Phobos and Deimos",
                    ],
                    cursorX: 310,
                    cursorY: 210,
                    isScreenLocked: false,
                    desktopTheme: 1,
                    clockText: "2:45 PM"
                ),
                status: "Available"
            ),
            (
                name: "PowerBook G3 Pismo",
                zone: "Faculty",
                addr: AppleTalkAddress(network: 101, node: 14, socket: ANAConstants.ddpSocket),
                inv: ANAInventoryReport(
                    computerName: "PowerBook G3 Pismo",
                    machineModel: "PowerBook G3 (FireWire)",
                    cpuDescription: "PowerPC 750 @ 500 MHz",
                    ramMegabytes: 384,
                    osVersion: "Mac OS 9.2.2",
                    networkAssistantVersion: "Remote Desktop Classic 1.2",
                    appleTalkAddress: "101.14.39",
                    ipAddress: "192.168.10.14",
                    macAddress: "00:0A:95:10:14:03",
                    screenWidth: 640,
                    screenHeight: 480,
                    colorDepthBits: 16,
                    frontmostApplication: "ClarisWorks",
                    mountedVolumes: ["Pismo HD", "Faculty Share"],
                    isScreenLocked: false,
                    curtainMessage: ""
                ),
                state: ANASyntheticDesktop.State(
                    computerName: "PowerBook G3 Pismo",
                    frontmostApplication: "ClarisWorks",
                    documentLines: [
                        "Faculty Lecture Notes - Week 7",
                        "Classic AppleTalk Protocols",
                        "",
                        "- NBP: MLS 2.0 on DDP Socket 39",
                        "- NetCommander: DDP 0xAF / UDP 3283",
                        "- AFP: Apple Filing Protocol",
                    ],
                    cursorX: 188,
                    cursorY: 142,
                    isScreenLocked: false,
                    desktopTheme: 2,
                    clockText: "2:45 PM"
                ),
                status: "Available"
            ),
            (
                name: "Performa 6400",
                zone: "Computer Lab",
                addr: AppleTalkAddress(network: 100, node: 52, socket: ANAConstants.ddpSocket),
                inv: ANAInventoryReport(
                    computerName: "Performa 6400",
                    machineModel: "Macintosh Performa 6400/200",
                    cpuDescription: "PowerPC 603e @ 200 MHz",
                    ramMegabytes: 64,
                    osVersion: "Mac OS 8.6",
                    networkAssistantVersion: "Network Assistant Client 3.6.1",
                    appleTalkAddress: "100.52.39",
                    ipAddress: "192.168.10.52",
                    macAddress: "00:0A:95:10:52:04",
                    screenWidth: 640,
                    screenHeight: 480,
                    colorDepthBits: 8,
                    frontmostApplication: "Finder",
                    mountedVolumes: ["Macintosh HD"],
                    isScreenLocked: true,
                    curtainMessage: "Eyes on the front of the room."
                ),
                state: ANASyntheticDesktop.State(
                    computerName: "Performa 6400",
                    frontmostApplication: "Finder",
                    isScreenLocked: true,
                    curtainMessage: "Eyes on the front of the room.",
                    desktopTheme: 3,
                    clockText: "2:45 PM"
                ),
                status: "Screen Locked"
            ),
        ]

        machines = specs.map { spec in
            let ep = ANAClientEndpoint(
                name: spec.name,
                nbpType: ANAConstants.primaryNBPType,
                zone: spec.zone,
                address: spec.addr,
                interface: "en0"
            )
            let machine = ANALabMachine(
                endpoint: ep,
                inventory: spec.inv,
                statusText: spec.status,
                isScreenLocked: spec.inv.isScreenLocked,
                curtainMessage: spec.inv.curtainMessage,
                desktopTheme: spec.state.desktopTheme
            )
            machine.syntheticState = spec.state
            if let fb = renderSyntheticFramebuffer(for: machine, width: 640, height: 480) {
                machine.updateThumbnail(from: fb)
            }
            return machine
        }
        selectedMachineID = machines.first?.id
    }

    private func renderSyntheticFramebuffer(for machine: ANALabMachine, width: Int, height: Int) -> ANAFramebuffer? {
        let state = machine.syntheticState ?? ANASyntheticDesktop.State(
            computerName: machine.endpoint.name,
            isScreenLocked: machine.isScreenLocked,
            curtainMessage: machine.curtainMessage.isEmpty ? "Screen locked by Administrator." : machine.curtainMessage,
            desktopTheme: machine.desktopTheme
        )
        let rgba = ANASyntheticDesktop.render(width: width, height: height, state: state)
        guard var fb = try? ANAFramebuffer(width: width, height: height) else { return nil }
        try? fb.replaceRGBA(rgba, width: width, height: height, isScreenLocked: state.isScreenLocked)
        return fb
    }

    func refreshSyntheticVisuals(for machine: ANALabMachine) {
        guard let fb = renderSyntheticFramebuffer(for: machine, width: 640, height: 480) else { return }
        machine.updateThumbnail(from: fb)
        for win in remoteWindows where win.machineID == machine.id && win.isOpen {
            win.uploadFramebuffer(fb)
            win.frameCount += 1
            win.isScreenLocked = machine.isScreenLocked
            win.curtainMessage = machine.curtainMessage
            win.statusText = machine.isScreenLocked
                ? "Screen Locked"
                : (win.isControlMode ? "Controlling" : "Observing")
        }
    }

    func openDemoTextChat(for machine: ANALabMachine) {
        if let existing = chatWindows.first(where: { $0.machineID == machine.id && $0.isOpen }) {
            SetWindowFocus.now(existing.windowID)
            return
        }
        let win = ANAChatWindow(machine: machine, adminName: "AfterTalk")
        let now = Date()
        win.messages = [
            ANAChatMessage(
                sequence: 1,
                sender: .local,
                text: "Hi \(machine.endpoint.name)! Ready for today's lab demo?",
                timestamp: now.addingTimeInterval(-90)
            ),
            ANAChatMessage(
                sequence: 2,
                sender: .remote,
                text: "Yes! AppleTalk + ANA 4.0 looks awesome!",
                timestamp: now.addingTimeInterval(-45)
            ),
            ANAChatMessage(
                sequence: 3,
                sender: .local,
                text: "Great — let me know if you need any help with SimpleText.",
                timestamp: now.addingTimeInterval(-15)
            ),
        ]
        win.nextDemoSequence = 4
        win.peerLiveText = "All set here, thanks!"
        win.statusText = "Connected (Demo Text Chat)"
        win.scrollToBottom = true
        chatWindows.append(win)
        SetWindowFocus.now(win.windowID)
    }
}
