// AppleTalkResolverService.swift
// AfterTalkGUI
//
// In-app AppleTalk network utilities:
// - Shared transport configuration (EtherTalk, LToUDP, AURP, TashTalk, peers) for all AppleTalk Tools tabs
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

/// The kind of network that the AppleTalk tools use.
enum AppleTalkToolTransportMode: Int32, CaseIterable {
    case etherTalk = 0
    case ltoUDP = 1
    case aurp = 2
    case tashTalk = 3
    case peers = 4

    var label: String {
        switch self {
        case .etherTalk: return "EtherTalk"
        case .ltoUDP: return "LToUDP"
        case .aurp: return "AURP"
        case .tashTalk: return "TashTalk"
        case .peers: return "Peers"
        }
    }

    /// Transports the tools can use. Browsers have no UDP multicast sockets for LToUDP, and reach the
    /// other links through their one built-in network.
    static func available(on labels: MountPlatformLabels) -> [AppleTalkToolTransportMode] {
        labels.supportsLToUDP ? allCases : [.etherTalk, .aurp]
    }
}

/// Why the chosen network can't be used, in words for the user.
struct AppleTalkToolTransportError: Error {
    let message: String
}

/// The network that the AppleTalk tools use.
struct AppleTalkToolNetwork {
    let link: any AppleTalkLink
    /// Whether to open it through the macOS helper.
    let useXPC: Bool

    init(_ link: any AppleTalkLink, useXPC: Bool = false) {
        self.link = link
        self.useXPC = useXPC && link.canUseHelper
    }

    /// The network that an interface name stands for.
    init(interface: String, useXPC: Bool) {
        self.init(AppleTalkLinks.link(interface: interface) ?? EtherTalkLink(interface: interface), useXPC: useXPC)
    }

    @MainActor
    var displayLabel: String {
        link is EtherTalkLink ? NetworkInterfaceDisplay.shortLabel(for: link.interface) : link.label
    }

    func makeDatagramIO(socket: UInt8, preferredNode: UInt8? = nil) -> any AppleTalkDatagramIO {
        PlatformBridge.makeAppleTalkToolDatagramIO(network: self, socket: socket, preferredNode: preferredNode)
    }
}

/// Looks up names and addresses for the AppleTalk Tools window, and holds the network that its tabs use.
@MainActor
final class AppleTalkResolverService {
    @State var selectedTabIndex: Int32 = 0

    // MARK: - Shared Transport Selection

    @State var transportMode: Int32 = AppleTalkToolTransportMode.etherTalk.rawValue
    @State var ltoUDPGroup: String = LToUDPConstants.defaultMulticastGroup
    @State var ltoUDPPort: String = "\(LToUDPConstants.defaultPort)"
    @State var aurpPeerHost: String = ""
    @State var aurpPeerPort: String = "\(AURPConstants.defaultPort)"
    @State var aurpLocalPort: String = "\(AURPConstants.defaultPort)"
    @State var tashTalkDevice: String = ""
    /// ``PeerAppleTalkNode/interface`` for all peers, or the name of one peer.
    @State var peerInterface: String = PeerAppleTalkNode.interface

    var activeTransportMode: AppleTalkToolTransportMode {
        AppleTalkToolTransportMode(rawValue: transportMode) ?? .etherTalk
    }

    /// Sets the transport to the network that `interface` names.
    func selectNetwork(of interface: String) {
        switch AppleTalkLinks.link(interface: interface) {
        case let link as LToUDPLink:
            transportMode = AppleTalkToolTransportMode.ltoUDP.rawValue
            ltoUDPGroup = link.group
            ltoUDPPort = "\(link.port)"
        case let link as AURPLink:
            transportMode = AppleTalkToolTransportMode.aurp.rawValue
            aurpPeerHost = link.peerHost
            aurpPeerPort = "\(link.peerPort)"
            aurpLocalPort = "\(link.localPort)"
        case let link as TashTalkLink:
            transportMode = AppleTalkToolTransportMode.tashTalk.rawValue
            tashTalkDevice = link.device
        case is PeersLink:
            #if os(WASI)
            transportMode = AppleTalkToolTransportMode.etherTalk.rawValue
            #else
            transportMode = AppleTalkToolTransportMode.peers.rawValue
            #endif
            peerInterface = interface
        default:
            transportMode = AppleTalkToolTransportMode.etherTalk.rawValue
            selectedInterface = interface
        }
    }

    func buildTransportSpec(
        interface: String,
        availableInterfaces: [String],
        useXPC: Bool
    ) -> Result<AppleTalkToolNetwork, AppleTalkToolTransportError> {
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
            return .success(AppleTalkToolNetwork(EtherTalkLink(interface: iface), useXPC: useXPC))

        case .ltoUDP:
            let group = ltoUDPGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !group.isEmpty else {
                return .failure(AppleTalkToolTransportError(message: "Enter an LToUDP multicast group (default \(LToUDPConstants.defaultMulticastGroup))."))
            }
            guard let port = UInt16(ltoUDPPort.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
                return .failure(AppleTalkToolTransportError(message: "Enter a valid LToUDP UDP port (1–65535)."))
            }
            return .success(AppleTalkToolNetwork(LToUDPLink(group: group, port: port)))

        case .aurp:
            let rawPeer = aurpPeerHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawPeer.isEmpty else {
                return .failure(AppleTalkToolTransportError(message: "Enter the host name or IP address of the remote router."))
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
                    return .failure(AppleTalkToolTransportError(message: "Enter a valid port for the remote router (1–65535)."))
                }
                peerPort = parsedPort
            }
            guard let localPort = UInt16(aurpLocalPort.trimmingCharacters(in: .whitespacesAndNewlines)),
                  localPort > 0 else {
                return .failure(AppleTalkToolTransportError(message: "Enter a valid AURP local UDP port (1–65535)."))
            }
            return .success(AppleTalkToolNetwork(AURPLink(peerHost: host, peerPort: peerPort, localPort: localPort)))

        case .tashTalk:
            let device = tashTalkDevice.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !device.isEmpty else {
                return .failure(AppleTalkToolTransportError(message: "Enter the serial device of the TashTalk adapter."))
            }
            return .success(AppleTalkToolNetwork(TashTalkLink(device: device)))

        case .peers:
            guard PeerAppleTalkNode.host != nil else {
                return .failure(AppleTalkToolTransportError(message: "Peer Sharing is not running."))
            }
            return .success(AppleTalkToolNetwork(interface: peerInterface, useXPC: false))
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

    func resolve(transport: AppleTalkToolNetwork, localNode: UInt8) {
        let query = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            refuse("Enter a server name or AppleTalk address (for example, 65280.128.250).")
            return
        }

        let ifaceSpec = transport.link.interface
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
                    } else if transport.link.canUseHelper {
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

    /// Shows why a lookup could not start, in place of the last result.
    func refuse(_ message: String) {
        resolvedAddress = ""
        resolvedMAC = ""
        errorMessage = message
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
