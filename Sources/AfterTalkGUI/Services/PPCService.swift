// PPCService.swift
// AfterTalkGUI
//
// Program Linking / PPC Toolbox service driving `ProgramLinkingScreen`:
// - Discovers `PPCToolBox` hosts across all AppleTalk interfaces configured in Settings -> Network
//   (EtherTalk, LocalTalk over UDP, TashTalk, AURP) or connects via Mac OS 9 `eppc://`
// - Records each discovered host's originating interface so subsequent operations connect over
//   the exact interface that host was discovered on
// - Lists running linkable applications (`IPCListPorts`)
// - Sends built-in remote actions (Restart, Shut Down, Sleep, Empty Trash, Open App, Quit App)
//   and custom 4CC Apple Events with Guest or Users & Groups authentication
// - Fetches and flattens live `GetAETE` (`'ascr'` / `'gdte'`) scripting dictionaries

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPSession
import AppleTalkCore
import AFPProtocol
import PPCToolbox
import Shared
import ClassicMacFormats
import Utilities

/// Transport mode selectable in the Program Linking window.
enum PPCTransportMode: Int32, CaseIterable {
    case appleTalk = 0
    case eppcTCP = 1

    var label: String {
        switch self {
        case .appleTalk: return "AppleTalk (ADSP)"
        case .eppcTCP: return "TCP/IP (eppc://)"
        }
    }
}

/// Resolved AppleTalk interface target from Settings -> Network with its Helper routing flag.
struct PPCInterfaceTarget: Equatable, Hashable, Sendable {
    let interface: String
    let useXPC: Bool
}

/// A discovered `PPCToolBox` host paired with the Settings interface on which it responded.
struct PPCHostEntry: Identifiable, Equatable, Hashable, Sendable {
    let host: PPCHost
    let interface: String

    var id: String { "\(interface)|\(host.id)" }
    var name: String { host.name }
    var zone: String { host.zone }
    var address: AppleTalkAddress { host.address }
    var addressString: String { host.addressString }
}

/// Aggregated result of scanning one or more Settings AppleTalk interfaces for `PPCToolBox` hosts.
struct PPCDiscoveryResult: Sendable {
    let hosts: [PPCHostEntry]
    let succeededCount: Int
    let errors: [String]
}

/// Flattened row in the Platinum Scripting Dictionary (`GetAETE`) multi-column Geneva table.
struct PPCDictionaryRow: Identifiable, Equatable {
    let id: String
    let suiteName: String
    let kind: String      // "Event", "Class", "Property", "Enum"
    let name: String
    let code: String      // e.g. "'fndr'/'rest'", "'cdis'", "'pnam'"
    let description: String
    let detailText: String
}

/// Entry recorded in the Program Linking Apple Event reply log.
struct PPCEventLogEntry: Identifiable, Equatable {
    let id = UUID()
    let timestamp: String
    let target: String
    let summary: String
    let reply: String
}

/// Finds programs on other Macs and sends them Apple events, for the Program Linking window.
@MainActor
final class PPCService {
    // MARK: - Transport & Discovery State

    @State var transportMode: Int32 = PPCTransportMode.appleTalk.rawValue
    @State var zone: String = "*"
    @State var eppcHost: String = ""
    @State var eppcPort: String = "\(PPCConstants.defaultEPPCPort)"

    // MARK: - Hosts & Linkable Applications

    @State var hosts: [PPCHostEntry] = []
    @State var manualEPPCHosts: [RemoteControlProgramLinkingEndpoint] = []
    @State var selectedHostIndex: Int32 = -1
    @State var selectedPortIndex: Int32 = -1
    @State var isDemoMode: Bool = false

    // MARK: - Authentication State

    @State var authMode: Int32 = 0 // 0 = Guest, 1 = Registered User
    @State var username: String = ""
    @State var password: String = ""

    // MARK: - Tabs, Custom Event & Dictionary State

    @State var selectedTabIndex: Int32 = 0 // 0 = Remote Actions, 1 = Scripting Dictionary
    @State var customEventClass: String = "core"
    @State var customEventID: String = "getd"
    @State var customDirectText: String = ""

    /// The Finder action that an alert asks about.
    var actionToConfirm: PPCRemoteAction = .restart
    @State var showConfirmModal: Bool = false

    @State var selectedSuiteIndex: Int32 = 0 // 0 = All Suites, 1..N = individual suite
    @State var dictionarySearchText: String = ""
    @State var selectedDictionaryRowIndex: Int32 = -1

    // MARK: - Operation Status & Log

    @State var isScanningHosts: Bool = false
    @State var isListingPorts: Bool = false
    @State var isSendingEvent: Bool = false
    @State var isFetchingDictionary: Bool = false
    @State var isSyncingClipboard: Bool = false
    @State var clipboardStatusText: String = "Ready"
    @State var statusMessage: String = "Click Scan Hosts to discover Macs with Program Linking enabled."
    @State var errorMessage: String = ""
    @State var eventLog: [PPCEventLogEntry] = []

    /// The Mac that the two lists below are from.
    private var listedTarget: String?
    @State private var listedPorts: [PortInfoRec] = []
    @State private var fetchedDictionaries: [AETEDictionary] = []

    /// Applications of the chosen Mac. Empty when they were listed for another one: an action must not go
    /// to this Mac with an application of the other.
    var ports: [PortInfoRec] {
        get { listedTarget == target ? listedPorts : [] }
        set {
            forgetApplications(ofOtherThan: target)
            listedPorts = newValue
        }
    }

    /// Scripting dictionaries of an application on the chosen Mac.
    var dictionaries: [AETEDictionary] {
        get { listedTarget == target ? fetchedDictionaries : [] }
        set {
            forgetApplications(ofOtherThan: target)
            fetchedDictionaries = newValue
        }
    }

    /// Identifies the Mac that is chosen now.
    private var target: String {
        guard activeTransportMode == .eppcTCP else { return selectedHost?.id ?? "" }
        let host = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(host):\(UInt16(eppcPort) ?? PPCConstants.defaultEPPCPort)"
    }

    private var activeTask: Task<Void, Never>?
    private var chooserScanTask: Task<Void, Never>?

    var activeTransportMode: PPCTransportMode {
        PPCTransportMode(rawValue: transportMode) ?? .appleTalk
    }

    var selectedHost: PPCHostEntry? {
        let idx = Int(selectedHostIndex)
        guard idx >= 0, idx < hosts.count else { return nil }
        return hosts[idx]
    }

    var selectedPort: PortInfoRec? {
        let idx = Int(selectedPortIndex)
        guard idx >= 0, idx < ports.count else { return nil }
        return ports[idx]
    }

    var currentAuth: PPCAuth {
        if authMode == 1 && !username.trimmingCharacters(in: .whitespaces).isEmpty {
            return .registeredUser(username: username.trimmingCharacters(in: .whitespaces), password: password)
        }
        return .guest
    }

    /// Suite filter combo items ("All Suites" + each decoded suite name).
    var suiteFilterItems: [String] {
        var items = ["All Suites"]
        for dict in dictionaries {
            for suite in dict.suites {
                items.append(suite.name.isEmpty ? "(unnamed)" : suite.name)
            }
        }
        return items
    }

    /// Flattened, suite-filtered, search-filtered rows for the Platinum Scripting Dictionary table.
    var dictionaryRows: [PPCDictionaryRow] {
        let allSuites = dictionaries.flatMap(\.suites)
        let suiteFilter: AETESuite? = {
            let idx = Int(selectedSuiteIndex)
            guard idx > 0, idx - 1 < allSuites.count else { return nil }
            return allSuites[idx - 1]
        }()
        let suitesToShow = suiteFilter.map { [$0] } ?? allSuites
        let needle = dictionarySearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var rows: [PPCDictionaryRow] = []
        for (sIdx, suite) in suitesToShow.enumerated() {
            for (eIdx, ev) in suite.events.enumerated() {
                var detailParts: [String] = [
                    "Event: \(ev.name) (\(ev.eventClass.quotedDescription)/\(ev.eventID.quotedDescription))"
                ]
                if !ev.description.isEmpty {
                    detailParts.append("Description: \(ev.description)")
                }
                if ev.directParameter.type != AEConstants.typeNull {
                    let opt = ev.directParameter.isOptional ? " (optional)" : ""
                    let list = ev.directParameter.isList ? " list" : ""
                    detailParts.append("Direct Parameter ('----'): \(ev.directParameter.type.quotedDescription)\(list)\(opt) — \(ev.directParameter.description)")
                }
                for param in ev.parameters {
                    let opt = param.isOptional ? " (optional)" : ""
                    detailParts.append("Parameter '\(param.name)' (\(param.keyword.quotedDescription)): \(param.type.quotedDescription)\(opt) — \(param.description)")
                }
                if ev.reply.type != AEConstants.typeNull {
                    detailParts.append("Reply: \(ev.reply.type.quotedDescription) — \(ev.reply.description)")
                }
                rows.append(PPCDictionaryRow(
                    id: "s\(sIdx)_e\(eIdx)_\(ev.eventClass)_\(ev.eventID)",
                    suiteName: suite.name,
                    kind: "Event",
                    name: ev.name,
                    code: "\(ev.eventClass.quotedDescription)/\(ev.eventID.quotedDescription)",
                    description: ev.description,
                    detailText: detailParts.joined(separator: "\n")
                ))
            }

            for (cIdx, cls) in suite.classes.enumerated() {
                var detailParts: [String] = [
                    "Class: \(cls.name) (\(cls.classID.quotedDescription))"
                ]
                if !cls.description.isEmpty {
                    detailParts.append("Description: \(cls.description)")
                }
                if !cls.properties.isEmpty {
                    let props = cls.properties.map { "\($0.name) (\($0.propertyID.quotedDescription): \($0.propertyClass.quotedDescription), \($0.isReadWrite ? "r/w" : "r/o"))" }
                    detailParts.append("Properties: " + props.joined(separator: ", "))
                }
                if !cls.elements.isEmpty {
                    let elems = cls.elements.map { e in
                        let forms = e.keyForms.map(\.quotedDescription).joined(separator: "/")
                        return "\(e.elementClass.quotedDescription) [\(forms)]"
                    }
                    detailParts.append("Elements: " + elems.joined(separator: ", "))
                }
                rows.append(PPCDictionaryRow(
                    id: "s\(sIdx)_c\(cIdx)_\(cls.classID)",
                    suiteName: suite.name,
                    kind: "Class",
                    name: cls.name,
                    code: cls.classID.quotedDescription,
                    description: cls.description,
                    detailText: detailParts.joined(separator: "\n")
                ))

                for (pIdx, prop) in cls.properties.enumerated() {
                    let rw = prop.isReadWrite ? "read/write" : "read-only"
                    rows.append(PPCDictionaryRow(
                        id: "s\(sIdx)_c\(cIdx)_p\(pIdx)_\(prop.propertyID)",
                        suiteName: suite.name,
                        kind: "Property",
                        name: "\(cls.name).\(prop.name)",
                        code: "\(prop.propertyID.quotedDescription) : \(prop.propertyClass.quotedDescription)",
                        description: prop.description,
                        detailText: "Property: \(cls.name).\(prop.name) (\(prop.propertyID.quotedDescription))\nType: \(prop.propertyClass.quotedDescription) (\(rw))\n\(prop.description)"
                    ))
                }
            }

            for (enIdx, en) in suite.enumerations.enumerated() {
                let vals = en.enumerators.map { "\($0.name) = \($0.enumeratorID.quotedDescription)" }.joined(separator: ", ")
                rows.append(PPCDictionaryRow(
                    id: "s\(sIdx)_en\(enIdx)_\(en.enumerationID)",
                    suiteName: suite.name,
                    kind: "Enum",
                    name: en.enumerationID.description,
                    code: en.enumerationID.quotedDescription,
                    description: vals,
                    detailText: "Enumeration: \(en.enumerationID.quotedDescription)\nValues:\n" + en.enumerators.map { "  \($0.name) (\($0.enumeratorID.quotedDescription)) — \($0.comment)" }.joined(separator: "\n")
                ))
            }
        }

        if needle.isEmpty { return rows }
        return rows.filter { row in
            row.name.lowercased().contains(needle)
                || row.code.lowercased().contains(needle)
                || row.kind.lowercased().contains(needle)
                || row.description.lowercased().contains(needle)
                || row.suiteName.lowercased().contains(needle)
        }
    }

    var selectedDictionaryRow: PPCDictionaryRow? {
        let rows = dictionaryRows
        let idx = Int(selectedDictionaryRowIndex)
        guard idx >= 0, idx < rows.count else { return nil }
        return rows[idx]
    }

    // MARK: - Live Network Operations

    func stop() {
        activeTask?.cancel()
        activeTask = nil
        chooserScanTask?.cancel()
        chooserScanTask = nil
        isScanningHosts = false
        isListingPorts = false
        isSendingEvent = false
        isFetchingDictionary = false
    }

    /// Add or update a manually entered Mac OS 9 `eppc://` TCP host (e.g. from Chooser → Remote Control → Add IP...).
    @discardableResult
    func addManualEPPCHost(host: String, port: UInt16 = PPCConstants.defaultEPPCPort) -> RemoteControlProgramLinkingEndpoint {
        let entry = RemoteControlProgramLinkingEndpoint.eppc(host: host, port: port)
        if let idx = manualEPPCHosts.firstIndex(where: { $0.id == entry.id }) {
            manualEPPCHosts[idx] = entry
        } else {
            manualEPPCHosts.append(entry)
        }
        return entry
    }

    /// Scan all configured Settings AppleTalk interfaces for `PPCToolBox` hosts to populate
    /// **Chooser → Remote Control** without disrupting an active Program Linking session
    private var chooserScanGeneration: UInt64 = 0
    private var scanHostsGeneration: UInt64 = 0
    private var listPortsGeneration: UInt64 = 0

    /// or auto-triggering `IPCListPorts`.
    func scanHostsForChooser(targets: [PPCInterfaceTarget], zone: String) {
        guard !isDemoMode else { return }
        guard !targets.isEmpty else { return }

        chooserScanTask?.cancel()
        chooserScanGeneration &+= 1
        let gen = chooserScanGeneration
        isScanningHosts = true
        let zoneCopy = zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : zone

        chooserScanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.chooserScanGeneration == gen {
                    self.isScanningHosts = false
                }
            }

            let result = await Self.discoverHosts(targets: targets, zone: zoneCopy)
            guard !Task.isCancelled, self.chooserScanGeneration == gen else { return }

            self.applyChooserScan(result.hosts)
        }
    }

    /// Takes over the hosts of a scan that the user did not ask for.
    ///
    /// The selected Mac stays selected, also when this scan missed it: NBP lookups are broadcast
    /// without confirmation, so one missing answer says little. Moving the selection would send
    /// Shut Down, and the password typed for this Mac, to another one.
    func applyChooserScan(_ found: [PPCHostEntry]) {
        guard let selected = selectedHost else {
            hosts = found
            selectedHostIndex = found.isEmpty ? -1 : 0
            return
        }
        hosts = found.contains { $0.id == selected.id } ? found : found + [selected]
        selectedHostIndex = Int32(hosts.firstIndex { $0.id == selected.id } ?? -1)
    }

    /// Deduplicate discovered `PPCToolBox` hosts across multiple Settings interfaces.
    ///
    /// Mirrors `NBPBrowseService`: if the same host (`name` + `net.node.socket`) is heard
    /// across two bridged interfaces, keep one entry and prefer direct `vmenet*` interfaces
    /// (which require no Helper daemon) over physical interfaces, then named zones over `"*"`.
    static func deduplicateHosts(_ entries: [PPCHostEntry]) -> [PPCHostEntry] {
        var byHostKey: [String: PPCHostEntry] = [:]
        for entry in entries {
            let key = "\(entry.name.lowercased())@\(entry.address.network).\(entry.address.node).\(entry.address.socket)"
            if let existing = byHostKey[key] {
                let entryIsVM = entry.interface.hasPrefix("vmenet")
                let existingIsVM = existing.interface.hasPrefix("vmenet")
                let preferNew = (entryIsVM && !existingIsVM)
                    || (entryIsVM == existingIsVM && existing.zone == "*" && entry.zone != "*")
                if preferNew {
                    byHostKey[key] = entry
                }
            } else {
                byHostKey[key] = entry
            }
        }
        return byHostKey.values.sorted { a, b in
            let cmp = a.name.localizedCaseInsensitiveCompare(b.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            if a.addressString != b.addressString { return a.addressString < b.addressString }
            return a.interface < b.interface
        }
    }

    /// Concurrently scan all configured Settings AppleTalk interfaces for `PPCToolBox` hosts,
    /// recording each discovered host's originating interface for subsequent sessions.
    static func discoverHosts(
        targets: [PPCInterfaceTarget],
        zone: String,
        timeout: Duration = .seconds(2.5)
    ) async -> PPCDiscoveryResult {
        let zoneCopy = zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : zone
        return await withTaskGroup(of: (entries: [PPCHostEntry], error: String?).self) { group in
            for (index, target) in targets.enumerated() {
                let replySocket = UInt8(0x93 &+ UInt8(index % 16))
                group.addTask {
                    do {
                        let found = try await Self.withConnection(
                            interface: target.interface,
                            useXPC: target.useXPC,
                            replySocket: replySocket,
                            setup: PPCClient.clientSetup(zone: zoneCopy)
                        ) { client in
                            try await PPCClient.discoverHosts(zone: zoneCopy, using: client, timeout: timeout)
                        }
                        let entries = found.map { PPCHostEntry(host: $0, interface: target.interface) }
                        return (entries, nil)
                    } catch is CancellationError {
                        return ([], nil)
                    } catch {
                        return ([], error.localizedDescription)
                    }
                }
            }

            var rawEntries: [PPCHostEntry] = []
            var succeededCount = 0
            var errors: [String] = []
            for await result in group {
                if let err = result.error {
                    errors.append(err)
                } else {
                    succeededCount += 1
                    rawEntries.append(contentsOf: result.entries)
                }
            }
            return PPCDiscoveryResult(
                hosts: Self.deduplicateHosts(rawEntries),
                succeededCount: succeededCount,
                errors: errors
            )
        }
    }

    func scanHosts(targets: [PPCInterfaceTarget]) {
        errorMessage = ""
        if activeTransportMode == .eppcTCP {
            let trimmedHost = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty else {
                errorMessage = "Enter a Mac OS 9 host or IP address for TCP/IP (eppc://)."
                return
            }
            listPorts { _ in false }
            return
        }

        guard !targets.isEmpty else {
            errorMessage = "No AppleTalk interfaces are enabled in Settings."
            statusMessage = "Enable one or more interfaces in Settings > Network."
            return
        }

        activeTask?.cancel()
        scanHostsGeneration &+= 1
        let gen = scanHostsGeneration
        isScanningHosts = true
        statusMessage = targets.count == 1
            ? "Scanning for Program Linking (PPCToolBox) hosts..."
            : "Scanning \(PlatinumForm.plural(targets.count, "Settings interface")) for Program Linking hosts..."

        let zoneCopy = zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : zone
        let helperByInterface = Dictionary(uniqueKeysWithValues: targets.map { ($0.interface, $0.useXPC) })

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.scanHostsGeneration == gen {
                    self.isScanningHosts = false
                }
            }

            let result = await Self.discoverHosts(targets: targets, zone: zoneCopy)
            guard !Task.isCancelled, self.scanHostsGeneration == gen else { return }

            if result.hosts.isEmpty && result.succeededCount == 0, let firstError = result.errors.first {
                self.errorMessage = firstError
                self.statusMessage = "Host scan failed."
                return
            }

            self.hosts = result.hosts
            if result.hosts.isEmpty {
                self.selectedHostIndex = -1
                self.ports = []
                self.selectedPortIndex = -1
                self.statusMessage = "No Program Linking hosts found in zone '\(zoneCopy)'."
            } else {
                self.selectedHostIndex = 0
                self.statusMessage = "Found \(PlatinumForm.plural(result.hosts.count, "host")) advertising PPCToolBox."
                self.listPorts { helperByInterface[$0] ?? false }
            }
        }
    }

    /// Clears the lists if they are from another Mac. The one chosen now may not answer, and an action must not go to
    /// it with a program of the other.
    private func forgetApplications(ofOtherThan target: String) {
        guard listedTarget != target else { return }
        listedTarget = target
        listedPorts = []
        selectedPortIndex = -1
        fetchedDictionaries = []
        selectedSuiteIndex = 0
        selectedDictionaryRowIndex = -1
    }

    /// Asks before an action of the Finder that can lose something on the Mac.
    func confirmAction(_ action: PPCRemoteAction) {
        actionToConfirm = action
        showConfirmModal = true
    }

    /// Name or address of the Mac that actions go to.
    var targetName: String {
        activeTransportMode == .eppcTCP
            ? eppcHost.trimmingCharacters(in: .whitespacesAndNewlines) : selectedHost?.name ?? ""
    }

    func listPorts(useHelper: (String) -> Bool) {
        errorMessage = ""
        activeTask?.cancel()
        listPortsGeneration &+= 1
        let gen = listPortsGeneration
        isListingPorts = true

        let mode = activeTransportMode
        let targetHost = selectedHost
        let eppcHostVal = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let eppcPortVal = UInt16(eppcPort) ?? PPCConstants.defaultEPPCPort

        if mode != .eppcTCP && targetHost == nil {
            isListingPorts = false
            errorMessage = "Select a Program Linking host first."
            return
        }

        let targetUseXPC = targetHost.map { useHelper($0.interface) } ?? false
        forgetApplications(ofOtherThan: target)

        statusMessage = mode == .eppcTCP
            ? "Listing applications on eppc://\(eppcHostVal):\(eppcPortVal)..."
            : "Listing linkable applications on \(targetHost!.name)..."

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.listPortsGeneration == gen {
                    self.isListingPorts = false
                }
            }
            do {
                let listed: [PortInfoRec]
                if mode == .eppcTCP {
                    listed = try await PlatformBridge.listEPPCPorts(host: eppcHostVal, port: eppcPortVal)
                } else {
                    guard let targetHost else { throw PPCError.protocolError("No host selected") }
                    listed = try await Self.withConnection(
                        interface: targetHost.interface,
                        useXPC: targetUseXPC,
                        replySocket: 0x94
                    ) { client in
                        try await PPCClient.listPorts(on: targetHost.address, over: client.io, localSocket: client.socket)
                    }
                }

                guard !Task.isCancelled, self.listPortsGeneration == gen else { return }
                // The user may have chosen another Mac meanwhile.
                self.listedPorts = listed
                self.selectedPortIndex = listed.isEmpty ? -1 : 0
                if let first = listed.first, first.authRequired && self.authMode == 0 {
                    self.authMode = 1
                }
                self.statusMessage = listed.isEmpty
                    ? "No linkable applications advertised."
                    : "Listed \(PlatinumForm.plural(listed.count, "linkable application"))."
            } catch is CancellationError {
                return
            } catch {
                guard self.listPortsGeneration == gen else { return }
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Could not list linkable applications."
            }
        }
    }

    func runAction(
        _ action: PPCRemoteAction,
        useHelper: (String) -> Bool
    ) {
        let targetPort: PPCPortRec
        if action.targetsFinder {
            if let finder = PPCClient.matchPort(named: "Finder", in: ports) {
                targetPort = finder
            } else {
                // Mac OS 9.2.2 registers Finder with ppcByString "MACSep01" (`04-ppc-eppc.md` §2.2).
                targetPort = PPCPortRec(name: "Finder", kind: .string("MACSep01"))
            }
        } else if let selected = selectedPort {
            targetPort = selected.port
        } else {
            errorMessage = "Select an application to target."
            return
        }
        sendAppleEvent(
            action.makeAppleEvent(),
            to: targetPort,
            label: action.rawValue,
            useHelper: useHelper
        )
    }

    func sendCustomEvent(useHelper: (String) -> Bool) {
        guard let cls = AEFourCC(macRoman: customEventClass) else {
            errorMessage = "Event Class must be exactly 4 MacRoman characters."
            return
        }
        guard let eid = AEFourCC(macRoman: customEventID) else {
            errorMessage = "Event ID must be exactly 4 MacRoman characters."
            return
        }
        let targetPort = selectedPort?.port
            ?? PPCClient.matchPort(named: "Finder", in: ports)
            ?? PPCPortRec(name: "Finder", kind: .string("MACSep01"))
        var params: [AERecordField] = []
        let trimmedText = customDirectText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedText.isEmpty {
            params.append(AERecordField(keyword: AEConstants.keyDirectObject, value: .text(trimmedText)))
        }
        let ev = PPCToolbox.AppleEvent(eventClass: cls, eventID: eid, parameters: params)
        sendAppleEvent(
            ev,
            to: targetPort,
            label: "\(cls.quotedDescription)/\(eid.quotedDescription)",
            useHelper: useHelper
        )
    }

    // MARK: - Bidirectional Clipboard Sync (Standard Additions 'Jons'/'gClp' & 'pClp')

    /// Pulls the remote Classic Mac's clipboard over Program Linking (EtherTalk PPC or `eppc://`)
    /// and writes the converted UTF-8 text and/or PNG image to the host clipboard.
    func pullClipboard(
        useHelper: (String) -> Bool,
        onComplete: (@MainActor (Result<MacClipboardContent, any Error>) -> Void)? = nil
    ) {
        let mode = activeTransportMode
        let host = selectedHost
        let eppcHostVal = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let eppcPortVal = UInt16(eppcPort) ?? PPCConstants.defaultEPPCPort
        let targetPort = selectedPort?.port
            ?? PPCClient.matchPort(named: "Finder", in: ports)
            ?? PPCPortRec(name: "Finder", kind: .string("MACSep01"))
        let auth = currentAuth

        if isDemoMode {
            let demoText = "Copied from \(host?.name ?? "Power Mac G4") via Program Linking"
            let content = MacClipboardContent(text: demoText)
            PlatformBridge.copyToClipboard(demoText)
            clipboardStatusText = "Pulled \(content.summaryDescription)"
            statusMessage = clipboardStatusText
            appendLog(
                target: "\(targetPort.name) @ \(host?.name ?? eppcHostVal)",
                summary: "Get Clipboard ('Jons'/'gClp')",
                reply: "OK — \(content.summaryDescription)"
            )
            onComplete?(.success(content))
            return
        }

        if mode != .eppcTCP && host == nil {
            errorMessage = "Select a Program Linking host first."
            clipboardStatusText = errorMessage
            return
        }
        if mode == .eppcTCP && eppcHostVal.isEmpty {
            errorMessage = "Enter an eppc:// host or IP address first."
            clipboardStatusText = errorMessage
            return
        }

        errorMessage = ""
        isSyncingClipboard = true
        clipboardStatusText = "Pulling clipboard..."
        statusMessage = "Pulling clipboard from \(targetPort.name)..."
        let hostUseXPC = host.map { useHelper($0.interface) } ?? false

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isSyncingClipboard = false }
            do {
                let content: MacClipboardContent
                let targetLabel: String
                if mode == .eppcTCP {
                    targetLabel = "\(targetPort.name) @ \(eppcHostVal)"
                    content = try await PlatformBridge.pullEPPCClipboard(
                        host: eppcHostVal,
                        port: eppcPortVal,
                        targetPort: targetPort,
                        auth: auth
                    )
                } else {
                    guard let host else { throw PPCError.protocolError("No Program Linking host selected.") }
                    targetLabel = "\(targetPort.name) @ \(host.name)"
                    content = try await Self.pullAppleTalkClipboard(
                        host: host,
                        targetPort: targetPort,
                        auth: auth,
                        useXPC: hostUseXPC
                    )
                }

                if content.isEmpty {
                    self.clipboardStatusText = "Remote clipboard is empty"
                } else {
                    self.clipboardStatusText = await PlatformBridge.writeClipboardContent(content)
                }
                self.statusMessage = self.clipboardStatusText
                self.appendLog(
                    target: targetLabel,
                    summary: "Get Clipboard ('Jons'/'gClp')",
                    reply: "OK — \(content.summaryDescription)"
                )
                onComplete?(.success(content))
            } catch {
                self.errorMessage = error.localizedDescription
                self.clipboardStatusText = "Pull failed: \(error.localizedDescription)"
                self.statusMessage = "Could not pull clipboard."
                onComplete?(.failure(error))
            }
        }
    }

    /// Pushes the host clipboard (or `overrideContent`) to the remote Classic Mac over Program
    /// Linking (`'Jons'`/`'pClp'`, converting UTF-8→MacRoman/CR and PNG→PICT v2).
    func pushClipboard(
        overrideContent: MacClipboardContent? = nil,
        useHelper: (String) -> Bool,
        onComplete: (@MainActor (Result<MacClipboardContent, any Error>) -> Void)? = nil
    ) {
        guard let content = overrideContent ?? PlatformBridge.readClipboardContent(), !content.isEmpty else {
            clipboardStatusText = "Host clipboard is empty"
            statusMessage = clipboardStatusText
            return
        }

        let mode = activeTransportMode
        let host = selectedHost
        let eppcHostVal = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let eppcPortVal = UInt16(eppcPort) ?? PPCConstants.defaultEPPCPort
        let targetPort = selectedPort?.port
            ?? PPCClient.matchPort(named: "Finder", in: ports)
            ?? PPCPortRec(name: "Finder", kind: .string("MACSep01"))
        let auth = currentAuth

        if isDemoMode {
            clipboardStatusText = "Pushed \(content.summaryDescription)"
            statusMessage = clipboardStatusText
            appendLog(
                target: "\(targetPort.name) @ \(host?.name ?? eppcHostVal)",
                summary: "Set Clipboard ('Jons'/'pClp')",
                reply: "OK — \(content.summaryDescription)"
            )
            onComplete?(.success(content))
            return
        }

        if mode != .eppcTCP && host == nil {
            errorMessage = "Select a Program Linking host first."
            clipboardStatusText = errorMessage
            return
        }
        if mode == .eppcTCP && eppcHostVal.isEmpty {
            errorMessage = "Enter an eppc:// host or IP address first."
            clipboardStatusText = errorMessage
            return
        }

        errorMessage = ""
        isSyncingClipboard = true
        clipboardStatusText = "Pushing clipboard..."
        statusMessage = "Pushing clipboard to \(targetPort.name)..."
        let hostUseXPC = host.map { useHelper($0.interface) } ?? false

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isSyncingClipboard = false }
            do {
                let targetLabel: String
                if mode == .eppcTCP {
                    targetLabel = "\(targetPort.name) @ \(eppcHostVal)"
                    try await PlatformBridge.pushEPPCClipboard(
                        host: eppcHostVal,
                        port: eppcPortVal,
                        targetPort: targetPort,
                        auth: auth,
                        content: content
                    )
                } else {
                    guard let host else { throw PPCError.protocolError("No Program Linking host selected.") }
                    targetLabel = "\(targetPort.name) @ \(host.name)"
                    try await Self.pushAppleTalkClipboard(
                        content,
                        to: host,
                        targetPort: targetPort,
                        auth: auth,
                        useXPC: hostUseXPC
                    )
                }

                self.clipboardStatusText = "Pushed \(content.summaryDescription)"
                self.statusMessage = self.clipboardStatusText
                self.appendLog(
                    target: targetLabel,
                    summary: "Set Clipboard ('Jons'/'pClp')",
                    reply: "OK — \(content.summaryDescription)"
                )
                onComplete?(.success(content))
            } catch {
                self.errorMessage = error.localizedDescription
                self.clipboardStatusText = "Push failed: \(error.localizedDescription)"
                self.statusMessage = "Could not push clipboard."
                onComplete?(.failure(error))
            }
        }
    }

    /// Reusable non-UI helper pulling clipboard from a specific AppleTalk `PPCHostEntry`
    /// (called by `PPCService`, `AppState+Clipboard`, and future Network Map actions).
    nonisolated static func pullAppleTalkClipboard(
        host: PPCHostEntry,
        targetPort: PPCPortRec? = nil,
        portName: String = "Finder",
        auth: PPCAuth = .guest,
        useXPC: Bool = false
    ) async throws -> MacClipboardContent {
        return try await withSession(
            with: host,
            port: targetPort,
            portName: portName,
            auth: auth,
            useXPC: useXPC,
            replySocket: 0x97
        ) { session in
            try await session.getClipboard()
        }
    }

    /// Reusable non-UI helper pushing clipboard to a specific AppleTalk `PPCHostEntry`.
    nonisolated static func pushAppleTalkClipboard(
        _ content: MacClipboardContent,
        to host: PPCHostEntry,
        targetPort: PPCPortRec? = nil,
        portName: String = "Finder",
        auth: PPCAuth = .guest,
        useXPC: Bool = false
    ) async throws {
        try await withSession(
            with: host,
            port: targetPort,
            portName: portName,
            auth: auth,
            useXPC: useXPC,
            replySocket: 0x98
        ) { session in
            try await session.setClipboard(content)
        }
    }

    func fetchDictionary(useHelper: (String) -> Bool) {
        guard let targetPort = selectedPort?.port else {
            errorMessage = "Select a linkable application first."
            return
        }
        errorMessage = ""
        activeTask?.cancel()
        isFetchingDictionary = true
        statusMessage = "Fetching scripting dictionary ('ascr'/'gdte') from \(targetPort.name)..."

        let mode = activeTransportMode
        let host = selectedHost
        let hostUseXPC = host.map { useHelper($0.interface) } ?? false
        let eppcHostVal = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let eppcPortVal = UInt16(eppcPort) ?? PPCConstants.defaultEPPCPort
        let auth = currentAuth
        let target = target

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isFetchingDictionary = false }
            do {
                let dicts: [AETEDictionary]
                if mode == .eppcTCP {
                    dicts = try await PlatformBridge.fetchEPPCAETEDictionaries(
                        host: eppcHostVal,
                        port: eppcPortVal,
                        targetPort: targetPort,
                        auth: auth
                    )
                } else {
                    guard let host else { throw PPCError.protocolError("No host selected") }
                    dicts = try await Self.withSession(
                        with: host,
                        port: targetPort,
                        auth: auth,
                        useXPC: hostUseXPC,
                        replySocket: 0x95
                    ) { session in
                        try await session.fetchDictionary()
                    }
                }

                guard self.listedTarget == target else { return }
                self.fetchedDictionaries = dicts
                self.selectedSuiteIndex = 0
                self.selectedDictionaryRowIndex = dicts.isEmpty ? -1 : 0
                self.selectedTabIndex = 1
                let suiteCount = dicts.reduce(0) { $0 + $1.suites.count }
                let eventCount = dicts.reduce(0) { $0 + $1.totalEventCount }
                self.statusMessage = "Loaded '\(targetPort.name)' dictionary: \(PlatinumForm.plural(suiteCount, "suite")), \(PlatinumForm.plural(eventCount, "event"))."
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Could not fetch dictionary from \(targetPort.name)."
            }
        }
    }

    private func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent,
        to targetPort: PPCPortRec,
        label: String,
        useHelper: (String) -> Bool
    ) {
        errorMessage = ""
        activeTask?.cancel()
        isSendingEvent = true
        statusMessage = "Sending \(label) to \(targetPort.name)..."

        let mode = activeTransportMode
        let host = selectedHost
        let hostUseXPC = host.map { useHelper($0.interface) } ?? false
        let eppcHostVal = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let eppcPortVal = UInt16(eppcPort) ?? PPCConstants.defaultEPPCPort
        let auth = currentAuth

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isSendingEvent = false }
            do {
                let reply: PPCToolbox.AppleEvent?
                let targetLabel: String
                if mode == .eppcTCP {
                    targetLabel = "\(targetPort.name) @ \(eppcHostVal)"
                    reply = try await PlatformBridge.sendEPPCAppleEvent(
                        host: eppcHostVal,
                        port: eppcPortVal,
                        targetPort: targetPort,
                        auth: auth,
                        event: event
                    )
                } else {
                    guard let host else { throw PPCError.protocolError("Select a Program Linking host first.") }
                    targetLabel = "\(targetPort.name) @ \(host.name)"
                    reply = try await Self.withSession(
                        with: host,
                        port: targetPort,
                        auth: auth,
                        useXPC: hostUseXPC,
                        replySocket: 0x96
                    ) { session in
                        try await session.sendAppleEvent(event, expectReply: true, throwOnReplyError: false)
                    }
                }

                let replyText: String
                if let reply {
                    if let errn = reply.errorNumber, errn != 0 {
                        let msg = reply.errorString.map { " (\($0))" } ?? ""
                        replyText = "Error \(errn)\(msg)"
                    } else if let direct = reply.directObject {
                        replyText = "OK — \(direct.displayString)"
                    } else {
                        replyText = "OK (\(reply.eventClass.quotedDescription)/\(reply.eventID.quotedDescription))"
                    }
                } else {
                    replyText = "Sent (no reply)"
                }

                self.appendLog(target: targetLabel, summary: "\(label) (\(event.eventClass.quotedDescription)/\(event.eventID.quotedDescription))", reply: replyText)
                self.statusMessage = "\(label) -> \(replyText)"
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Apple Event failed."
            }
        }
    }

    func appendLog(target: String, summary: String, reply: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let ts = formatter.string(from: Date())
        eventLog.insert(PPCEventLogEntry(timestamp: ts, target: target, summary: summary, reply: reply), at: 0)
        if eventLog.count > 100 {
            eventLog.removeLast(eventLog.count - 100)
        }
    }

    /// Opens the AppleTalk network of `interface`, and has closed it when `body` returns or throws.
    private nonisolated static func withConnection<Result: Sendable>(
        interface: String,
        useXPC: Bool,
        replySocket: UInt8,
        setup: AppleTalkClientSetup = AppleTalkClientSetup(),
        _ body: @Sendable (AppleTalkClient) async throws -> Result
    ) async throws -> Result {
        let client = try await PlatformBridge.openPPCClient(
            interface: interface,
            useXPC: useXPC,
            replySocket: replySocket,
            setup: setup
        )
        return try await withCleanup({ await client.io.close() }) { try await body(client) }
    }

    /// Links to a program, and has ended the session and closed the connection when `body` returns or throws.
    ///
    /// - Parameters:
    ///   - port: The program. Without one, `portName` is looked for on the host.
    private nonisolated static func withSession<Result: Sendable>(
        with host: PPCHostEntry,
        port: PPCPortRec?,
        portName: String = "Finder",
        auth: PPCAuth,
        useXPC: Bool,
        replySocket: UInt8,
        _ body: @Sendable (PPCSession) async throws -> Result
    ) async throws -> Result {
        try await withConnection(
            interface: host.interface,
            useXPC: useXPC,
            replySocket: replySocket
        ) { client in
            let io = client.io, localAddr = client.address
            let resolvedPort: PPCPortRec
            if let port {
                resolvedPort = port
            } else {
                resolvedPort = await PPCClient.resolveTargetPort(
                    named: portName,
                    on: host.address,
                    over: io,
                    localSocket: localAddr.socket
                )
            }
            let session = try await PPCClient.connect(
                to: host.address,
                port: resolvedPort,
                auth: auth,
                over: io,
                localSocket: localAddr.socket
            )
            return try await withCleanup({ await session.end() }) { try await body(session) }
        }
    }
}
