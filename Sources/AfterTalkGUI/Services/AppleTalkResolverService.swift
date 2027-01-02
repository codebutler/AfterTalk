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

    let etherTalk = EtherTalkToolForm()
    let ltoUDP = LToUDPToolForm()
    let aurp = AURPToolForm()
    let tashTalk = TashTalkToolForm()
    let peers = PeersToolForm()

    /// The networks that the tools can use, in the order of the menu. Browsers have no UDP multicast sockets
    /// for LToUDP, and reach the other links through their one built-in network.
    private(set) lazy var forms: [any ToolNetworkForm] = {
        #if os(WASI)
        [etherTalk, aurp]
        #else
        [etherTalk, ltoUDP, aurp, tashTalk, peers]
        #endif
    }()
    /// The chosen position in `forms`.
    @State private(set) var choice: Int32 = 0

    var form: any ToolNetworkForm { forms[Int(choice)] }

    func choose(_ index: Int32) {
        guard forms.indices.contains(Int(index)) else { return }
        choice = index
        form.wasChosen()
    }

    /// Chooses the network that `interface` names.
    func selectNetwork(of interface: String) {
        guard let link = AppleTalkLinks.link(interface: interface) else { return }
        choice = Int32(forms.firstIndex { $0.show(link) } ?? 0)
    }

    // MARK: - Resolve Address (NBP + AARP) State

    @State var target: String = ""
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
