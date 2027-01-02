// ChooserPrinters.swift
// AfterTalkGUI
//
// Printers in the Chooser: the selection, asking a printer for its status, and printing a file.

import Foundation
import SwiftImGui
import AppleTalkCore
import PAPProtocol

/// The Chooser's printer list and the print job started from it.
@MainActor
final class ChooserPrinters {
    @State var printers: [DiscoveredServer] = []
    @State var selectedIndex: Int32 = -1
    var selectedID: String?
    @State var status: String = ""
    @State var isQueryingStatus: Bool = false
    @State var isPrinting: Bool = false
    @State var jobStatus: String = ""
    private var statusTask: Task<Void, Never>?
    private var jobTask: Task<Void, Never>?
    /// Jobs that were started while another one is printing. They follow one after the other.
    private var waitingJobs: [(fileURL: URL, printer: DiscoveredServer, fileRead: (@MainActor () -> Void)?)] = []

    /// Interface for printers that were found without one.
    var defaultInterface: () -> String = { "" }
    /// Whether packets on an interface go through the privileged helper.
    var usesHelper: (String) -> Bool = { _ in false }
    /// Shows an error, given as title and message.
    var onError: (String, String) -> Void = { _, _ in }

    var selected: DiscoveredServer? {
        let idx = Int(selectedIndex)
        guard idx >= 0, idx < printers.count else { return nil }
        return printers[idx]
    }

    func select(at index: Int32) {
        let i = Int(index)
        guard i >= 0, i < printers.count else {
            selectedIndex = -1
            selectedID = nil
            status = ""
            statusTask?.cancel()
            statusTask = nil
            isQueryingStatus = false
            return
        }
        let printer = printers[i]
        let changed = (selectedID != printer.id)
        selectedIndex = index
        selectedID = printer.id
        if changed {
            status = ""
            refreshStatus()
        }
    }

    func reconcileSelection() {
        if let targetID = selectedID,
           let newIdx = printers.firstIndex(where: { $0.id == targetID }) {
            selectedIndex = Int32(newIdx)
        } else {
            selectedID = nil
            selectedIndex = -1
            status = ""
        }
    }

    /// A printer is on the network the Chooser found it on, so a router gets little time to answer.
    private static let setup = AppleTalkClientSetup(probeTimeout: .milliseconds(300))

    func refreshStatus() {
        guard let printer = selected else { return }
        let iface = printer.interface.isEmpty ? defaultInterface() : printer.interface
        guard !iface.isEmpty else {
            status = "No network interface available."
            return
        }
        let useXPC = usesHelper(iface)
        let sls = AppleTalkAddress(network: printer.network, node: printer.node, socket: printer.socket)
        let targetID = printer.id

        statusTask?.cancel()
        isQueryingStatus = true
        status = "Checking status..."

        statusTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let io = PlatformBridge.makeAppleTalkDatagramIO(interface: iface, replySocket: 0x24, useXPC: useXPC)

            do {
                let driver = try PrinterDrivers.driver(forPrinter: printer.type)
                let reported = try await withAppleTalkClient(io, interface: iface, replySocket: 0x24, setup: Self.setup) {
                    try await driver.status(of: sls, over: PrinterLink($0, object: printer.displayName)).text
                }
                guard !Task.isCancelled, self.selectedID == targetID else { return }
                self.status = reported.isEmpty ? "Ready" : reported
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.selectedID == targetID else { return }
                self.status = PlatinumForm.friendlyError(error)
            }
            if self.selectedID == targetID {
                self.isQueryingStatus = false
            }
        }
    }

    /// Asks for a file and prints it to `printer`, or to the selected one.
    func chooseAndPrintFile(to printer: DiscoveredServer? = nil) {
        guard !isPrinting, let printer = printer ?? selected else { return }
        PlatformBridge.chooseOpenURLsAsync(
            title: "Print to \(printer.displayName)",
            prompt: "Print",
            canChooseFiles: true,
            canChooseDirectories: false,
            allowsMultipleSelection: false
        ) { [weak self] urls in
            guard let self, let fileURL = urls.first else { return }
            self.printFile(fileURL, to: printer)
        }
    }

    /// Prints a file, after those that are still printing.
    ///
    /// - Parameter fileRead: called when `fileURL` is no longer needed, also when nothing is printed.
    func printFile(_ fileURL: URL, to printer: DiscoveredServer, fileRead: (@MainActor () -> Void)? = nil) {
        guard !isPrinting else {
            waitingJobs.append((fileURL, printer, fileRead))
            return
        }

        let iface = printer.interface.isEmpty ? defaultInterface() : printer.interface
        guard !iface.isEmpty else {
            onError("No Network Interface", "No active network interface is available.")
            fileRead?()
            printNextFile()
            return
        }
        let useXPC = usesHelper(iface)
        let sls = AppleTalkAddress(network: printer.network, node: printer.node, socket: printer.socket)
        let printerName = printer.displayName
        let printerType = ClassicPrinterType.from(nbpType: printer.type) ?? .laserWriter
        let fileName = fileURL.lastPathComponent

        jobTask?.cancel()
        isPrinting = true
        jobStatus = "Preparing \(fileName)..."

        jobTask = Task { @MainActor [weak self] in
            guard let self else {
                fileRead?()
                return
            }
            let driver: any PrinterDriver
            let jobData: Data
            do {
                driver = try PrinterDrivers.driver(forPrinter: printer.type)
                jobData = try await driver.makeJob(from: fileURL, for: printerType, color: false)
                fileRead?()
            } catch {
                fileRead?()
                self.isPrinting = false
                self.jobStatus = ""
                self.onError("Could Not Prepare File for Printing", "\(error)")
                self.printNextFile()
                return
            }

            let io = PlatformBridge.makeAppleTalkDatagramIO(interface: iface, replySocket: 0x25, useXPC: useXPC)

            do {
                self.jobStatus = "Connecting to \(printerName)..."
                try await withAppleTalkClient(io, interface: iface, replySocket: 0x25, setup: Self.setup) { client in
                    try await driver.send(
                        jobData,
                        to: sls,
                        over: PrinterLink(client, object: printerName),
                        status: { [weak self] reported in
                            guard !reported.isEmpty else { return }
                            Task { @MainActor [weak self] in
                                self?.status = reported
                            }
                        },
                        progress: { [weak self] sent, total in
                            let pct = total > 0 ? Int((Double(sent) / Double(total) * 100.0).rounded()) : 100
                            Task { @MainActor [weak self] in
                                self?.jobStatus = "Printing \(fileName)... \(pct)%"
                            }
                        }
                    )
                }
                self.isPrinting = false
                self.jobStatus = ""
                self.status = "Printed \(fileName) to \(printerName)."
            } catch is CancellationError {
                self.isPrinting = false
                self.jobStatus = ""
            } catch {
                self.isPrinting = false
                self.jobStatus = ""
                self.onError("Print Failed", "\(error)")
            }
            self.printNextFile()
        }
    }

    private func printNextFile() {
        guard !isPrinting, !waitingJobs.isEmpty else { return }
        let job = waitingJobs.removeFirst()
        printFile(job.fileURL, to: job.printer, fileRead: job.fileRead)
    }

    func clearSelection() {
        selectedID = nil
        selectedIndex = -1
        status = ""
    }

    func cancelTasks() {
        statusTask?.cancel()
        statusTask = nil
        let waiting = waitingJobs
        waitingJobs = []
        for job in waiting { job.fileRead?() }
        jobTask?.cancel()
        jobTask = nil
    }
}
