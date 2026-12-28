// AppState+Toolbar.swift
// AfterTalkGUI
//
// Unified toolbar customization persistence, live service status snapshots,
// and 1-click service toggle helpers shared by ToolbarScreen and StatusBarController.

import Foundation
import AfterTalkClient
import SwiftImGui
import AppleTalkP2P

extension AppState {
    // MARK: - Customize Toolbar Window

    func openCustomizeToolbarDialog() {
        showCustomizeToolbar = true
        SetWindowFocus.now(AfterTalkWindowID.customizeToolbar)
    }

    // MARK: - Pinned Toolbar Services Persistence

    func isToolbarServicePinned(_ service: ToolbarServiceButton) -> Bool {
        pinnedToolbarServices.contains(service)
    }

    func setToolbarServicePinned(_ service: ToolbarServiceButton, pinned: Bool) {
        if pinned {
            pinnedToolbarServices.insert(service)
        } else {
            pinnedToolbarServices.remove(service)
        }
        ToolbarServiceButton.savePinned(pinnedToolbarServices)
    }

    /// Unions `services` into the persisted pinned set (called when the Setup Assistant finishes).
    func pinToolbarServices(_ services: Set<ToolbarServiceButton>) {
        guard !services.isEmpty else { return }
        pinnedToolbarServices.formUnion(services)
        ToolbarServiceButton.savePinned(pinnedToolbarServices)
    }

    func resetPinnedToolbarServicesToDefaults() {
        pinnedToolbarServices = ToolbarServiceButton.defaultPinned
        ToolbarServiceButton.savePinned(pinnedToolbarServices)
    }

    // MARK: - Unified Service Runtime State & Visibility

    /// Live runtime status for a single service button (used by both ToolbarScreen and StatusBarController).
    func runtimeState(for service: ToolbarServiceButton) -> ToolbarServiceRuntimeState {
        switch service {
        case .appleShare:
            let s = fileSharingService
            let canToggle = s.isRunning || s.isStarting || !s.volumes.isEmpty
            return ToolbarServiceRuntimeState(
                isRunning: s.isRunning,
                isStarting: s.isStarting,
                hasError: !s.errorMessage.isEmpty,
                pendingBadgeCount: 0,
                canToggle: canToggle
            )

        case .printing:
            let p = printSharingService
            let printIfaces = printSharingInterfaces
            let hasAnyPrinter = !p.enabledPrinterTypes.isEmpty || p.enableLPR
            let canToggle = p.isRunning || p.isStarting
                || (hasAnyPrinter && (!printIfaces.isEmpty || p.enableLPR) && p.currentOutputMode != nil)
            return ToolbarServiceRuntimeState(
                isRunning: p.isRunning,
                isStarting: p.isStarting,
                hasError: !p.errorMessage.isEmpty,
                pendingBadgeCount: 0,
                canToggle: canToggle
            )

        case .peers:
            let snap = p2pService.snapshot
            return ToolbarServiceRuntimeState(
                isRunning: snap.isRunning,
                isStarting: p2pService.isStarting,
                hasError: !p2pService.errorMessage.isEmpty,
                pendingBadgeCount: snap.pendingRequestCount,
                canToggle: true
            )

        case .proxy:
            let p = retroProxyService
            let canToggle = p.isAnyRunning || p.isAnyStarting || p.canStartAny
            return ToolbarServiceRuntimeState(
                isRunning: p.isAnyRunning,
                isStarting: p.isAnyStarting,
                hasError: p.hasAnyError,
                pendingBadgeCount: 0,
                canToggle: canToggle
            )

        case .router:
            let r = routerService
            let canToggle = r.isRunning || r.isStarting
                || !r.ports.isEmpty || !selectedInterfaceName.isEmpty || !availableInterfaces.isEmpty
            return ToolbarServiceRuntimeState(
                isRunning: r.isRunning,
                isStarting: r.isStarting,
                hasError: !r.errorMessage.isEmpty,
                pendingBadgeCount: 0,
                canToggle: canToggle
            )

        case .macIP:
            let m = macIPGatewayService
            let ifaces = printSharingInterfaces
            let canToggle = m.isRunning || m.isStarting
                || (!ifaces.isEmpty && m.parsedSubnet != nil && m.parsedDNS != nil)
            return ToolbarServiceRuntimeState(
                isRunning: m.isRunning,
                isStarting: m.isStarting,
                hasError: !m.errorMessage.isEmpty,
                pendingBadgeCount: 0,
                canToggle: canToggle
            )

        case .time:
            let t = timeServerService
            let ifaces = printSharingInterfaces
            let validTimeLord = !t.enableTimeLord || !ifaces.isEmpty
            let effectiveSNTP = PlatformBridge.supportsDesktopServices && t.enableSNTP
            let validSNTP = !effectiveSNTP || t.parsedSNTPPort != nil
            let canToggle = t.isRunning || t.isStarting
                || ((t.enableTimeLord || effectiveSNTP) && validTimeLord && validSNTP)
            return ToolbarServiceRuntimeState(
                isRunning: t.isRunning,
                isStarting: t.isStarting,
                hasError: !t.errorMessage.isEmpty,
                pendingBadgeCount: 0,
                canToggle: canToggle
            )

        case .netBoot:
            let n = netBootService
            let canToggle = n.isRunning || n.isStarting || n.canStart
            return ToolbarServiceRuntimeState(
                isRunning: n.isRunning,
                isStarting: n.isStarting,
                hasError: !n.errorMessage.isEmpty,
                pendingBadgeCount: 0,
                canToggle: canToggle
            )

        case .dialIn:
            let a = arapService
            let canToggle = a.isRunning || a.isStarting || a.canStart
            return ToolbarServiceRuntimeState(
                isRunning: a.isRunning,
                isStarting: a.isStarting,
                hasError: !a.errorMessage.isEmpty,
                pendingBadgeCount: 0,
                canToggle: canToggle
            )

        case .mcp:
            let m = mcpService
            return ToolbarServiceRuntimeState(
                isRunning: m.isListening,
                isStarting: false,
                hasError: !m.errorMessage.isEmpty,
                pendingBadgeCount: m.pendingApprovals.count,
                canToggle: true
            )
        }
    }

    /// Snapshot map of runtime states for all 10 services.
    var allToolbarServiceStates: [ToolbarServiceButton: ToolbarServiceRuntimeState] {
        var result: [ToolbarServiceButton: ToolbarServiceRuntimeState] = [:]
        result.reserveCapacity(ToolbarServiceButton.allCases.count)
        for service in ToolbarServiceButton.allCases {
            result[service] = runtimeState(for: service)
        }
        return result
    }

    /// Ordered list of services currently shown on the floating toolbar AND in the menu bar's Services section.
    var visibleToolbarServices: [ToolbarServiceButton] {
        ToolbarServiceButton.visibleServices(
            pinned: pinnedToolbarServices,
            states: allToolbarServiceStates
        )
    }

    // MARK: - 1-Click Service Start/Stop Toggle (Shared by Toolbar & Menu Bar)

    func toggleService(_ service: ToolbarServiceButton) {
        switch service {
        case .appleShare:
            if fileSharingService.isRunning || fileSharingService.isStarting {
                fileSharingService.stop()
            } else {
                let iface = fileSharingService.selectedInterface.isEmpty
                    ? selectedInterfaceName
                    : fileSharingService.selectedInterface
                fileSharingService.start(
                    availableInterfaces: availableInterfaces,
                    useXPC: shouldUseHelper(forInterface: iface)
                )
            }

        case .printing:
            if printSharingService.isRunning || printSharingService.isStarting {
                printSharingService.stop()
            } else {
                let printIfaces = printSharingInterfaces
                let iface = (!printSharingService.selectedInterface.isEmpty && printIfaces.contains(printSharingService.selectedInterface))
                    ? printSharingService.selectedInterface
                    : (selectedInterfaceName.isEmpty ? (printIfaces.first ?? "") : selectedInterfaceName)
                printSharingService.start(
                    availableInterfaces: printIfaces,
                    useXPC: shouldUseHelper(forInterface: iface)
                )
            }

        case .peers:
            if p2pService.snapshot.isRunning || p2pService.isStarting {
                p2pService.stop()
            } else {
                p2pService.start()
            }

        case .proxy:
            if retroProxyService.isAnyRunning || retroProxyService.isAnyStarting {
                retroProxyService.stopAll()
            } else {
                retroProxyService.startEnabled()
            }

        case .router:
            if routerService.isRunning || routerService.isStarting {
                routerService.stop()
            } else {
                routerService.ensureDefaultPorts(defaultInterface: selectedInterfaceName)
                routerService.start()
            }

        case .macIP:
            if macIPGatewayService.isRunning || macIPGatewayService.isStarting {
                macIPGatewayService.stop()
            } else {
                let ifaces = printSharingInterfaces
                let iface = (!macIPGatewayService.selectedInterface.isEmpty && ifaces.contains(macIPGatewayService.selectedInterface))
                    ? macIPGatewayService.selectedInterface
                    : (selectedInterfaceName.isEmpty ? (ifaces.first ?? "") : selectedInterfaceName)
                macIPGatewayService.start(
                    availableInterfaces: ifaces,
                    useXPC: shouldUseHelper(forInterface: iface)
                )
            }

        case .time:
            if timeServerService.isRunning || timeServerService.isStarting {
                timeServerService.stop()
            } else {
                let ifaces = printSharingInterfaces
                let iface = (!timeServerService.selectedInterface.isEmpty && ifaces.contains(timeServerService.selectedInterface))
                    ? timeServerService.selectedInterface
                    : (selectedInterfaceName.isEmpty ? (ifaces.first ?? "") : selectedInterfaceName)
                timeServerService.start(
                    availableInterfaces: ifaces,
                    useXPC: shouldUseHelper(forInterface: iface)
                )
            }

        case .netBoot:
            if netBootService.isRunning || netBootService.isStarting {
                netBootService.stop()
            } else {
                netBootService.start()
            }

        case .dialIn:
            if arapService.isRunning || arapService.isStarting {
                arapService.stop()
            } else {
                arapService.start(attachedRouter: routerService.activeRouter)
            }

        case .mcp:
            if mcpService.isListening {
                mcpService.stop()
            } else {
                mcpService.start(appState: self)
            }
        }
    }
}
