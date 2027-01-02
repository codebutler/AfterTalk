// RemoteHostInspectorController.swift
// AfterTalkGUI
//
// @MainActor controller driving the unified Classic Mac OS 9 Platinum Remote
// Computer Get Info (Cmd+I) window from both Network Map and Chooser.
//
// Coordinates:
// - Instant seed presentation from Network Map / Chooser metadata
// - Concurrent progressive passive probing via `RemoteHostInspectorService`
//   (NBP, AARP + OUI vendor, AEP Ping, AFP FPGetSrvrInfo/DSIGetStatus + custom
//   32x32 ICN# server icon texture, ANA 0x01/0x23, Timbuktu GetHostInfo, PPC
//   IPCListPorts, PAP status with ImageWriter bitmask decoding)
// - On-demand authenticated Deep Probe (ANA 0x16 inventory + Program Linking
//   Finder Apple Events)
// - Zero `#if os(WASI)` guards (routes transports through `PlatformBridge`).

import Foundation
import CImGui
import SwiftImGui
import AfterTalkClient
import AppleTalkCore
import ClassicMacFormats

/// Collects what is known about another computer, for its Get Info window.
@MainActor
final class RemoteHostInspectorController {
    /// Current progressively-enriched remote host info snapshot.
    var info: RemoteHostInfo?

    /// Active probe target for Refresh and Deep Probe.
    var target: RemoteHostProbeTarget?

    /// Optional standalone node constructed from a Chooser row that is not present
    /// in the live Network Map snapshot (e.g., an offline Saved Server).
    var standaloneNode: NetworkMapNode?

    /// Cached 32×32 GPU texture uploaded from AFP `FPGetSrvrInfo` `volumeIconAndMask` (`ICN#`).
    var customIconTextureID: ImTextureID = ImTextureID_Invalid
    private var customIconSourceData: Data?

    /// In-place fixed-width "Copied!" confirmation deadline (zero layout shift).
    var copiedUntil: ContinuousClock.Instant?

    /// On-demand Deep Probe credential modal state (ANA / Program Linking).
    @State var showDeepProbeModal: Bool = false
    @State var deepUsername: String = ""
    @State var deepPassword: String = ""
    @State var deepANAPassword: String = ""
    @State var deepError: String = ""

    /// Demo snapshots keyed by lowercased node title (empty outside demo/screenshot mode).
    var demoInfoByTitle: [String: RemoteHostInfo] = [:]

    private var activeTask: Task<Void, Never>?
    private var probeGeneration: UInt64 = 0

    deinit {
        if customIconTextureID != ImTextureID_Invalid {
            let tex = customIconTextureID
            Task { @MainActor in
                DeferredActionQueue.shared.enqueue {
                    CImGui_DestroyTexture(tex)
                }
            }
        }
    }

    func markCopied() {
        copiedUntil = ContinuousClock.now.advanced(by: .seconds(2))
    }

    /// Cancels any active probes and clears window state when the Get Info window closes.
    func reset() {
        activeTask?.cancel()
        activeTask = nil
        probeGeneration &+= 1
        info = nil
        target = nil
        standaloneNode = nil
        copiedUntil = nil
        forgetDeepProbeLogin()
        clearCustomIcon()
    }

    private func forgetDeepProbeLogin() {
        showDeepProbeModal = false
        deepUsername = ""
        deepPassword = ""
        deepANAPassword = ""
        deepError = ""
    }

    /// Starts (or refreshes) progressive passive probing for `target`.
    func inspect(
        target: RemoteHostProbeTarget,
        standaloneNode: NetworkMapNode? = nil,
        useXPC: Bool,
        skipLiveProbe: Bool = false
    ) {
        activeTask?.cancel()
        activeTask = nil
        probeGeneration &+= 1
        let gen = probeGeneration

        // What was typed for one Mac must not be sent to another.
        if self.target?.id != target.id { forgetDeepProbeLogin() }
        self.target = target
        self.standaloneNode = standaloneNode
        self.deepError = ""
        self.copiedUntil = nil

        if let seeded = demoInfoByTitle[target.title.lowercased()] {
            self.info = seeded
            refreshCustomIconIfNeeded(from: seeded)
            return
        }

        let initial = target.initialInfo()
        self.info = initial
        refreshCustomIconIfNeeded(from: initial)

        guard !skipLiveProbe else { return }

        let iface = target.interfaceName ?? ""
        let ioFactory: RemoteHostDatagramIOFactory? = iface.isEmpty ? nil : { @Sendable socket in
            PlatformBridge.makeOptionalAppleTalkDatagramIO(
                interface: iface,
                replySocket: socket,
                useXPC: useXPC
            )
        }

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let finalInfo = await RemoteHostInspectorService.probePassive(
                target: target,
                ioFactory: ioFactory
            ) { [weak self] updated in
                Task { @MainActor [weak self] in
                    guard let self, self.probeGeneration == gen else { return }
                    self.info = updated
                    self.refreshCustomIconIfNeeded(from: updated)
                }
            }
            guard self.probeGeneration == gen else { return }
            self.info = finalInfo
            self.refreshCustomIconIfNeeded(from: finalInfo)
        }
    }

    /// Triggers an on-demand authenticated Deep Probe (ANA `0x16` + Program Linking Finder AE).
    func runDeepProbe(
        credentials: RemoteHostDeepProbeCredentials,
        useXPC: Bool
    ) {
        guard let target, let current = info else { return }
        if demoInfoByTitle[target.title.lowercased()] != nil {
            showDeepProbeModal = false
            return
        }

        activeTask?.cancel()
        probeGeneration &+= 1
        let gen = probeGeneration
        deepError = ""
        showDeepProbeModal = false

        let iface = target.interfaceName ?? ""
        let ioFactory: RemoteHostDatagramIOFactory? = iface.isEmpty ? nil : { @Sendable socket in
            PlatformBridge.makeOptionalAppleTalkDatagramIO(
                interface: iface,
                replySocket: socket,
                useXPC: useXPC
            )
        }

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let updated = await RemoteHostInspectorService.probeDeep(
                target: target,
                existing: current,
                credentials: credentials,
                ioFactory: ioFactory
            ) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.probeGeneration == gen else { return }
                    self.info = progress
                }
            }
            guard self.probeGeneration == gen else { return }
            self.info = updated
            if let err = updated.lastError, !err.isEmpty {
                self.deepError = err
            }
        }
    }

    // MARK: - Custom 32×32 AFP Server Icon (`volumeIconAndMask` `ICN#`)

    private func clearCustomIcon() {
        customIconSourceData = nil
        if customIconTextureID != ImTextureID_Invalid {
            let old = customIconTextureID
            customIconTextureID = ImTextureID_Invalid
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(old)
            }
        }
    }

    private func refreshCustomIconIfNeeded(from info: RemoteHostInfo) {
        guard let raw = info.afp?.volumeIconAndMask, raw.count >= 256 else {
            if customIconSourceData != nil {
                clearCustomIcon()
            }
            return
        }
        guard raw != customIconSourceData else { return }
        guard let parsed = MacIconParser.parseIcon(data: raw, type: MacIconParser.largeIcon1Bit),
              parsed.width > 0, parsed.height > 0 else {
            return
        }
        let pixels = [UInt8](parsed.rgba)
        let newTex = pixels.withUnsafeBufferPointer { ptr in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(parsed.width), Int32(parsed.height))
        }
        guard newTex != ImTextureID_Invalid else { return }
        if customIconTextureID != ImTextureID_Invalid {
            let old = customIconTextureID
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(old)
            }
        }
        customIconTextureID = newTex
        customIconSourceData = raw
    }
}
