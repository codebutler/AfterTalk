// AppState+Chooser.swift
// AfterTalkGUI
//
// Unified Chooser server list deduplication, selection reconciliation, and LaserWriter PAP printing.

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AppleTalkCore
import ClassicMacArchives
import PAPProtocol
import Shared

extension AppState {
    // MARK: - Unified Chooser Server List

    var chooserRows: [ChooserServerRow] {
        let bonjour = bonjourServers
        let slp = slpServers
        let discovered = discoveredServers

        // Deduplicate SLP servers against live Bonjour servers, preferring Bonjour when both
        // advertise the same endpoint, ServerSignature, or server name.
        let survivingSLP = slp.filter { s in
            !bonjour.contains { b in
                if let bSig = b.serverSignature, !bSig.isEmpty,
                   let sSig = s.serverSignature, !sSig.isEmpty {
                    return bSig == sSig
                }
                if let bHost = b.resolvedHost, !bHost.isEmpty,
                   bHost.caseInsensitiveCompare(s.host) == .orderedSame,
                   b.port == s.port {
                    return true
                }
                if b.displayName.caseInsensitiveCompare(s.displayName) == .orderedSame {
                    return true
                }
                return false
            }
        }

        // Deduplicate NBP AFPServer rows against live Bonjour and SLP servers, preferring TCP/IP.
        // When both report a ServerSignature, compare signatures directly so two distinct servers
        // sharing a name stay separate (and receive transport suffixes); otherwise match by name.
        let survivingNBP = discovered.filter { disc in
            let matchedBonjour = bonjour.contains { b in
                if let bSig = b.serverSignature, !bSig.isEmpty,
                   let dSig = disc.serverSignature, !dSig.isEmpty {
                    return bSig == dSig
                }
                if b.displayName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                if b.serviceName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                return false
            }
            if matchedBonjour { return false }

            let matchedSLP = survivingSLP.contains { s in
                if let sSig = s.serverSignature, !sSig.isEmpty,
                   let dSig = disc.serverSignature, !dSig.isEmpty {
                    return sSig == dSig
                }
                if s.displayName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                if s.serviceName.caseInsensitiveCompare(disc.displayName) == .orderedSame {
                    return true
                }
                return false
            }
            return !matchedSLP
        }

        var liveRows: [ChooserServerRow] = []
        liveRows.reserveCapacity(bonjour.count + survivingSLP.count + survivingNBP.count)
        for srv in bonjour {
            liveRows.append(.bonjour(srv))
        }
        for srv in survivingSLP {
            liveRows.append(.slp(srv))
        }
        for srv in survivingNBP {
            liveRows.append(.discovered(srv))
        }
        liveRows.sort { a, b in
            let nameA = a.liveDisplayName ?? ""
            let nameB = b.liveDisplayName ?? ""
            let cmp = nameA.localizedCaseInsensitiveCompare(nameB)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            // Prefer Bonjour -> SLP -> AppleTalk when names match
            func rank(_ row: ChooserServerRow) -> Int {
                switch row {
                case .bonjour: return 0
                case .slp: return 1
                case .discovered: return 2
                default: return 3
                }
            }
            let rA = rank(a)
            let rB = rank(b)
            if rA != rB { return rA < rB }
            return a.stableID < b.stableID
        }

        let savedOnly = savedServerStore.servers.filter { saved in
            switch saved.transportType {
            case "ethertalk":
                return !discovered.contains { disc in
                    let discAddr = "\(disc.network).\(disc.node).\(disc.socket)"
                    let nameMatches = disc.displayName.caseInsensitiveCompare(saved.name) == .orderedSame
                    let addrMatches = discAddr == saved.host
                    let ifaceMatches = saved.interface == nil || disc.interface.isEmpty || saved.interface == disc.interface
                    return (nameMatches || addrMatches) && ifaceMatches
                }
            case "tcp":
                return !bonjour.contains { bonjourServer($0, matchesSaved: saved) }
                    && !survivingSLP.contains { slpServer($0, matchesSaved: saved) }
            default:
                return true
            }
        }

        var rows: [ChooserServerRow] = []
        rows.reserveCapacity(liveRows.count + savedOnly.count + 2)
        if !liveRows.isEmpty {
            rows.append(.sectionHeader("On Network"))
            rows.append(contentsOf: liveRows)
        }
        if !savedOnly.isEmpty {
            rows.append(.sectionHeader("Saved Servers"))
            for saved in savedOnly {
                rows.append(.saved(saved))
            }
        }
        return rows
    }

    private func slpServer(_ slp: SLPAFPServer, matchesSaved saved: SavedServer) -> Bool {
        guard saved.transportType == "tcp" else { return false }
        if saved.host.caseInsensitiveCompare(slp.host) == .orderedSame && saved.port == slp.port {
            return true
        }
        if saved.name.caseInsensitiveCompare(slp.displayName) == .orderedSame {
            return true
        }
        if saved.name.caseInsensitiveCompare(slp.serviceName) == .orderedSame {
            return true
        }
        return false
    }

    private func bonjourServer(_ bonjour: BonjourAFPServer, matchesSaved saved: SavedServer) -> Bool {
        guard saved.transportType == "tcp" else { return false }
        if let bn = saved.bonjourName, !bn.isEmpty,
           bn.caseInsensitiveCompare(bonjour.serviceName) == .orderedSame {
            return true
        }
        if let host = bonjour.resolvedHost, !host.isEmpty,
           saved.host.caseInsensitiveCompare(host) == .orderedSame,
           saved.port == bonjour.port {
            return true
        }
        if saved.name.caseInsensitiveCompare(bonjour.displayName) == .orderedSame {
            return true
        }
        if saved.name.caseInsensitiveCompare(bonjour.serviceName) == .orderedSame {
            return true
        }
        return false
    }

    var selectedChooserRow: ChooserServerRow? {
        let rows = chooserRows
        let idx = Int(selectedChooserIndex)
        guard idx >= 0, idx < rows.count else { return nil }
        let row = rows[idx]
        return row.isSelectable ? row : nil
    }

    func syncChooserSelectionIDFromIndex() {
        let rows = chooserRows
        let idx = Int(selectedChooserIndex)
        if idx >= 0, idx < rows.count, rows[idx].isSelectable {
            selectedChooserRowID = rows[idx].stableID
        } else {
            selectedChooserRowID = nil
            selectedChooserIndex = -1
        }
    }

    func reconcileChooserSelection() {
        let rows = chooserRows
        if let targetID = selectedChooserRowID,
           let newIdx = rows.firstIndex(where: { $0.stableID == targetID && $0.isSelectable }) {
            selectedChooserIndex = Int32(newIdx)
        } else {
            selectedChooserRowID = nil
            selectedChooserIndex = -1
        }
    }

    // MARK: - Chooser LaserWriter / PAP Printing

    var selectedPrinter: DiscoveredServer? {
        let idx = Int(selectedPrinterIndex)
        guard idx >= 0, idx < discoveredPrinters.count else { return nil }
        return discoveredPrinters[idx]
    }

    func selectChooserService(_ service: ChooserServiceKind) {
        guard selectedChooserService != service else { return }
        selectedChooserService = service
        if service == .laserWriter {
            reconcilePrinterSelection()
            if selectedPrinter != nil && selectedPrinterStatus.isEmpty && !isQueryingPrinterStatus {
                refreshSelectedPrinterStatus()
            }
        }
    }

    func selectPrinter(at index: Int32) {
        let i = Int(index)
        guard i >= 0, i < discoveredPrinters.count else {
            selectedPrinterIndex = -1
            selectedPrinterID = nil
            selectedPrinterStatus = ""
            printerStatusTask?.cancel()
            printerStatusTask = nil
            isQueryingPrinterStatus = false
            return
        }
        let printer = discoveredPrinters[i]
        let changed = (selectedPrinterID != printer.id)
        selectedPrinterIndex = index
        selectedPrinterID = printer.id
        if changed {
            selectedPrinterStatus = ""
            refreshSelectedPrinterStatus()
        }
    }

    func reconcilePrinterSelection() {
        if let targetID = selectedPrinterID,
           let newIdx = discoveredPrinters.firstIndex(where: { $0.id == targetID }) {
            selectedPrinterIndex = Int32(newIdx)
        } else {
            selectedPrinterID = nil
            selectedPrinterIndex = -1
            selectedPrinterStatus = ""
        }
    }

    private func makeDatagramIO(forInterface iface: String, replySocket: UInt8, useXPC: Bool) -> AppleTalkDatagramIO {
        if TashTalkConstants.isTashTalkInterface(iface),
           let devPath = TashTalkConstants.parseSpec(iface) {
            return TashTalkService(devicePath: devPath)
        }
        if iface.lowercased().hasPrefix(LToUDPConstants.interfacePrefix) {
            let parsed = LToUDPConstants.parseSpec(iface)
            return LToUDPService(
                group: parsed?.group ?? LToUDPConstants.defaultMulticastGroup,
                port: parsed?.port ?? LToUDPConstants.defaultPort
            )
        }
        if iface.lowercased().hasPrefix(AURPConstants.interfacePrefix),
           let parsed = AURPConstants.parseSpec(iface) {
            return AURPTunnelService(
                peerHost: parsed.peerHost,
                peerPort: parsed.peerPort,
                localPort: parsed.localPort
            )
        }
        #if os(macOS)
        return useXPC ? XPCDDPDatagramIO(socket: replySocket) : LocalAppleTalkService()
        #else
        return LocalAppleTalkService()
        #endif
    }

    func refreshSelectedPrinterStatus() {
        guard let printer = selectedPrinter else { return }
        let iface = printer.interface.isEmpty ? selectedInterfaceName : printer.interface
        guard !iface.isEmpty else {
            selectedPrinterStatus = "No network interface available."
            return
        }
        let useXPC = shouldUseHelper(forInterface: iface)
        let sls = AppleTalkAddress(network: printer.network, node: printer.node, socket: printer.socket)
        let targetID = printer.id

        printerStatusTask?.cancel()
        isQueryingPrinterStatus = true
        selectedPrinterStatus = "Checking status..."

        printerStatusTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let replySocket: UInt8 = 0x24
            let io = self.makeDatagramIO(forInterface: iface, replySocket: replySocket, useXPC: useXPC)

            do {
                try await io.open(interface: iface, promiscuous: true)
                _ = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: iface,
                    io: io,
                    replySocket: replySocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(300)
                )
                let client = PAPClient(io: io, localSocket: replySocket)
                let status = try await client.getStatus(at: sls)
                await io.close()
                guard !Task.isCancelled, self.selectedPrinterID == targetID else { return }
                self.selectedPrinterStatus = status.isEmpty ? "Ready" : status
            } catch is CancellationError {
                await io.close()
                return
            } catch {
                await io.close()
                guard !Task.isCancelled, self.selectedPrinterID == targetID else { return }
                self.selectedPrinterStatus = PlatinumForm.friendlyError(error)
            }
            if self.selectedPrinterID == targetID {
                self.isQueryingPrinterStatus = false
            }
        }
    }

    func printFileToSelectedPrinter() {
        guard !isSendingPrintJob, let printer = selectedPrinter else { return }
        let urls = PlatformBridge.chooseOpenURLs(
            title: "Print to \(printer.displayName)",
            prompt: "Print",
            canChooseFiles: true,
            canChooseDirectories: false,
            allowsMultipleSelection: false
        )
        guard let fileURL = urls.first else { return }
        printFile(fileURL, to: printer)
    }

    func printFile(_ fileURL: URL, to printer: DiscoveredServer) {
        guard !isSendingPrintJob else { return }

        let iface = printer.interface.isEmpty ? selectedInterfaceName : printer.interface
        guard !iface.isEmpty else {
            showError(title: "No Network Interface", message: "No active network interface is available.")
            return
        }
        let useXPC = shouldUseHelper(forInterface: iface)
        let sls = AppleTalkAddress(network: printer.network, node: printer.node, socket: printer.socket)
        let printerName = printer.displayName
        let printerType = ClassicPrinterType.from(nbpType: printer.type) ?? .laserWriter
        let fileName = fileURL.lastPathComponent

        printJobTask?.cancel()
        isSendingPrintJob = true
        printJobStatusText = "Preparing \(fileName)..."

        printJobTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let jobData: Data
            do {
                jobData = try await Task.detached(priority: .userInitiated) {
                    try PrintOutputBackend.prepareJob(from: fileURL, for: printerType)
                }.value
            } catch {
                self.isSendingPrintJob = false
                self.printJobStatusText = ""
                self.showError(title: "Could Not Prepare File for Printing", message: "\(error)")
                return
            }

            let replySocket: UInt8 = 0x25
            let io = self.makeDatagramIO(forInterface: iface, replySocket: replySocket, useXPC: useXPC)

            do {
                self.printJobStatusText = "Connecting to \(printerName)..."
                try await io.open(interface: iface, promiscuous: true)
                _ = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: iface,
                    io: io,
                    replySocket: replySocket,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(300)
                )
                let client = PAPClient(io: io, localSocket: replySocket)
                try await client.sendJob(
                    jobData,
                    to: sls,
                    statusHandler: { [weak self] status in
                        guard !status.isEmpty else { return }
                        Task { @MainActor [weak self] in
                            self?.selectedPrinterStatus = status
                        }
                    },
                    progress: { [weak self] sent, total in
                        let pct = total > 0 ? Int((Double(sent) / Double(total) * 100.0).rounded()) : 100
                        Task { @MainActor [weak self] in
                            self?.printJobStatusText = "Printing \(fileName)... \(pct)%"
                        }
                    }
                )
                await io.close()
                self.isSendingPrintJob = false
                self.printJobStatusText = ""
                self.selectedPrinterStatus = "Printed \(fileName) to \(printerName)."
            } catch is CancellationError {
                await io.close()
                self.isSendingPrintJob = false
                self.printJobStatusText = ""
            } catch {
                await io.close()
                self.isSendingPrintJob = false
                self.printJobStatusText = ""
                self.showError(title: "Print Failed", message: "\(error)")
            }
        }
    }

}
