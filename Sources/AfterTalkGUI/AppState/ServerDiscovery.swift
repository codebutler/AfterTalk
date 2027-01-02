// ServerDiscovery.swift
// AfterTalkGUI
//
// Finding servers, printers and zones with AppleTalk NBP, Bonjour and SLP.

import Foundation
import Shared
import SwiftImGui

/// Finds servers, printers and zones with AppleTalk NBP, Bonjour and SLP.
@MainActor
final class ServerDiscovery {
    let nbp = NBPBrowseService()
    let bonjour = BonjourAFPBrowser()
    let slp = SLPAFPBrowser()
    /// Why AppleTalk browsing could not start.
    @State var errorMessage: String = ""
    /// Something was found or lost, or browsing started or stopped.
    var onUpdate: (() -> Void)?

    init() {
        let update: () -> Void = { [weak self] in self?.onUpdate?() }
        nbp.onUpdate = update
        bonjour.onUpdate = update
        slp.onUpdate = update
    }

    var nbpServers: [DiscoveredServer] { nbp.afpServers }
    var bonjourServers: [BonjourAFPServer] { bonjour.servers }
    var slpServers: [SLPAFPServer] { slp.servers }
    var isBrowsing: Bool { nbp.isBrowsing || bonjour.isBrowsing || slp.isBrowsing }

    func startIP() {
        bonjour.start()
        slp.start()
    }

    func startAppleTalk(interfaces: [String], accessMode: NetworkAccessMode, helperWorking: Bool) {
        guard !interfaces.isEmpty else {
            errorMessage = "No Ethernet connection is available."
            nbp.clearResults()
            return
        }
        errorMessage = ""
        nbp.start(interfaces: interfaces, accessMode: accessMode, helperWorking: helperWorking)
    }

    func stopAppleTalk() {
        nbp.stop()
    }

    func stop() {
        stopAppleTalk()
        bonjour.stop()
        slp.stop()
    }
}
