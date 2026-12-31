// StandaloneMCPBackend+ANACopyQuit.swift
// AfterTalkMCP
//
// Shared local dual-fork/MacBinary/BinHex/AppleDouble item loader (`loadLocalCopyItem`)
// and MCP backend implementations for:
// - `ana_copy_items`: Authentic ANA 4.0 / ARD 1.x Copy Items (`0x28`/`0x0F`/`0x2A`/`0x02`/`0x2B`)
//   dual-fork push (works even when AppleShare File Sharing is disabled) with optional Copy and Open.
// - `ana_quit_apps`: Authentic ANA 4.0 Quit Applications (`0x41`, 0-byte payload).

#if !os(WASI)
public import AfterTalkDaemon
import Foundation
public import MCP
public import AppleNetworkAssistant
import ClassicMacArchives
import Utilities

/// Shared loader converting a local file, directory, AppleDouble sidecar (`._*`),
/// MacBinary I/II/III (`.bin`), or BinHex 4.0 (`.hqx`) into a dual-fork `ANACopyItem`
/// ready for `ANASession.copyItem(_:)`. Shared by CLI, GUI, and MCP frontends.
public enum ANACopyItemLoader {

    /// Load a local filesystem path into an `ANACopyItem`, automatically unwrapping
    /// MacBinary (`.bin`) and BinHex 4.0 (`.hqx`) files when `unwrapArchives` is `true`,
    /// and preserving native macOS resource forks (`..namedfork/rsrc`), FinderInfo xattrs,
    /// and AppleDouble (`._*`) sidecars.
    public static func load(
        fromLocalPath path: String,
        overrideName: String? = nil,
        overrideType: String? = nil,
        overrideCreator: String? = nil,
        unwrapArchives: Bool = true
    ) throws -> ANACopyItem {
        let expandedPath = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expandedPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw AfterTalkMCPError.invalidArgument("Local path does not exist: \(path)")
        }
        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false

        let type4CC = overrideType.flatMap { $0.isEmpty ? nil : ANACopyItem.fourCC($0) }
        let creator4CC = overrideCreator.flatMap { $0.isEmpty ? nil : ANACopyItem.fourCC($0) }

        if !isDir && unwrapArchives,
           let raw = try? Data(contentsOf: url) {
            if BinHex4.isBinHex(raw), let decoded = try? BinHex4.decode(raw) {
                return fromClassicMacFile(
                    decoded,
                    overrideName: overrideName,
                    overrideType: type4CC,
                    overrideCreator: creator4CC
                )
            }
            if MacBinary.detectVersion(raw) != nil, let decoded = try? MacBinary.decode(raw) {
                return fromClassicMacFile(
                    decoded,
                    overrideName: overrideName,
                    overrideType: type4CC,
                    overrideCreator: creator4CC
                )
            }
        }

        return try ANACopyItem.load(
            fromLocalPath: url.path,
            overrideName: overrideName,
            overrideType: type4CC,
            overrideCreator: creator4CC
        )
    }

    private static func fromClassicMacFile(
        _ file: ClassicMacFile,
        overrideName: String?,
        overrideType: UInt32?,
        overrideCreator: UInt32?
    ) -> ANACopyItem {
        let fi = file.finderInfo
        let fxInfo: Data = (fi.data.count >= 32)
            ? Data(fi.data[16..<32])
            : Data(repeating: 0, count: 16)
        return ANACopyItem(
            name: (overrideName?.isEmpty == false) ? overrideName! : file.filename,
            dataFork: file.dataFork,
            resourceFork: file.resourceFork,
            fileType: overrideType ?? file.fileType.value,
            creator: overrideCreator ?? file.creator.value,
            finderFlags: file.finderFlags.rawValue,
            extendedFinderInfo: fxInfo,
            creationDateMac: file.creationDate.map { ANACopyItem.macTimestamp(from: $0, timeZone: .gmt) }
                ?? ANACopyItem.currentMacTimestamp(),
            modificationDateMac: file.modificationDate.map { ANACopyItem.macTimestamp(from: $0, timeZone: .gmt) }
                ?? ANACopyItem.currentMacTimestamp(),
            isLocked: file.isProtected
        )
    }
}

extension StandaloneMCPBackend {

    // MARK: - ANA Copy Items (`ana_copy_items`)

    /// Push one or more local files/folders (preserving dual forks + FinderInfo, with optional
    /// MacBinary/BinHex unwrapping and Copy & Open) to a remote Classic Mac or ARD workstation
    /// using authentic `0x28`/`0x0F`/`0x2A`/`0x02` wire framing.
    public func anaCopyItems(_ request: ANACopyItemsRequest) async throws -> Value {
        guard !request.localPaths.isEmpty else {
            throw AfterTalkMCPError.invalidArgument("'local_paths' must contain at least one local file or folder path.")
        }

        let dest = ANACopyDestination.parse(request.destination ?? "desktop")
        let policyRaw = (request.conflictPolicy ?? "cancel").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let policy: ANACopyConflictPolicy
        switch policyRaw {
        case "replace", "overwrite":
            policy = .replace
        case "cancel", "fail", "skip", "":
            policy = .cancel
        default:
            throw AfterTalkMCPError.invalidArgument("Invalid conflict_policy '\(request.conflictPolicy ?? "")'. Expected 'cancel' or 'replace'.")
        }

        var items: [ANACopyItem] = []
        items.reserveCapacity(request.localPaths.count)
        for path in request.localPaths {
            let loaded = try ANACopyItemLoader.load(
                fromLocalPath: try resolveLocalPath(path),
                overrideType: request.localPaths.count == 1 ? request.fileType : nil,
                overrideCreator: request.localPaths.count == 1 ? request.creator : nil,
                unwrapArchives: request.unwrapArchives
            )
            items.append(loaded)
        }

        let (managed, createdTemporary, isNew) = try await acquireANASession(
            target: request.target,
            anaSessionID: request.anaSessionID,
            transport: request.transport,
            credentials: request.credentials,
            timeoutSeconds: request.timeoutSeconds,
            keepSession: request.anaSessionID?.isEmpty == false
        )

        let itemsToCopy = items
        do {
            let machineKey = "ana:\(managed.target)"
            let result = try await coordinator.withExclusiveAccess(for: machineKey) {
                try await managed.session.copyItems(
                    itemsToCopy,
                    to: dest,
                    conflictPolicy: policy,
                    copyAndOpen: request.copyAndOpen
                )
            }
            if createdTemporary {
                await managed.session.disconnect()
            }
            return .object([
                "ok": .bool(true),
                "target": .string(managed.target),
                "transport": .string(managed.transportType),
                "destination": .string(result.destination),
                "items_copied": .int(result.itemsCopied),
                "item_names": .array(items.map { .string($0.name) }),
                "data_fork_bytes": .int(Int(result.totalDataForkBytes)),
                "resource_fork_bytes": .int(Int(result.totalResourceForkBytes)),
                "total_bytes": .int(Int(result.totalBytesTransferred)),
                "windows_sent": .int(result.windowsSent),
                "retransmitted_packets": .int(result.retransmittedPackets),
                "opened_after_copy": .bool(result.openedAfterCopy),
                "replaced_existing": .bool(result.replacedExisting),
            ])
        } catch {
            if isNew {
                await endANASession(managed)
            }
            throw error
        }
    }

    // MARK: - ANA Quit Applications (`ana_quit_apps`)

    /// Quit running applications on a Classic Mac (or log out on OS X ARD 1.x) via authentic
    /// ANA 4.0 opcode `0x41` (`Network_Assistant.pef` `FUN_1003a7d8`, `PROC_1003.bin`).
    public func anaQuitApps(
        target: String?,
        anaSessionID: String?,
        appName: String?,
        transport: TransportSpec?,
        credentials: CredentialRef?,
        timeoutSeconds: Double
    ) async throws -> Value {
        if let specificApp = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !specificApp.isEmpty {
            throw AfterTalkMCPError.invalidArgument(
                "Authentic ANA 4.0 wire protocol (opcode 0x41) only supports quitting all running applications on a workstation; omit 'app' to quit all running applications over ANA, or use Program Linking ('ppc_send_event' with event_class='aevt', event_id='quit', port_name='\(specificApp)') to quit a single application by name."
            )
        }

        let (managed, createdTemporary, isNew) = try await acquireANASession(
            target: target,
            anaSessionID: anaSessionID,
            transport: transport,
            credentials: credentials,
            timeoutSeconds: timeoutSeconds,
            keepSession: anaSessionID?.isEmpty == false
        )

        do {
            let machineKey = "ana:\(managed.target)"
            let quitResult = try await coordinator.withExclusiveAccess(for: machineKey) {
                try await managed.session.quitApplications(.allApplications)
            }
            if createdTemporary {
                await managed.session.disconnect()
            }
            return .object([
                "ok": .bool(true),
                "target": .string(managed.target),
                "transport": .string(managed.transportType),
                "scope": .string("all"),
                "status_code": .int(Int(quitResult.statusCode)),
                "message": .string(quitResult.message),
            ])
        } catch {
            if isNew {
                await endANASession(managed)
            }
            throw error
        }
    }
}
#endif
