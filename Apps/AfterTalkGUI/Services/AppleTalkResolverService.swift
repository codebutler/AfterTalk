// AppleTalkResolverService.swift
// AfterTalkGUI
//
// In-app AppleTalk network utilities:
// - NBP service lookup (`aft talk discover`: object/type/zone filter + continuous watch)
// - NBP name + AARP MAC resolution (`aft talk resolve`)
// Tracks interface by BSD name and routes both tabs through AfterTalk Helper when needed.

import Foundation
import AppleTalkCore
import AFPProtocol
import SwiftImGui

struct NBPLookupEntry: Identifiable, Equatable {
    let id: String
    let object: String
    let type: String
    let zone: String
    let network: UInt16
    let node: UInt8
    let socket: UInt8

    var addressString: String { "\(network).\(node).\(socket)" }
    var displayLine: String { "\(object):\(type)@\(zone)  —  \(addressString)" }
}

@MainActor
final class AppleTalkResolverService {
    @State var selectedTabIndex: Int32 = 0

    // MARK: - NBP Lookup (`aft talk discover`) State

    @State var lookupObject: String = "="
    @State var lookupType: String = "AFPServer"
    @State var lookupZone: String = "*"
    @State var lookupWatch: Bool = false
    @State var isLookingUp: Bool = false
    @State var lookupResults: [NBPLookupEntry] = []
    @State var selectedLookupIndex: Int32 = -1
    @State var lookupStatus: String = ""
    @State var lookupError: String = ""

    private var lookupTask: Task<Void, Never>?

    // MARK: - Resolve Address (NBP + AARP) State

    @State var target: String = ""
    @State var selectedInterface: String = ""
    @State var isResolving: Bool = false
    @State var resolvedAddress: String = ""
    @State var resolvedMAC: String = ""
    @State var outputLines: [String] = []
    @State var errorMessage: String = ""

    private var resolveTask: Task<Void, Never>?

    // MARK: - NBP Lookup (`aft talk discover`)

    func startLookup(availableInterfaces: [String], useXPC: Bool) {
        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let iface: String
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            iface = selectedInterface
        } else if let first = validInterfaces.first {
            iface = first
            selectedInterface = first
        } else {
            lookupError = "No active network interface is available."
            return
        }

        let obj = lookupObject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "=" : lookupObject.trimmingCharacters(in: .whitespacesAndNewlines)
        let type = lookupType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "AFPServer" : lookupType.trimmingCharacters(in: .whitespacesAndNewlines)
        let zone = lookupZone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "*" : lookupZone.trimmingCharacters(in: .whitespacesAndNewlines)
        let ifaceLabel = NetworkInterfaceDisplay.shortLabel(for: iface)

        lookupTask?.cancel()
        isLookingUp = true
        lookupError = ""
        lookupResults = []
        selectedLookupIndex = -1
        lookupStatus = lookupWatch ? "Watching on \(ifaceLabel)..." : "Searching on \(ifaceLabel)..."

        lookupTask = Task { @MainActor [weak self] in
            guard let self else { return }
            #if os(macOS)
            let io: AppleTalkDatagramIO = useXPC ? XPCDDPDatagramIO(socket: 0x22) : LocalAppleTalkService()
            #else
            let io: AppleTalkDatagramIO = LocalAppleTalkService()
            #endif
            var isOpen = false
            do {
                try await io.open(interface: iface, promiscuous: true)
                isOpen = true

                let (local, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                    interface: iface,
                    io: io,
                    replySocket: 0x22,
                    fetchZoneList: false,
                    probeTimeout: .milliseconds(350)
                )

                let router = discovery.router
                let effectiveZone = router?.effectiveNBPZone(for: zone) ?? (zone.isEmpty ? "*" : zone)
                let replyAddr = AppleTalkAddress(network: local.network, node: local.node, socket: 0x22)
                let nbpID = UInt8.random(in: 1...255)
                let nbpReq: Data
                let destinations: [AppleTalkAddress]
                if let router {
                    nbpReq = NBPBuilder.broadcastRequestPacket(
                        object: obj,
                        type: type,
                        zone: effectiveZone,
                        id: nbpID,
                        address: replyAddr
                    )
                    destinations = [
                        AppleTalkAddress(network: router.address.network, node: router.address.node, socket: NBPConstants.nisSocket)
                    ]
                } else {
                    nbpReq = NBPBuilder.lookupPacket(
                        object: obj,
                        type: type,
                        zone: effectiveZone,
                        id: nbpID,
                        address: replyAddr
                    )
                    destinations = [
                        AppleTalkAddress(network: 0, node: 0xFF, socket: NBPConstants.nisSocket),
                        AppleTalkAddress(network: local.network, node: 0xFF, socket: NBPConstants.nisSocket),
                    ]
                }

                var entries: [String: NBPLookupEntry] = [:]
                var lastLookup = Date.distantPast
                let initialDeadline = Date().addingTimeInterval(3.5)

                // Respect live changes to `self.lookupWatch` during an active search
                while !Task.isCancelled && (self.lookupWatch || Date() < initialDeadline) {
                    if Date().timeIntervalSince(lastLookup) >= 1.5 {
                        for dest in destinations {
                            try await io.sendDDP(
                                destination: dest,
                                sourceSocket: 0x22,
                                protocolType: DDPConstants.protocolNBP,
                                payload: nbpReq
                            )
                        }
                        lastLookup = Date()
                    }

                    if let datagram = try await io.readDDP() {
                        if datagram.protocolType == DDPConstants.protocolNBP {
                            let tuples = NBPParser.parseLookupReply(datagram.payload)
                            for tuple in tuples {
                                let resolvedZone = (tuple.zone == "*" && effectiveZone != "*") ? effectiveZone : tuple.zone
                                let key = "\(tuple.object):\(tuple.type):\(resolvedZone)@\(tuple.network).\(tuple.node).\(tuple.socket)"
                                entries[key] = NBPLookupEntry(
                                    id: key,
                                    object: tuple.object,
                                    type: tuple.type,
                                    zone: resolvedZone,
                                    network: tuple.network,
                                    node: tuple.node,
                                    socket: tuple.socket
                                )
                            }
                            self.lookupResults = entries.values.sorted {
                                $0.object.localizedCaseInsensitiveCompare($1.object) == .orderedAscending
                            }
                        }
                    } else {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
                let count = self.lookupResults.count
                self.lookupStatus = "Found \(PlatinumForm.plural(count, "service"))."
            } catch is CancellationError {
                self.lookupStatus = "Stopped."
            } catch {
                self.lookupError = PlatinumForm.friendlyError(error)
                self.lookupStatus = "Lookup failed."
            }
            if isOpen {
                await io.close()
            }
            self.isLookingUp = false
        }
    }

    func stopLookup() {
        lookupTask?.cancel()
        lookupTask = nil
        isLookingUp = false
    }

    // MARK: - Resolve (`aft talk resolve`)

    func resolve(availableInterfaces: [String], useXPC: Bool, localNode: UInt8) {
        let query = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            errorMessage = "Enter a server name or AppleTalk address (for example, 65280.128.250)."
            return
        }

        let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
        let iface: String
        if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
            iface = selectedInterface
        } else if let first = validInterfaces.first {
            iface = first
            selectedInterface = first
        } else {
            errorMessage = "No active network interface is available."
            return
        }
        let ifaceLabel = NetworkInterfaceDisplay.shortLabel(for: iface)

        resolveTask?.cancel()
        isResolving = true
        errorMessage = ""
        resolvedAddress = ""
        resolvedMAC = ""
        outputLines.append("--- Resolving \"\(query)\" on \(ifaceLabel) ---")

        resolveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            #if os(macOS)
            let io: AppleTalkDatagramIO = useXPC ? XPCDDPDatagramIO(socket: 0x20) : LocalAppleTalkService()
            #else
            let io: AppleTalkDatagramIO = LocalAppleTalkService()
            #endif
            var isOpen = false
            do {
                try await io.open(interface: iface, promiscuous: true)
                isOpen = true

                let parsedAddress: AppleTalkAddress
                let displayAddress: String

                if let direct = Self.parseAddress(query) {
                    parsedAddress = direct
                    displayAddress = "\(direct.network).\(direct.node).\(direct.socket)"
                    if !(io is any AppleTalkSelfAddressingIO) {
                        if direct.network != 0 && !(0xFF00...0xFFFE).contains(direct.network) {
                            _ = try? await AppleTalkZoneDiscovery.acquireRoutedAddress(
                                interface: iface,
                                io: io,
                                replySocket: 0x20,
                                fetchZoneList: false,
                                probeTimeout: .milliseconds(300)
                            )
                        } else {
                            try await io.setLocalAddress(network: direct.network, node: localNode)
                        }
                    }
                } else {
                    let (obj, type, zone) = Self.parseNBPName(query)
                    let fullName = "\(obj):\(type)@\(zone)"
                    self.outputLines.append("NBP Lookup: \(fullName)")

                    let (acquired, discovery) = try await AppleTalkZoneDiscovery.acquireRoutedAddress(
                        interface: iface,
                        io: io,
                        replySocket: 0x20,
                        fetchZoneList: false,
                        probeTimeout: .milliseconds(350)
                    )
                    var local = acquired
                    if !(io is any AppleTalkSelfAddressingIO) && localNode != 1 {
                        local = AppleTalkAddress(network: local.network, node: localNode, socket: 0)
                        try await io.setLocalAddress(network: local.network, node: local.node)
                    }

                    let tuples = try await AppleTalkZoneDiscovery.nbpLookup(
                        io: io,
                        localAddress: local,
                        replySocket: 0x20,
                        router: discovery.router,
                        object: obj,
                        type: type,
                        zone: zone,
                        timeout: .seconds(3),
                        retryInterval: .seconds(1)
                    )

                    guard let tuple = tuples.first else {
                        self.outputLines.append("\(fullName) -> not found")
                        await io.close()
                        self.isResolving = false
                        return
                    }

                    parsedAddress = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                    displayAddress = "\(tuple.network).\(tuple.node).\(tuple.socket)"
                    self.outputLines.append("\(fullName) -> \(displayAddress)")
                }

                self.resolvedAddress = displayAddress
                if let localIO = io as? LocalAppleTalkService {
                    if let mac = try await localIO.resolveMACAddress(for: parsedAddress, timeoutSeconds: 2.0) {
                        self.resolvedMAC = mac
                        self.outputLines.append("AARP: \(displayAddress) -> \(mac)")
                    } else {
                        self.resolvedMAC = "No reply"
                        self.outputLines.append("AARP: \(displayAddress) -> no reply")
                    }
                } else {
                    self.resolvedMAC = "Available on direct interfaces"
                    self.outputLines.append("AARP: MAC lookup is handled inside AfterTalk Helper")
                }
            } catch is CancellationError {
                self.outputLines.append("(cancelled)")
            } catch {
                let friendly = PlatinumForm.friendlyError(error)
                self.errorMessage = friendly
                self.outputLines.append("Error: \(friendly)")
            }
            if isOpen {
                await io.close()
            }
            self.isResolving = false
        }
    }

    func cancel() {
        stopLookup()
        resolveTask?.cancel()
        resolveTask = nil
        isResolving = false
    }

    func clearOutput() {
        outputLines.removeAll()
        resolvedAddress = ""
        resolvedMAC = ""
        errorMessage = ""
    }

    func copyToClipboard(_ text: String) {
        PlatformBridge.copyToClipboard(text)
    }

    private static func parseAddress(_ input: String) -> AppleTalkAddress? {
        let parts = input.split(separator: ".")
        guard parts.count == 2 || parts.count == 3,
              let net = UInt16(parts[0]),
              let node = UInt8(parts[1]) else {
            return nil
        }
        let sock = parts.count == 3 ? (UInt8(parts[2]) ?? 0) : 0
        return AppleTalkAddress(network: net, node: node, socket: sock)
    }

    private static func parseNBPName(_ name: String) -> (String, String, String) {
        if let atIndex = name.lastIndex(of: "@") {
            let left = String(name[..<atIndex])
            let zone = String(name[name.index(after: atIndex)...])
            let parts = left.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let object = parts.count > 0 && !parts[0].isEmpty ? String(parts[0]) : "="
            let type = parts.count > 1 && !parts[1].isEmpty ? String(parts[1]) : "AFPServer"
            return (object, type, zone.isEmpty ? "*" : zone)
        }
        let parts = name.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        let object = parts.count > 0 ? String(parts[0]) : "="
        let type = parts.count > 1 ? String(parts[1]) : "AFPServer"
        let zone = parts.count > 2 ? String(parts[2]) : "*"
        return (object, type, zone)
    }
}
