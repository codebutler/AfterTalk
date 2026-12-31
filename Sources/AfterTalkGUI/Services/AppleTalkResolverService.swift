// AppleTalkResolverService.swift
// AfterTalkGUI
//
// In-app AppleTalk network utilities:
// - Shared transport configuration (EtherTalk, LToUDP, AURP) for all AppleTalk Tools tabs
// - NBP service lookup (`aft talk discover`: object/type/zone filter + continuous watch)
// - Router & zone discovery (`aft talk zones`: RTMP/ZIP zone list, local-only option)
// - NBP name + AARP MAC resolution (`aft talk resolve`)
// Routes EtherTalk through AfterTalk Helper when needed.

import Foundation
import AFPSession
import AfterTalkClient
import AppleTalkCore
import AFPProtocol
import Shared
import SwiftImGui

enum AppleTalkToolTransportMode: Int32, CaseIterable {
    case etherTalk = 0
    case ltoUDP = 1
    case aurp = 2

    var label: String {
        switch self {
        case .etherTalk: return "EtherTalk"
        case .ltoUDP: return "LToUDP"
        case .aurp: return "AURP"
        }
    }

    /// Transports the tools can use. Browsers have no UDP multicast sockets for LToUDP.
    static func available(on labels: MountPlatformLabels) -> [AppleTalkToolTransportMode] {
        allCases.filter { $0 != .ltoUDP || labels.supportsLToUDP }
    }
}

struct AppleTalkToolTransportError: Error {
    let message: String
}

enum AppleTalkToolTransportSpec {
    case etherTalk(interface: String, useXPC: Bool)
    case ltoUDP(group: String, port: UInt16)
    case aurp(peerHost: String, peerPort: UInt16, localPort: UInt16)

    var interfaceSpec: String {
        switch self {
        case .etherTalk(let iface, _):
            return iface
        case .ltoUDP(let group, let port):
            return LToUDPConstants.interfaceString(group: group, port: port)
        case .aurp(let peerHost, let peerPort, let localPort):
            return AURPConstants.interfaceString(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        }
    }

    @MainActor
    var displayLabel: String {
        switch self {
        case .etherTalk(let iface, _):
            return NetworkInterfaceDisplay.shortLabel(for: iface)
        case .ltoUDP(let group, let port):
            return "LToUDP \(group):\(port)"
        case .aurp(let peerHost, let peerPort, _):
            return "AURP \(peerHost):\(peerPort)"
        }
    }

    var networkTransport: NetworkTransport {
        switch self {
        case .etherTalk(let iface, _):
            return .etherTalk(interface: iface)
        case .ltoUDP(let group, let port):
            return .ltoUDP(group: group, port: port)
        case .aurp(let peerHost, let peerPort, let localPort):
            return .aurp(peerHost: peerHost, peerPort: peerPort, localPort: localPort)
        }
    }

    func makeDatagramIO(socket: UInt8, preferredNode: UInt8? = nil) -> any AppleTalkDatagramIO {
        PlatformBridge.makeAppleTalkToolDatagramIO(spec: self, socket: socket, preferredNode: preferredNode)
    }
}

@MainActor
final class AppleTalkResolverService {
    @State var selectedTabIndex: Int32 = 0

    // MARK: - Shared Transport Selection (EtherTalk / LToUDP / AURP)

    @State var transportMode: Int32 = AppleTalkToolTransportMode.etherTalk.rawValue
    @State var ltoUDPGroup: String = LToUDPConstants.defaultMulticastGroup
    @State var ltoUDPPort: String = "\(LToUDPConstants.defaultPort)"
    @State var aurpPeerHost: String = ""
    @State var aurpPeerPort: String = "\(AURPConstants.defaultPort)"
    @State var aurpLocalPort: String = "\(AURPConstants.defaultPort)"

    var activeTransportMode: AppleTalkToolTransportMode {
        AppleTalkToolTransportMode(rawValue: transportMode) ?? .etherTalk
    }

    func buildTransportSpec(
        interface: String,
        availableInterfaces: [String],
        useXPC: Bool
    ) -> Result<AppleTalkToolTransportSpec, AppleTalkToolTransportError> {
        switch activeTransportMode {
        case .etherTalk:
            let validInterfaces = availableInterfaces.filter { !$0.isEmpty && $0 != "(none)" }
            let iface: String
            if !interface.isEmpty && validInterfaces.contains(interface) {
                iface = interface
            } else if !selectedInterface.isEmpty && validInterfaces.contains(selectedInterface) {
                iface = selectedInterface
            } else if let first = validInterfaces.first {
                iface = first
                selectedInterface = first
            } else {
                return .failure(AppleTalkToolTransportError(message: "No active network interface is available."))
            }
            return .success(.etherTalk(interface: iface, useXPC: useXPC))

        case .ltoUDP:
            let group = ltoUDPGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !group.isEmpty else {
                return .failure(AppleTalkToolTransportError(message: "Enter an LToUDP multicast group (default \(LToUDPConstants.defaultMulticastGroup))."))
            }
            guard let port = UInt16(ltoUDPPort.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
                return .failure(AppleTalkToolTransportError(message: "Enter a valid LToUDP UDP port (1–65535)."))
            }
            return .success(.ltoUDP(group: group, port: port))

        case .aurp:
            let rawPeer = aurpPeerHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawPeer.isEmpty else {
                return .failure(AppleTalkToolTransportError(message: "Enter an AURP peer host or IP address."))
            }
            // Allow "host:port" convenience syntax in the peer field
            let host: String
            let peerPort: UInt16
            if let colonIdx = rawPeer.lastIndex(of: ":"),
               !rawPeer.contains("]"),
               let parsedPort = UInt16(rawPeer[rawPeer.index(after: colonIdx)...]),
               parsedPort > 0 {
                host = String(rawPeer[..<colonIdx])
                peerPort = parsedPort
            } else {
                host = rawPeer
                guard let parsedPort = UInt16(aurpPeerPort.trimmingCharacters(in: .whitespacesAndNewlines)),
                      parsedPort > 0 else {
                    return .failure(AppleTalkToolTransportError(message: "Enter a valid AURP peer port (1–65535)."))
                }
                peerPort = parsedPort
            }
            guard let localPort = UInt16(aurpLocalPort.trimmingCharacters(in: .whitespacesAndNewlines)),
                  localPort > 0 else {
                return .failure(AppleTalkToolTransportError(message: "Enter a valid AURP local UDP port (1–65535)."))
            }
            return .success(.aurp(peerHost: host, peerPort: peerPort, localPort: localPort))
        }
    }

    // MARK: - Resolve Address (NBP + AARP) State

    @State var target: String = ""
    @State var selectedInterface: String = ""
    @State var isResolving: Bool = false
    @State var resolvedAddress: String = ""
    @State var resolvedMAC: String = ""
    @State var outputLines: [String] = []
    @State var errorMessage: String = ""

    private var resolveTask: Task<Void, Never>?
    private var resolveGeneration: UInt64 = 0

    // MARK: - Resolve (`aft talk resolve`)

    func resolve(transport: AppleTalkToolTransportSpec, localNode: UInt8) {
        let query = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            errorMessage = "Enter a server name or AppleTalk address (for example, 65280.128.250)."
            return
        }

        let ifaceSpec = transport.interfaceSpec
        let ifaceLabel = transport.displayLabel

        resolveTask?.cancel()
        resolveGeneration &+= 1
        let gen = resolveGeneration
        isResolving = true
        errorMessage = ""
        resolvedAddress = ""
        resolvedMAC = ""
        outputLines.append("--- Resolving \"\(query)\" on \(ifaceLabel) ---")

        resolveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let io = transport.makeDatagramIO(socket: 0x20, preferredNode: localNode)
            do {
                // A target given by address may have the chosen node number itself. Then we would take its
                // address, so only a search by name uses that number.
                let isAddress = AddressParser.parseNodeOrSocketAddress(query) != nil
                let setup = AppleTalkClientSetup(node: isAddress || localNode == 1 ? nil : localNode)
                try await withAppleTalkClient(io, interface: ifaceSpec, replySocket: 0x20, setup: setup) { client in
                    guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }

                    let parsedAddress: AppleTalkAddress
                    let displayAddress: String

                    if let direct = AddressParser.parseNodeOrSocketAddress(query) {
                        parsedAddress = direct
                        displayAddress = "\(direct.network).\(direct.node).\(direct.socket)"
                    } else {
                        let parsed = NBPNameParser.parse(query)
                        let (obj, type, zone) = (parsed.object, parsed.type, parsed.zone)
                        let fullName = "\(obj):\(type)@\(zone)"
                        self.outputLines.append("NBP Lookup: \(fullName)")

                        let tuples = try await client.lookUp(object: obj, type: type, zone: zone)
                        guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }

                        guard let tuple = tuples.first else {
                            self.outputLines.append("\(fullName) -> not found")
                            return
                        }

                        parsedAddress = AppleTalkAddress(network: tuple.network, node: tuple.node, socket: tuple.socket)
                        displayAddress = "\(tuple.network).\(tuple.node).\(tuple.socket)"
                        self.outputLines.append("\(fullName) -> \(displayAddress)")
                    }

                    guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }
                    self.resolvedAddress = displayAddress
                    if let localIO = client.io as? LocalAppleTalkService {
                        if let mac = try await localIO.resolveMACAddress(for: parsedAddress, timeoutSeconds: 2.0) {
                            guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }
                            self.resolvedMAC = mac
                            self.outputLines.append("AARP: \(displayAddress) -> \(mac)")
                        } else {
                            guard !Task.isCancelled, self.resolveGeneration == gen else { throw CancellationError() }
                            self.resolvedMAC = "No reply"
                            self.outputLines.append("AARP: \(displayAddress) -> no reply")
                        }
                    } else if case .etherTalk = transport {
                        self.resolvedMAC = "Available on direct interfaces"
                        self.outputLines.append("AARP: MAC lookup is handled inside AfterTalk Helper")
                    } else {
                        self.resolvedMAC = "N/A (\(transport.displayLabel))"
                        self.outputLines.append("AARP: Not applicable over \(transport.displayLabel)")
                    }
                }
            } catch is CancellationError {
                if self.resolveGeneration == gen {
                    self.outputLines.append("(cancelled)")
                }
            } catch {
                if self.resolveGeneration == gen {
                    let friendly = PlatinumForm.friendlyError(error)
                    self.errorMessage = friendly
                    self.outputLines.append("Error: \(friendly)")
                }
            }
            if self.resolveGeneration == gen {
                self.isResolving = false
            }
        }
    }

    func cancel() {
        resolveGeneration &+= 1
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
}
