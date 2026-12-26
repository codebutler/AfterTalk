// TalkWebBridgeCommand.swift
// AfterTalkCLI
//
// `aft talk ws-bridge` — HTTP static asset server + RFC 6455 WebSocket relay
// bridging browser-hosted `AfterTalkEmbed.wasm` stations to a local Virtual
// Ethernet Hub, LocalTalk over UDP (`239.192.76.84:1954`), an RFC 1504 AURP
// exterior router peer, and/or an optional embedded AFP share (`--serve <dir>`).

import ArgumentParser
import Dispatch
import Foundation
import AppleTalkCore
import WebBridge

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

extension TalkCommand {
    struct WebBridge: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "ws-bridge",
            abstract: "Serve the Platinum Web UI and bridge WebSocket stations to AppleTalk (virtual hub, LToUDP, or AURP)"
        )

        @OptionGroup var parent: TalkCommand

        @Option(name: .long, help: "HTTP/WebSocket bind host (default: 127.0.0.1)")
        var host: String = "127.0.0.1"

        @Option(name: [.short, .long], help: "HTTP/WebSocket listening port (default: 8080)")
        var port: Int = 8080

        @Option(name: .long, help: "Directory containing the static Web UI (default: auto-detect ./Web)")
        var webRoot: String?

        @Option(name: .long, help: "Explicit path to AfterTalkEmbed.wasm (default: auto-detect .build-wasm/dist/AfterTalkEmbed.wasm)")
        var wasm: String?

        @Flag(name: .long, help: "Use Short DDP (LLAP type 1) on unrouted LToUDP segments")
        var preferShortDdp: Bool = false

        @Option(name: .long, help: "Optional local directory to share via an embedded AFP server on the virtual hub")
        var serve: String?

        @Option(name: .long, help: "AFP server name when using --serve (default: AfterTalk Web Share)")
        var serverName: String = "AfterTalk Web Share"

        @Option(name: .long, help: "AFP volume name when using --serve (default: Shared)")
        var volumeName: String = "Shared"

        @Flag(name: .long, help: "Mount the embedded --serve volume read-only")
        var readOnly: Bool = false

        func run() async throws {
            parent.root.globalOptions.configureLogging()

            let webRootURL = resolveWebRoot()
            let wasmURL = resolveWasmPath(webRootURL: webRootURL)
            let uplink = resolveUplink()

            var serveConfig: WebBridgeServeConfig? = nil
            if let dirPath = serve {
                let dirURL = URL(fileURLWithPath: (dirPath as NSString).expandingTildeInPath).standardizedFileURL
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
                    throw ValidationError("--serve path is not an existing directory: \(dirURL.path)")
                }
                serveConfig = WebBridgeServeConfig(
                    directoryURL: dirURL,
                    serverName: serverName,
                    volumeName: volumeName,
                    readOnly: readOnly
                )
            }

            let config = WebBridgeConfig(
                host: host,
                port: port,
                webRootURL: webRootURL,
                wasmFileURL: wasmURL,
                uplink: uplink,
                serve: serveConfig
            )

            let server = WebBridgeServer(config: config)
            try await server.start()
            let bound = await server.boundPort

            print("AfterTalk WebSocket Bridge listening on http://\(host):\(bound)")
            print("  Web UI root : \(webRootURL.path)")
            if let wasmURL {
                print("  WASM module : \(wasmURL.path) (/AfterTalkEmbed.wasm)")
            } else {
                print("  WASM module : not found (Demo / Two-Station UI available; run Embed/build.sh to enable full WASM)")
            }
            print("  WebSocket   : ws://\(host):\(bound)/ws")
            print("  Uplink mode : \(describeUplink(uplink))")
            if let sc = serveConfig {
                print("  AFP Share   : \(sc.serverName) → '\(sc.volumeName)' (\(sc.directoryURL.path)\(sc.readOnly ? ", read-only" : ""))")
            }
            print("Press Ctrl+C to stop.")
            fflush(stdout)

            // Wait cleanly for SIGINT or SIGTERM without busy-polling.
            await waitForShutdownSignal()
            print("\nShutting down WebSocket bridge...")
            await server.stop()
        }

        private func resolveWebRoot() -> URL {
            if let explicit = webRoot {
                return URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath).standardizedFileURL
            }
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let candidates = [
                cwd.appendingPathComponent("Web", isDirectory: true),
                cwd.appendingPathComponent("Embed/web", isDirectory: true),
            ]
            for candidate in candidates {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                    return candidate
                }
            }
            return cwd.appendingPathComponent("Web", isDirectory: true)
        }

        private func resolveWasmPath(webRootURL: URL) -> URL? {
            if let explicit = wasm {
                let url = URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath).standardizedFileURL
                return FileManager.default.fileExists(atPath: url.path) ? url : nil
            }
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let candidates = [
                webRootURL.appendingPathComponent("AfterTalkEmbed.wasm"),
                cwd.appendingPathComponent(".build-wasm/dist/AfterTalkEmbed.wasm"),
            ]
            for candidate in candidates {
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
            return nil
        }

        private func resolveUplink() -> WebBridgeUplinkMode {
            if let aurpSpec = parent.aurp, let parsed = AURPConstants.parseSpec(aurpSpec) {
                return .aurp(
                    peerHost: parsed.peerHost,
                    peerPort: parsed.peerPort,
                    localPort: parent.aurpLocalPort
                )
            }
            if parent.ltoudp || parent.ltoudpGroup != nil || parent.transport?.lowercased() == "ltoudp" {
                if let spec = parent.ltoudpGroup, let parsed = LToUDPConstants.parseSpec(spec) {
                    return .ltoUDP(group: parsed.group, port: parsed.port, preferShortDDP: preferShortDdp)
                }
                return .ltoUDP(preferShortDDP: preferShortDdp)
            }
            return .virtualHub
        }

        private func describeUplink(_ mode: WebBridgeUplinkMode) -> String {
            switch mode {
            case .virtualHub:
                return "Virtual Ethernet Hub (in-memory, zero privileges)"
            case .ltoUDP(let group, let port, _, _):
                return "LocalTalk over UDP (\(group):\(port))"
            case .aurp(let peerHost, let peerPort, let localPort):
                return "AURP (peer \(peerHost):\(peerPort), local UDP \(localPort))"
            }
        }

        private func waitForShutdownSignal() async {
            final class OnceGate: @unchecked Sendable {
                private let lock = NSLock()
                private var fired = false
                func tryFire() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    if fired { return false }
                    fired = true
                    return true
                }
            }

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let gate = OnceGate()
                let resumeOnce: @Sendable () -> Void = {
                    if gate.tryFire() {
                        continuation.resume()
                    }
                }

                signal(SIGINT, SIG_IGN)
                signal(SIGTERM, SIG_IGN)

                let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
                let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                sigInt.setEventHandler {
                    sigInt.cancel()
                    sigTerm.cancel()
                    resumeOnce()
                }
                sigTerm.setEventHandler {
                    sigInt.cancel()
                    sigTerm.cancel()
                    resumeOnce()
                }
                sigInt.resume()
                sigTerm.resume()
            }
        }
    }
}
