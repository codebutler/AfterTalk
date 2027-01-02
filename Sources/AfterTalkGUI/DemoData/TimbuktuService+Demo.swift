// TimbuktuService+Demo.swift
// AfterTalkGUI
//
// Made-up Timbuktu Macs for screenshots. Their screens are real captures.

import Foundation
import AppleTalkCore
import SwiftImGui
import TimbuktuProtocol

extension TimbuktuService {
    func seedDemoHosts() {
        isDemoMode = true
        let q700 = TimbuktuHostEntry(endpoint: TimbuktuEndpoint(
            id: "vmenet0|100.68.251|Quadra 700",
            name: "Quadra 700",
            nbpType: TimbuktuConstants.nbpTypeHost,
            zone: "Computer Lab",
            address: .appleTalk(AppleTalkAddress(network: 100, node: 68, socket: 251)),
            interface: "vmenet0"
        ))
        let se30 = TimbuktuHostEntry(endpoint: TimbuktuEndpoint(
            id: "en0|100.72.251|Macintosh SE/30",
            name: "Macintosh SE/30",
            nbpType: TimbuktuConstants.nbpTypeHost,
            zone: "Computer Lab",
            address: .appleTalk(AppleTalkAddress(network: 100, node: 72, socket: 251)),
            interface: "en0"
        ))
        hosts = [se30, q700]
    }

    func openDemoRemoteScreen(
        for entry: TimbuktuHostEntry,
        controlMode: Bool,
        capturePNGPath: String? = nil
    ) {
        let win = TimbuktuRemoteScreenWindow(entry: entry, controlMode: controlMode)
        win.statusText = controlMode ? "Controlling" : "Observing"
        // Always load a genuine Classic Mac OS capture PNG (never synthesize a placeholder framebuffer).
        if let decoded = Self.loadRealCapturePNG(
            explicitPath: capturePNGPath,
            envKey: "AFTERTALK_TIMBUKTU_CAPTURE_PNG",
            fallbackRelativePath: "docs/test-matrix/artifacts/20261226-m68k-rootless-l2/afps-mounted-sys755.png"
        ) {
            win.uploadFrame(TimbuktuFrame(
                width: decoded.width,
                height: decoded.height,
                pixelDepth: 32,
                rgba: Data(decoded.rgba),
                sequenceNumber: 1
            ))
        }
        remoteWindows.append(win)
        SetWindowFocus.now(win.windowID)
        entry.statusText = controlMode ? "Controlling" : "Observing"
    }

    /// Loads a genuine Classic Mac OS screenshot PNG from disk (explicit path, env override, or
    /// committed `docs/test-matrix/artifacts/` capture) so QA windows never paint synthetic mock pixels.
    static func loadRealCapturePNG(
        explicitPath: String? = nil,
        envKey: String,
        fallbackRelativePath: String,
        sourceFile: String = #filePath
    ) -> (rgba: [UInt8], width: Int, height: Int)? {
        var candidates: [URL] = []
        if let explicitPath, !explicitPath.isEmpty {
            candidates.append(URL(fileURLWithPath: explicitPath))
        }
        if let envPath = ProcessInfo.processInfo.environment[envKey], !envPath.isEmpty {
            candidates.append(URL(fileURLWithPath: envPath))
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(fallbackRelativePath))
        var dir = URL(fileURLWithPath: sourceFile).deletingLastPathComponent()
        for _ in 0..<8 {
            candidates.append(dir.appendingPathComponent(fallbackRelativePath))
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let decoded = PlatformBridge.decodePNG(data),
               decoded.width > 0, decoded.height > 0 {
                return decoded
            }
        }
        return nil
    }
}
