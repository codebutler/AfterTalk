// AppState+Launch.swift
// AfterTalkGUI
//
// What the macOS and Linux apps both do once the window system is up, and when they quit.

import AFPServer
import AppleTalkCore
import Foundation
import AppleTalkP2P

extension AppState {
    /// Set up fonts and appearance, connect the services to each other, and start what the user
    /// left running.
    func finishLaunching(dpiScale: Float, startStatusBar: () -> Void) {
        AppFonts.load(dpiScale: dpiScale)
        appearance.applyScheme()
        appearance.applyMode()
        appearance.observeSystemAppearance()
        let isCapturing = ProcessInfo.processInfo.environment["AFTERTALK_CAPTURE_DIR"]?.isEmpty == false
            || ProcessInfo.processInfo.environment["AFTERTALK_IDLE_PURITY_CHECK"] == "1"
        let isWaylandDemo = ProcessInfo.processInfo.environment["AFTERTALK_WAYLAND_DEMO"] == "1"
        if !showWidgetGallery && !isCapturing {
            startStatusBar()
        }
        if !isCapturing {
            #if os(Linux)
            if !isInteractiveMockMode && !isWaylandDemo {
                followInterfaces()
                saveSettingsRegularly()
            }
            #endif
            p2pService.localInterfacesProvider = { [weak self] in
                guard let self else { return [] }
                var candidates = browseInterfaces
                if !links.defaultInterface.isEmpty {
                    candidates.append(links.defaultInterface)
                }
                let normalized = P2PAutoLANBridgeBuilder.normalizeLocalInterfaces(candidates)
                return normalized.isEmpty ? P2PAutoLANBridgeBuilder.defaultLocalInterfaces() : normalized
            }
            routerService.onRouterWillStart = { [weak self] in
                self?.updatePausedTunnels()
                await self?.p2pService.prepareForUserRouterStart()
            }
            routerService.onRouterStateChanged = { [weak self] router in
                self?.p2pService.attachRouter(router)
                self?.arapService.followRouter()
                self?.tunnelsDidChangeHands()
            }
            fileSharingService.onServerStateChanged = { [weak self] core in
                self?.p2pService.attachAFPServer(core)
            }
            p2pService.onManagerReplaced = { [weak self] in
                guard let self, fileSharingService.isRunning || fileSharingService.isStarting else { return }
                fileSharingService.restart(on: serviceNetworks)
            }
            p2pService.onReachablePeersChanged = { [weak self] in self?.reachablePeersDidChange() }
            fileSharingService.onPeerOverridesMoved = { [weak self] in self?.p2pService.refreshSnapshot() }
            printSharingService.peerNameResolver = { [weak self] address in
                await self?.p2pService.manager?.resolveAFPSessionOrigin(for: address).peerDisplayName
            }
            fileSharingService.p2pManagerProvider = { [weak self] in
                self?.p2pService.manager
            }
            if !showWidgetGallery && !isWaylandDemo && !ScreenshotCapture.isInteractiveMockMode {
                sendLaunchTelemetryIfNeeded()
                checkForUpdatesOnLaunchIfNeeded()
                backupService.attach(appState: self)
                if let resumeStep = consumePendingApplicationsResume() {
                    servicesHeldForSetup = true
                    openSetupWizard(hideMainWindows: true, initialStep: resumeStep)
                } else if !hasCompletedSetupWizard || showSetupWizard {
                    servicesHeldForSetup = true
                    openSetupWizard(hideMainWindows: true)
                } else {
                    // The router first, so that the search for servers leaves the AURP tunnels to it.
                    startPersistedBackgroundServices()
                    if isChooserBodyVisible {
                        autoStartDiscoveryIfNeeded()
                    }
                }
            }
        }
        ScreenshotCapture.startIfRequested(appState: self)
    }

    /// Saves and stops everything, and returns when that is done or has taken too long.
    func finishQuitting(stopStatusBar: () -> Void) async {
        guard !isQuitting else { return }
        isQuitting = true
        if !ScreenshotCapture.isAutomatedCaptureSession && !showWidgetGallery {
            persistMainWindowExpandedSize()
            // A password field saves when it is left. The program can end before that.
            netBootService.flushPendingApple2AFPPasswordIfNeeded()
            fileSharingService.persistConfig()
            arapService.persistConfig()
            #if os(Linux)
            UserDefaults.standard.synchronize()
            #endif
        }
        stopStatusBar()
        stopTelemetryHeartbeat()
        updateService.stop()
        mcpService.stop(persistStop: false)
        let finish = disconnectAll()
        // A server that no longer answers must not keep the program open.
        let (signals, signal) = AsyncStream.makeStream(of: Void.self)
        Task {
            await finish()
            signal.yield()
        }
        Task {
            try? await Task.sleep(for: .seconds(8))
            signal.yield()
        }
        for await _ in signals { return }
    }

    #if os(Linux)
    /// Writes changed settings to the disk. On Linux, Foundation does that only when it is asked to, and there
    /// is no notification of a change either. Without changes, nothing is written.
    private func saveSettingsRegularly() {
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !self.isQuitting else { return }
                UserDefaults.standard.synchronize()
            }
        }
    }

    /// Notices Ethernet interfaces that come and go. macOS tells the app itself.
    private func followInterfaces() {
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                let found = await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        continuation.resume(returning: PlatformFactory.activeEthernetInterfaces())
                    }
                }
                guard let self, !self.isQuitting else { return }
                self.links.useInterfaces(found)
            }
        }
    }
    #endif
}
