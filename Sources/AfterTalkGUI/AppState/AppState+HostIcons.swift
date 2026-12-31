// AppState+HostIcons.swift
// AfterTalkGUI
//
// Per-host hardware icon overrides, and icon lookup for Chooser rows.

import Foundation
import CImGui
import AfterTalkClient
import AppleTalkCore
import PAPProtocol
import AppleNetworkAssistant

extension AppState {
    // MARK: - Per-Host Hardware Icon Override Persistence & Chooser Icon Resolution

    /// Persists a manual hardware icon override (`nil` = Automatic) for a Network Map node
    /// keyed by its stable identity (MAC / AppleTalk address / TCP host / hostname).
    func setHardwareIconOverride(_ icon: VintageHardwareIcon?, for node: NetworkMapNode) {
        let store = VintageHardwareIconOverrideStore()
        networkMapState.hardwareIconOverrides = store.setOverride(icon, for: node.hardwareHostIdentity)
    }

    /// Resolves the 16pt display texture for a Chooser AppleShare server row (honoring
    /// manual per-host overrides and automatic vintage Mac detection, falling back cleanly
    /// to the classic `appleShare16` icon when generic).
    func resolvedChooserServerIcon(for row: ChooserServerRow) -> ImTextureID {
        let icons = SystemIconTextures.shared
        let overrides = networkMapState.hardwareIconOverrides
        let resolved: VintageHardwareIcon?

        switch row {
        case .discovered(let srv):
            let identity = VintageHardwareHostIdentity(
                appleTalkAddress: "\(srv.network).\(srv.node)",
                hostname: srv.displayName
            )
            let hint = networkMapState.demoDeviceHints[srv.displayName.lowercased()]
            resolved = VintageHardwareIconOverrideStore.resolveOverride(for: identity, in: overrides)
                ?? VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
                    isDedicatedPrinter: false,
                    machineType: hint?.machineType,
                    displayName: srv.displayName
                )

        case .bonjour(let srv):
            let identity = VintageHardwareHostIdentity(
                tcpHost: srv.resolvedHost,
                hostname: srv.displayName
            )
            resolved = VintageHardwareIconOverrideStore.resolveOverride(for: identity, in: overrides)
                ?? VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
                    isDedicatedPrinter: false,
                    bonjourModel: srv.deviceModel,
                    machineType: srv.machineType,
                    displayName: srv.displayName
                )

        case .slp(let srv):
            let identity = VintageHardwareHostIdentity(
                tcpHost: srv.host,
                hostname: srv.displayName
            )
            let devModel = discovery.bonjour.deviceModel(forHostName: srv.displayName)
                ?? discovery.bonjour.deviceModel(forHostName: srv.serviceName)
            resolved = VintageHardwareIconOverrideStore.resolveOverride(for: identity, in: overrides)
                ?? VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
                    isDedicatedPrinter: false,
                    bonjourModel: devModel,
                    displayName: srv.displayName
                )

        case .saved(let saved):
            let isAT = saved.transportType == "ethertalk"
            let identity = VintageHardwareHostIdentity(
                appleTalkAddress: isAT ? saved.host : nil,
                tcpHost: isAT ? nil : saved.host,
                hostname: saved.name
            )
            resolved = VintageHardwareIconOverrideStore.resolveOverride(for: identity, in: overrides)
                ?? VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
                    isDedicatedPrinter: false,
                    displayName: saved.name
                )

        case .sectionHeader:
            resolved = nil
        }

        if let hw = resolved {
            let tex = icons.vintageHardwareIcon32(for: hw)
            if tex != ImTextureID_Invalid { return tex }
        }
        return icons.appleShare16
    }

    /// Resolves the 16pt display texture for a Chooser Printer row (ImageWriter / StyleWriter /
    /// LaserWriter from NBP type, cached PAP `product`, or manual per-host override).
    func resolvedChooserPrinterIcon(for printer: DiscoveredServer) -> ImTextureID {
        let icons = SystemIconTextures.shared
        let identity = VintageHardwareHostIdentity(
            appleTalkAddress: "\(printer.network).\(printer.node)",
            hostname: printer.displayName
        )
        if let manual = VintageHardwareIconOverrideStore.resolveOverride(
            for: identity,
            in: networkMapState.hardwareIconOverrides
        ) {
            return icons.vintageHardwareIcon32(for: manual)
        }
        let papProduct = (laserWriterUtility.selectedPrinterID == printer.id)
            ? laserWriterUtility.diagnostics?.product
            : nil
        let detected = VintageHardwareIconCatalog.hardwareIconForPrinter(
            nbpTypes: [printer.type],
            papProduct: papProduct,
            displayName: printer.displayName
        )
        switch detected {
        case .imageWriter:
            return icons.imageWriter16 != ImTextureID_Invalid ? icons.imageWriter16 : icons.imageWriter32
        case .styleWriter:
            return icons.styleWriter16 != ImTextureID_Invalid ? icons.styleWriter16 : icons.styleWriter32
        case .laserWriter:
            return icons.laserWriter16 != ImTextureID_Invalid ? icons.laserWriter16 : icons.laserWriter32
        default:
            return icons.vintageHardwareIcon32(for: detected)
        }
    }

    /// Resolves the 14–16pt display texture for a Chooser Remote Control computer row.
    func resolvedChooserRemoteHostIcon(for host: RemoteControlHost) -> ImTextureID {
        let icons = SystemIconTextures.shared
        let net = host.anaEndpoint?.network ?? host.timbuktuEndpoint?.network ?? host.programLinkingEndpoint?.network
        let nd = host.anaEndpoint?.node ?? host.timbuktuEndpoint?.node ?? host.programLinkingEndpoint?.node
        let atAddr = net.flatMap { n in nd.map { "\(n).\($0)" } }
        let ip = host.anaEndpoint?.ipAddress ?? host.timbuktuEndpoint?.ipAddress ?? host.programLinkingEndpoint?.ipAddress
        let matchedANA = anaMachine(for: host)
        let identity = VintageHardwareHostIdentity(
            macAddress: matchedANA?.inventory?.macAddress,
            appleTalkAddress: atAddr,
            tcpHost: ip,
            hostname: host.name
        )
        if let manual = VintageHardwareIconOverrideStore.resolveOverride(
            for: identity,
            in: networkMapState.hardwareIconOverrides
        ) {
            return icons.vintageHardwareIcon32(for: manual)
        }
        let hint = networkMapState.demoDeviceHints[host.name.lowercased()]
        if let detected = VintageHardwareIconCatalog.detectAutomaticHardwareIcon(
            isDedicatedPrinter: false,
            bonjourModel: discovery.bonjour.deviceModel(forHostName: host.name),
            machineType: matchedANA?.inventory?.machineModel ?? hint?.machineType,
            displayName: host.name
        ) {
            return icons.vintageHardwareIcon32(for: detected)
        }
        return icons.monitor16
    }
}
