// TalkInfoCommand.swift
// AfterTalkCLI
//
// Unified Remote Computer / Printer Get Info CLI subcommand (`aft talk info <target>`)
// powered by the shared `RemoteHostInspectorService` in `AfterTalkClient`.

import ArgumentParser
import Foundation
import AfterTalkClient
import AFPProtocol
import AFPSession
import AppleTalkCore
import Shared

extension TalkCommand {
    /// Unified multi-protocol Remote Computer / Printer inspection (`aft talk info`).
    struct Info: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "info",
            abstract: "Inspect a remote Classic Mac, AFP server, or printer across all protocols (NBP, AARP/OUI, AEP, AFP, ANA, Timbuktu, PPC, PAP)"
        )

        @OptionGroup var parent: TalkCommand

        @Argument(help: "NBP name (e.g. Mac9), AppleTalk address (65280.128 or 65280.128.250), or TCP host[:port]")
        var target: String

        @Option(name: .long, help: "AppleTalk zone for NBP lookup (default: *)")
        var zone: String = "*"

        @Flag(name: .long, help: "Treat target as a TCP/IP host (probes AFP DSI, ANA UDP 3283, Timbuktu UDP 407, and eppc:// TCP 3031)")
        var tcp: Bool = false

        @Option(name: .long, help: "TCP port for AFP DSI GetStatus (default: 548)")
        var port: UInt16 = 548

        @Option(name: .long, help: "AEP Echo ping packet count (default: 3, 0 to skip)")
        var pingCount: Int = 3

        @Option(name: .long, help: "Per-protocol probe timeout in seconds (default: 2.5)")
        var timeout: Double = 2.5

        @Flag(name: .long, help: "Run authenticated deep probe (ANA 0x16 inventory and Program Linking Finder Apple Events)")
        var deep: Bool = false

        @Option(name: [.short, .long], help: "Username for authenticated deep probe (ANA / Program Linking)")
        var user: String?

        @Flag(name: .long, help: "Read password for deep probe from stdin (or set AFTERTALK_PASSWORD)")
        var passwordStdin: Bool = false

        @Flag(name: .long, help: "Output full RemoteHostInfo report as JSON")
        var json: Bool = false

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let timeoutMs = max(500, Int((timeout * 1000.0).rounded()))
            let probeTimeout = Duration.milliseconds(timeoutMs)

            let isTCP = Self.shouldUseTCP(
                explicitTCPFlag: tcp,
                explicitTransport: parent.transport,
                hasAppleTalkTransportOption: parent.interface != nil
                    || parent.ltoudp
                    || parent.ltoudpGroup != nil
                    || parent.serialDevice != nil
                    || parent.aurp != nil,
                target: target
            )
            var probeTarget: RemoteHostProbeTarget
            var ioFactory: RemoteHostDatagramIOFactory? = nil

            if isTCP {
                let (hostOnly, parsedPort) = Self.splitHostPort(target, defaultPort: port)
                probeTarget = RemoteHostProbeTarget(
                    id: "cli:tcp:\(hostOnly)",
                    title: hostOnly,
                    zone: zone,
                    fabricLabel: "TCP/IP",
                    tcpHost: hostOnly,
                    tcpPort: parsedPort,
                    anaUDPPort: 3283,
                    timbuktuUDPPort: 407,
                    eppcPort: 3031
                )
            } else {
                let tx = parent.resolveTransport()
                let runtimeMode = parent.root.globalOptions.mode
                let iface: String
                let fabricLabel: String
                switch tx {
                case .etherTalk(let i):
                    iface = i
                    fabricLabel = "EtherTalk"
                case .ltoUDP(let g, let p):
                    iface = LToUDPConstants.interfaceString(group: g, port: p)
                    fabricLabel = "LocalTalk (LToUDP)"
                case .tashTalk(let dev):
                    iface = TashTalkConstants.interfaceString(device: dev)
                    fabricLabel = "LocalTalk (TashTalk)"
                case .aurp(let host, let port, let localPort):
                    iface = AURPConstants.interfaceString(peerHost: host, peerPort: port, localPort: localPort)
                    fabricLabel = "Router / AURP"
                default:
                    iface = parent.resolveInterface()
                    fabricLabel = "EtherTalk"
                }

                var net: UInt16?
                var nd: UInt8?
                var explicitAFPSock: UInt8?
                var title = target
                var effectiveZone = zone

                if let full = try? AddressParser.parseAddress(target) {
                    net = full.network
                    nd = full.node
                    if full.socket != 0 { explicitAFPSock = full.socket }
                    title = "\(full.network).\(full.node)"
                } else if let pair = try? AddressParser.parseAddressWithoutSocket(target) {
                    net = pair.network
                    nd = pair.node
                    title = "\(pair.network).\(pair.node)"
                } else {
                    let parsed = NBPNameParser.parse(target)
                    title = parsed.object
                    if zone == "*" && parsed.zone != "*" {
                        effectiveZone = parsed.zone
                    }
                }

                probeTarget = RemoteHostProbeTarget(
                    id: "cli:at:\(title)",
                    title: title,
                    zone: effectiveZone,
                    fabricLabel: fabricLabel,
                    interfaceName: iface,
                    appleTalkNetwork: net,
                    appleTalkNode: nd,
                    afpSocket: explicitAFPSock
                )

                ioFactory = { socket in
                    try AppleTalkDatagramOpener.make(
                        transport: tx,
                        mode: runtimeMode,
                        replySocket: socket
                    ).io
                }
            }

            let options = RemoteHostProbeOptions(
                probeNBP: !isTCP,
                probeAARP: !isTCP,
                probePing: !isTCP && pingCount > 0,
                probeAFP: true,
                probeANA: true,
                probeTimbuktu: true,
                probePPC: true,
                probePAP: !isTCP,
                pingCount: max(1, min(10, pingCount)),
                perProbeTimeout: probeTimeout
            )

            var info = await RemoteHostInspectorService.probePassive(
                target: probeTarget,
                options: options,
                ioFactory: ioFactory
            )

            if deep {
                let password = try await resolvePassword()
                let creds = RemoteHostDeepProbeCredentials(
                    username: user ?? "",
                    password: password,
                    tryGuestPPC: true
                )
                info = await RemoteHostInspectorService.probeDeep(
                    target: probeTarget,
                    existing: info,
                    credentials: creds,
                    timeout: max(probeTimeout, .seconds(4)),
                    ioFactory: ioFactory
                )
            }

            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(info)
                if let text = String(data: data, encoding: .utf8) {
                    print(text)
                }
            } else {
                print(info.formattedPlainTextSummary())
            }
        }

        private func resolvePassword() async throws -> String {
            if passwordStdin {
                return try await withCheckedThrowingContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        let line = readLine(strippingNewline: true) ?? ""
                        cont.resume(returning: line)
                    }
                }
            }
            return ProcessInfo.processInfo.environment["AFTERTALK_PASSWORD"] ?? ""
        }

        /// Decide whether `aft talk info <target>` should probe over TCP/IP or AppleTalk.
        ///
        /// Precedence:
        /// 1. Explicit `--tcp` or `--transport tcp` always selects TCP/IP.
        /// 2. Any explicit AppleTalk transport option (`--transport ethertalk|ltoudp|tashtalk|aurp`,
        ///    `--interface`, `--ltoudp`, `--ltoudp-group`, `--serial-device`, `--aurp`) always selects
        ///    AppleTalk so NBP names (e.g., `AfterTalk-922`) and 2-part AppleTalk node addresses
        ///    (`65280.128`) are never misrouted to TCP/IP.
        /// 3. Valid 2-part (`net.node`) or 3-part (`net.node.socket`) AppleTalk addresses and NBP
        ///    entity specifications (`object:type@zone`) default to AppleTalk.
        /// 4. Otherwise fall back to `NetworkInterfaces.detectTransport(from:)`.
        static func shouldUseTCP(
            explicitTCPFlag: Bool,
            explicitTransport: String?,
            hasAppleTalkTransportOption: Bool,
            target: String
        ) -> Bool {
            if explicitTCPFlag {
                return true
            }
            if let explicit = explicitTransport?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !explicit.isEmpty {
                return explicit == "tcp"
            }
            if hasAppleTalkTransportOption {
                return false
            }
            // Recognize both 3-part (net.node.socket) and 2-part (net.node) AppleTalk addresses.
            if (try? AddressParser.parseAddress(target)) != nil
                || (try? AddressParser.parseAddressWithoutSocket(target)) != nil {
                return false
            }
            // Recognize explicit NBP zone qualification (`Mac9@Zone` or `Mac9:AFPServer@*`).
            if target.contains("@") {
                return false
            }
            return NetworkInterfaces.detectTransport(from: target) == "tcp"
        }

        private static func splitHostPort(_ raw: String, defaultPort: UInt16) -> (String, UInt16) {
            if let colon = raw.lastIndex(of: ":"), !raw.contains("]"),
               let p = UInt16(raw[raw.index(after: colon)...]), p > 0 {
                return (String(raw[..<colon]), p)
            }
            return (raw, defaultPort)
        }
    }
}
