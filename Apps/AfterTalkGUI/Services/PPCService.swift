// PPCService.swift
// AfterTalkGUI
//
// Program Linking / PPC Toolbox service driving `ProgramLinkingScreen`:
// - Discovers `PPCToolBox` hosts over EtherTalk / LToUDP / AURP or connects via Mac OS 9 `eppc://`
// - Lists running linkable applications (`IPCListPorts`)
// - Sends built-in remote actions (Restart, Shut Down, Sleep, Empty Trash, Open App, Quit App)
//   and custom 4CC Apple Events with Guest or Users & Groups authentication
// - Fetches and flattens live `GetAETE` (`'ascr'` / `'gdte'`) scripting dictionaries

import Foundation
import SwiftImGui
import AFPSession
import AppleTalkCore
import AFPProtocol
import PPCToolbox
import Shared

/// Transport mode selectable in the Program Linking window.
enum PPCTransportMode: Int32, CaseIterable {
    case etherTalk = 0
    case ltoUDP = 1
    case aurp = 2
    case eppcTCP = 3

    var label: String {
        switch self {
        case .etherTalk: return "EtherTalk"
        case .ltoUDP: return "LToUDP"
        case .aurp: return "AURP"
        case .eppcTCP: return "TCP (eppc://)"
        }
    }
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

@MainActor
final class PPCService {
    // MARK: - Transport & Discovery State

    @State var transportMode: Int32 = PPCTransportMode.etherTalk.rawValue
    @State var selectedInterface: String = ""
    @State var zone: String = "*"
    @State var ltoUDPGroup: String = LToUDPConstants.defaultMulticastGroup
    @State var ltoUDPPort: String = "\(LToUDPConstants.defaultPort)"
    @State var aurpPeer: String = ""
    @State var eppcHost: String = ""
    @State var eppcPort: String = "\(PPCConstants.defaultEPPCPort)"

    // MARK: - Hosts & Linkable Applications

    @State var hosts: [PPCHost] = []
    @State var selectedHostIndex: Int32 = -1
    @State var ports: [PortInfoRec] = []
    @State var selectedPortIndex: Int32 = -1

    // MARK: - Authentication State

    @State var authMode: Int32 = 0 // 0 = Guest, 1 = Registered User
    @State var username: String = ""
    @State var password: String = ""

    // MARK: - Tabs, Custom Event & Dictionary State

    @State var selectedTabIndex: Int32 = 0 // 0 = Remote Actions, 1 = Scripting Dictionary
    @State var customEventClass: String = "core"
    @State var customEventID: String = "getd"
    @State var customDirectText: String = ""

    @State var dictionaries: [AETEDictionary] = []
    @State var selectedSuiteIndex: Int32 = 0 // 0 = All Suites, 1..N = individual suite
    @State var dictionarySearchText: String = ""
    @State var selectedDictionaryRowIndex: Int32 = -1

    // MARK: - Operation Status & Log

    @State var isScanningHosts: Bool = false
    @State var isListingPorts: Bool = false
    @State var isSendingEvent: Bool = false
    @State var isFetchingDictionary: Bool = false
    @State var statusMessage: String = "Click Scan Hosts to discover Macs with Program Linking enabled."
    @State var errorMessage: String = ""
    @State var eventLog: [PPCEventLogEntry] = []

    private var activeTask: Task<Void, Never>?

    var activeTransportMode: PPCTransportMode {
        PPCTransportMode(rawValue: transportMode) ?? .etherTalk
    }

    var selectedHost: PPCHost? {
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
                items.append(suite.name)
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
        isScanningHosts = false
        isListingPorts = false
        isSendingEvent = false
        isFetchingDictionary = false
    }

    func scanHosts(interface: String, availableInterfaces: [String], useXPC: Bool) {
        errorMessage = ""
        if activeTransportMode == .eppcTCP {
            let trimmedHost = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHost.isEmpty else {
                errorMessage = "Enter a Mac OS 9 host or IP address for TCP (eppc://)."
                return
            }
            listPorts(interface: interface, availableInterfaces: availableInterfaces, useXPC: useXPC)
            return
        }

        activeTask?.cancel()
        isScanningHosts = true
        statusMessage = "Scanning for Program Linking (PPCToolBox) hosts..."

        let zoneCopy = zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : zone
        let mode = activeTransportMode
        let group = ltoUDPGroup
        let ltoPort = UInt16(ltoUDPPort) ?? LToUDPConstants.defaultPort
        let aurpSpec = aurpPeer

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isScanningHosts = false }
            do {
                let replySocket: UInt8 = 0x93
                let (io, localAddr) = try await self.openIO(
                    mode: mode,
                    interface: interface,
                    availableInterfaces: availableInterfaces,
                    useXPC: useXPC,
                    ltoGroup: group,
                    ltoPort: ltoPort,
                    aurpSpec: aurpSpec,
                    replySocket: replySocket
                )
                defer { Task { await io.close() } }

                let discovered = try await PPCClient.discoverHosts(
                    io: io,
                    localAddress: localAddr,
                    replySocket: replySocket,
                    zone: zoneCopy,
                    timeout: .seconds(2.5)
                )
                self.hosts = discovered
                if discovered.isEmpty {
                    self.selectedHostIndex = -1
                    self.ports = []
                    self.selectedPortIndex = -1
                    self.statusMessage = "No Program Linking hosts found in zone '\(zoneCopy)'."
                } else {
                    self.selectedHostIndex = 0
                    self.statusMessage = "Found \(PlatinumForm.plural(discovered.count, "host")) advertising PPCToolBox."
                    self.listPorts(interface: interface, availableInterfaces: availableInterfaces, useXPC: useXPC)
                }
            } catch is CancellationError {
                return
            } catch {
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Host scan failed."
            }
        }
    }

    func listPorts(interface: String, availableInterfaces: [String], useXPC: Bool) {
        errorMessage = ""
        activeTask?.cancel()
        isListingPorts = true

        let mode = activeTransportMode
        let targetHost = selectedHost
        let eppcHostVal = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let eppcPortVal = UInt16(eppcPort) ?? PPCConstants.defaultEPPCPort
        let group = ltoUDPGroup
        let ltoPort = UInt16(ltoUDPPort) ?? LToUDPConstants.defaultPort
        let aurpSpec = aurpPeer

        if mode != .eppcTCP && targetHost == nil {
            isListingPorts = false
            errorMessage = "Select a Program Linking host first."
            return
        }

        statusMessage = mode == .eppcTCP
            ? "Listing applications on eppc://\(eppcHostVal):\(eppcPortVal)..."
            : "Listing linkable applications on \(targetHost!.name)..."

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isListingPorts = false }
            do {
                let listed: [PortInfoRec]
                if mode == .eppcTCP {
                    let client = try await EPPCClient.connect(host: eppcHostVal, port: eppcPortVal)
                    defer { Task { await client.close() } }
                    listed = try await client.listPorts()
                } else {
                    let replySocket: UInt8 = 0x94
                    let (io, _) = try await self.openIO(
                        mode: mode,
                        interface: interface,
                        availableInterfaces: availableInterfaces,
                        useXPC: useXPC,
                        ltoGroup: group,
                        ltoPort: ltoPort,
                        aurpSpec: aurpSpec,
                        replySocket: replySocket
                    )
                    defer { Task { await io.close() } }
                    listed = try await PPCClient.listPorts(on: targetHost!.address, over: io, localSocket: replySocket)
                }

                self.ports = listed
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
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Failed to list linkable applications."
            }
        }
    }

    func runAction(
        _ action: PPCRemoteAction,
        interface: String,
        availableInterfaces: [String],
        useXPC: Bool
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
            interface: interface,
            availableInterfaces: availableInterfaces,
            useXPC: useXPC
        )
    }

    func sendCustomEvent(interface: String, availableInterfaces: [String], useXPC: Bool) {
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
            interface: interface,
            availableInterfaces: availableInterfaces,
            useXPC: useXPC
        )
    }

    func fetchDictionary(interface: String, availableInterfaces: [String], useXPC: Bool) {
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
        let eppcHostVal = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let eppcPortVal = UInt16(eppcPort) ?? PPCConstants.defaultEPPCPort
        let auth = currentAuth
        let group = ltoUDPGroup
        let ltoPort = UInt16(ltoUDPPort) ?? LToUDPConstants.defaultPort
        let aurpSpec = aurpPeer

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isFetchingDictionary = false }
            do {
                let dicts: [AETEDictionary]
                if mode == .eppcTCP {
                    let client = try await EPPCClient.connect(host: eppcHostVal, port: eppcPortVal)
                    defer { Task { await client.close() } }
                    try await client.startSession(targetPort: targetPort, auth: auth)
                    guard let reply = try await client.sendAppleEvent(.getAETE(), expectReply: true) else {
                        dicts = []
                        self.dictionaries = dicts
                        return
                    }
                    if let errn = reply.errorNumber, errn != 0 {
                        throw PPCError.appleEventError(code: errn, message: reply.errorString)
                    }
                    dicts = try AETEDecoder.decodeFromReply(reply)
                } else {
                    guard let host else { throw PPCError.protocolError("No host selected") }
                    let replySocket: UInt8 = 0x95
                    let (io, _) = try await self.openIO(
                        mode: mode,
                        interface: interface,
                        availableInterfaces: availableInterfaces,
                        useXPC: useXPC,
                        ltoGroup: group,
                        ltoPort: ltoPort,
                        aurpSpec: aurpSpec,
                        replySocket: replySocket
                    )
                    defer { Task { await io.close() } }
                    let session = try await PPCClient.connect(
                        to: host.address,
                        port: targetPort,
                        auth: auth,
                        over: io,
                        localSocket: replySocket
                    )
                    defer { Task { await session.end() } }
                    dicts = try await session.fetchDictionary()
                }

                self.dictionaries = dicts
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
                self.statusMessage = "Failed to fetch dictionary from \(targetPort.name)."
            }
        }
    }

    private func sendAppleEvent(
        _ event: PPCToolbox.AppleEvent,
        to targetPort: PPCPortRec,
        label: String,
        interface: String,
        availableInterfaces: [String],
        useXPC: Bool
    ) {
        errorMessage = ""
        activeTask?.cancel()
        isSendingEvent = true
        statusMessage = "Sending \(label) to \(targetPort.name)..."

        let mode = activeTransportMode
        let host = selectedHost
        let eppcHostVal = eppcHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let eppcPortVal = UInt16(eppcPort) ?? PPCConstants.defaultEPPCPort
        let auth = currentAuth
        let group = ltoUDPGroup
        let ltoPort = UInt16(ltoUDPPort) ?? LToUDPConstants.defaultPort
        let aurpSpec = aurpPeer

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isSendingEvent = false }
            do {
                let reply: PPCToolbox.AppleEvent?
                let targetLabel: String
                if mode == .eppcTCP {
                    targetLabel = "\(targetPort.name) @ \(eppcHostVal)"
                    let client = try await EPPCClient.connect(host: eppcHostVal, port: eppcPortVal)
                    defer { Task { await client.close() } }
                    try await client.startSession(targetPort: targetPort, auth: auth)
                    reply = try await client.sendAppleEvent(event, expectReply: true)
                } else {
                    guard let host else { throw PPCError.protocolError("Select a Program Linking host first.") }
                    targetLabel = "\(targetPort.name) @ \(host.name)"
                    let replySocket: UInt8 = 0x96
                    let (io, _) = try await self.openIO(
                        mode: mode,
                        interface: interface,
                        availableInterfaces: availableInterfaces,
                        useXPC: useXPC,
                        ltoGroup: group,
                        ltoPort: ltoPort,
                        aurpSpec: aurpSpec,
                        replySocket: replySocket
                    )
                    defer { Task { await io.close() } }
                    let session = try await PPCClient.connect(
                        to: host.address,
                        port: targetPort,
                        auth: auth,
                        over: io,
                        localSocket: replySocket
                    )
                    defer { Task { await session.end() } }
                    reply = try await session.sendAppleEvent(event, expectReply: true, throwOnReplyError: false)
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

    private func openIO(
        mode: PPCTransportMode,
        interface: String,
        availableInterfaces: [String],
        useXPC: Bool,
        ltoGroup: String,
        ltoPort: UInt16,
        aurpSpec: String,
        replySocket: UInt8
    ) async throws -> (any AppleTalkDatagramIO, AppleTalkAddress) {
        let transport: NetworkTransport
        switch mode {
        case .ltoUDP:
            transport = .ltoUDP(group: ltoGroup, port: ltoPort)
        case .aurp:
            guard let parsed = AURPConstants.parseSpec(aurpSpec) else {
                throw PPCError.protocolError("Enter an AURP peer host[:port].")
            }
            transport = .aurp(peerHost: parsed.peerHost, peerPort: parsed.peerPort, localPort: AURPConstants.defaultPort)
        case .etherTalk, .eppcTCP:
            let valid = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
            let chosen = (!interface.isEmpty && valid.contains(interface)) ? interface : (valid.first ?? "")
            guard !chosen.isEmpty else {
                throw PPCError.protocolError("No active Ethernet interface is available.")
            }
            transport = .etherTalk(interface: chosen)
        }

        let runtimeMode: RuntimeMode
        #if os(macOS)
        runtimeMode = useXPC ? .xpc : .standalone
        #else
        _ = useXPC
        runtimeMode = .standalone
        #endif
        let opened = try await AppleTalkDatagramOpener.open(
            transport: transport,
            mode: runtimeMode,
            replySocket: replySocket,
            promiscuous: true
        )
        let io = opened.io
        let localAddr: AppleTalkAddress
        if let selfAddr = io as? any AppleTalkSelfAddressingIO,
           let acquired = await selfAddr.acquiredLocalAddress() {
            localAddr = AppleTalkAddress(network: acquired.network, node: acquired.node, socket: replySocket)
        } else {
            let net: UInt16 = 65280
            let node = UInt8.random(in: 1...253)
            try await io.setLocalAddress(network: net, node: node)
            localAddr = AppleTalkAddress(network: net, node: node, socket: replySocket)
        }
        return (io, localAddr)
    }
}
