// TalkTashTalkCommand.swift
// AfterTalkCLI
//
// `aft talk tashtalk` — Probe attached USB serial devices via the TashTalk v2
// Self-ID UART command (`0x04` -> `0x00 0xFB 'T' 'T' <major><minor><patch>`)
// to discover attached LocalTalk hardware bridges and their firmware versions.

import ArgumentParser
import Foundation
import AppleTalkCore

extension TalkCommand {
    /// Probe attached USB serial ports for TashTalk LocalTalk hardware bridges via
    /// the TashTalk v2 Self-ID query (`0x04` → `0x00 0xFB 'TT'vvv`; `lampmerchant/tashtalk #2`).
    struct TashTalk: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "tashtalk",
            abstract: "Discover attached TashTalk USB LocalTalk bridges via v2 Self-ID (0x04)"
        )

        @OptionGroup var parent: TalkCommand

        @Option(name: .long, help: "Optional specific serial device path to probe (default: probe all USB serial devices)")
        var device: String?

        @Option(name: .long, help: "Per-device Self-ID probe timeout in milliseconds (default: 400)")
        var timeoutMs: Int = 400

        @Flag(name: .long, help: "Output JSON array of discovered TashTalk bridges")
        var json: Bool = false

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let timeout = Duration.milliseconds(max(50, timeoutMs))
            let discovered: [TashTalkDiscoveredDevice]
            if let explicit = device?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                let path = TashTalkConstants.parseSpec(explicit) ?? explicit
                let candidate = SerialPortDevice(
                    path: path,
                    name: TashTalkConstants.shortDeviceName(for: path),
                    kind: .usbSerial
                )
                discovered = await TashTalkDiscovery.discoverDevices(candidates: [candidate], timeout: timeout)
            } else {
                discovered = await TashTalkDiscovery.discoverDevices(timeout: timeout)
            }

            if json {
                struct JSONBridge: Encodable {
                    let path: String
                    let displayName: String
                    let firmwareVersion: String
                    let rawIdentifier: String
                }
                let payload = discovered.map {
                    JSONBridge(
                        path: $0.device.path,
                        displayName: $0.device.name,
                        firmwareVersion: $0.selfID.displayVersion,
                        rawIdentifier: "\($0.selfID.magic)\($0.selfID.rawVersion)"
                    )
                }
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let data = try? enc.encode(payload), let str = String(data: data, encoding: .utf8) {
                    print(str)
                }
                return
            }

            if discovered.isEmpty {
                print("No TashTalk v2 bridges responded to Self-ID (0x04).")
                let ports = SerialPortDiscovery.availableDevices()
                if !ports.isEmpty {
                    print("Available USB serial ports (non-v2 or non-TashTalk):")
                    for port in ports {
                        print("  - \(port.path) (\(port.name))")
                    }
                }
                return
            }

            print("Discovered \(discovered.count) TashTalk bridge\(discovered.count == 1 ? "" : "s"):")
            for bridge in discovered {
                print("  - \(bridge.device.path)  firmware=\(bridge.selfID.displayVersion) (\(bridge.selfID.magic)\(bridge.selfID.rawVersion))")
            }
        }
    }
}
