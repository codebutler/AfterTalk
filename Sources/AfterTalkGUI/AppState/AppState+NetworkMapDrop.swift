// AppState+NetworkMapDrop.swift
// AfterTalkGUI
//
// Drag-and-drop routing, hit-testing, and action execution for Network Map nodes
// (external OS drops across macOS / Linux SDL3 / WASI and in-app drags from
// FileBrowserScreen & DiskImageBrowserScreen).

import Foundation
import SwiftImGui
import AfterTalkClient
import AFPProtocol
import AFPServer
import AppleTalkCore
import AppleNetworkAssistant
import ClassicMacArchives
import PAPProtocol
import TimbuktuProtocol
import ClassicMacFormats
import Shared
import Utilities

// MARK: - Pending Drop Dialog Models

/// A file of this computer that was dropped on a printer, or the temporary copy of one from elsewhere.
struct NetworkMapPrintFile {
    let url: URL
    let name: String
    let size: Int64
    let isTemporary: Bool
}

/// Files that were dropped on a printer and wait for the Print dialog.
@MainActor
final class NetworkMapPendingPrintDrop {
    let printer: DiscoveredServer
    let nodeTitle: String
    let files: [NetworkMapPrintFile]
    /// How many other items were dropped that can't be printed.
    let skippedCount: Int
    @State var isOpen: Bool = true

    init(printer: DiscoveredServer, nodeTitle: String, files: [NetworkMapPrintFile], skippedCount: Int = 0) {
        self.printer = printer
        self.nodeTitle = nodeTitle
        self.files = files
        self.skippedCount = skippedCount
    }

    var fileNames: String {
        guard files.count > 1, let first = files.first else { return files.first?.name ?? "" }
        return "\(first.name) and \(PlatinumForm.plural(files.count - 1, "other file"))"
    }

    var totalSize: Int64 { files.reduce(0) { ForkLengths.sum($0, $1.size) } }
}

/// Files that were dropped on a server with several open volumes, until one is chosen.
@MainActor
final class NetworkMapPendingVolumePicker {
    let nodeID: String
    let serverName: String
    let candidateSessions: [BrowserSession]
    let externalURLs: [URL]
    let inAppPayload: ActiveDragPayload?
    @State var selectedIndex: Int32 = 0
    @State var isOpen: Bool = true

    init(
        nodeID: String,
        serverName: String,
        candidateSessions: [BrowserSession],
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?
    ) {
        self.nodeID = nodeID
        self.serverName = serverName
        self.candidateSessions = candidateSessions
        self.externalURLs = externalURLs
        self.inAppPayload = inAppPayload
    }
}

/// Files that were dropped on a server without a login, which are copied after it.
@MainActor
struct NetworkMapPendingAFPDrop {
    let externalURLs: [URL]
    let inAppPayload: ActiveDragPayload?
    /// The Bonjour name of a server whose address has to be looked up before the login.
    var awaitedBonjourName: String?
    /// The server that the drop waits for, once the login to it has begun.
    private(set) var selection: ServerSelection?

    /// The drop when the login to `selection` begins. `nil` if that is not the server it is for.
    func following(loginTo selection: ServerSelection) -> Self? {
        if let own = self.selection {
            return own.transport == selection.transport ? self : nil
        }
        if let awaitedBonjourName, awaitedBonjourName != selection.bonjourName { return nil }
        var drop = self
        drop.selection = selection
        return drop
    }
}

extension NetworkMapNode {
    /// Whether `transport` leads to this node. `nil` if the node has no address of that kind.
    func hasAddress(of transport: ServerSelection.Transport) -> Bool? {
        if case .tcp(let host, _) = transport.network {
            guard let tcpHost, !tcpHost.isEmpty else { return nil }
            return tcpHost.caseInsensitiveCompare(host) == .orderedSame
        }
        guard let address = transport.address, let network = appleTalkNetwork, let node = appleTalkNode else { return nil }
        guard address.network == network, address.node == node else { return false }
        // Two networks can use the same numbers.
        guard let interfaceName, !interfaceName.isEmpty else { return true }
        return AppleTalkLinks.link(interface: interfaceName).map(NetworkTransport.appleTalk) == transport.network
    }
}

/// Disk images that were dropped on the Network Map and wait for an answer.
@MainActor
final class NetworkMapPendingDiskImageDrop {
    let urls: [URL]
    @State var isOpen: Bool = true

    init(urls: [URL]) {
        self.urls = urls
    }
}

/// Entry displayed inside the Classic Mac Platinum Archive Inspector modal.
struct NetworkMapArchiveEntryRow: Equatable, Sendable {
    let name: String
    let isDirectory: Bool
    let dataSize: Int64
    let resourceSize: Int64
    let fileType: String
    let creator: String
}

/// An archive that was dropped on the Network Map, and what is in it.
@MainActor
final class NetworkMapPendingArchiveDrop {
    let fileURL: URL
    let archiveName: String
    let formatLabel: String
    let entries: [NetworkMapArchiveEntryRow]
    let rawArchiveData: Data
    let archiveFormat: ClassicMacArchiveFormat
    @State var statusMessage: String = ""
    @State var isOpen: Bool = true

    init(
        fileURL: URL,
        archiveName: String,
        formatLabel: String,
        entries: [NetworkMapArchiveEntryRow],
        rawArchiveData: Data,
        archiveFormat: ClassicMacArchiveFormat
    ) {
        self.fileURL = fileURL
        self.archiveName = archiveName
        self.formatLabel = formatLabel
        self.entries = entries
        self.rawArchiveData = rawArchiveData
        self.archiveFormat = archiveFormat
    }
}

// MARK: - AppState Network Map Drop Routing

extension AppState {
    /// Returns all currently open, writable `BrowserSession` windows targeting the same host as `node`.
    func matchingOpenAFPSessions(for node: NetworkMapNode) -> [BrowserSession] {
        browserSessions.filter { $0.isOpen && !$0.isReadOnly && isBrowserSession($0, matchingNode: node) }
    }

    /// True if `session` belongs to the same host represented by `node`.
    func isBrowserSession(_ session: BrowserSession, matchingNode node: NetworkMapNode) -> Bool {
        let selection = clientContexts[ObjectIdentifier(session.client)]?.selection
        if let transport = selection?.transport, let isSame = node.hasAddress(of: transport) { return isSame }
        // The names say who it is only when the addresses can't.
        let title = node.title.lowercased()
        return session.serverName.lowercased() == title || selection?.name.lowercased() == title
    }

    /// Builds the live `NetworkMapDropContext` for `node` used by `NetworkMapDropResolver`.
    func networkMapDropContext(
        for node: NetworkMapNode,
        sourceAFPSession: BrowserSession? = nil
    ) -> NetworkMapDropContext {
        let writableLocalFolder = fileSharingService.volumes.first { vol in
            vol.kind == .folder && !vol.isReadOnly && !vol.path.isEmpty && !vol.path.hasPrefix("fsa://")
        }
        let openSessions = matchingOpenAFPSessions(for: node)
        let preferredOpen = openSessions.first(where: { $0 === _focusedSession }) ?? openSessions.first
        let hasSaved = savedServerStore.servers.contains { saved in
            saved.name.lowercased() == node.title.lowercased()
        }
        let sameSource = sourceAFPSession.map { isBrowserSession($0, matchingNode: node) } ?? false

        return NetworkMapDropContext(
            isLocalFileSharingRunning: fileSharingService.isRunning,
            hasLocalSharedFolder: writableLocalFolder != nil,
            hasOpenAFPVolumeForNode: preferredOpen != nil,
            openAFPVolumeTitle: preferredOpen?.volumeName,
            hasSavedAFPServerForNode: hasSaved,
            isSourceSameAFPNode: sameSource
        )
    }

    /// Builds a `NetworkMapDropPayloadSummary` for an array of local OS file URLs.
    func makeDropPayloadSummary(for urls: [URL]) -> NetworkMapDropPayloadSummary {
        let items: [NetworkMapDroppedItem] = urls.map { url in
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            return NetworkMapDroppedItem(
                filename: url.lastPathComponent,
                isDirectory: exists && isDir.boolValue
            )
        }
        return NetworkMapDropPayloadSummary(source: .externalOSFiles, items: items)
    }

    /// Attempts to handle an OS-level external file drop onto the Network Map window.
    /// Returns `true` if the drop landed on a droppable Network Map node and was handled.
    @discardableResult
    func handleExternalFileDropOnNetworkMap(
        urls: [URL],
        windowKey: String?,
        position: ImVec2?
    ) -> Bool {
        guard !urls.isEmpty,
              showMainWindow,
              !isMainWindowCompact,
              mainWindowViewMode == .map,
              let position,
              let transform = networkMapState.lastViewportTransform,
              let layout = networkMapState.lastRenderedLayout else {
            return false
        }
        if let windowKey, windowKey != AfterTalkWindowID.main {
            return false
        }

        let hitPoint = NetworkMapPoint(x: Double(position.x), y: Double(position.y))
        guard let hitLayout = NetworkMapDropHitTester.hitTestNode(
            atScreenPoint: hitPoint,
            in: layout,
            transform: transform
        ) else {
            return false
        }

        let node = hitLayout.node
        let payload = makeDropPayloadSummary(for: urls)
        let context = networkMapDropContext(for: node)
        guard let action = NetworkMapDropResolver.resolveAction(
            for: node,
            payload: payload,
            context: context
        ) else {
            return false
        }

        networkMapState.selectedNodeID = node.id
        networkMapState.hoveredDropAction = nil
        networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
        executeNetworkMapDropAction(action, on: node, externalURLs: urls, inAppPayload: nil)
        return true
    }

    /// Attempts to handle an in-app drop (from `FileBrowserScreen` or `DiskImageBrowserScreen`)
    /// onto the currently hovered Network Map node. Returns `true` if handled.
    @discardableResult
    func handleInAppDropOnNetworkMap(payload: ActiveDragPayload) -> Bool {
        guard showMainWindow,
              !isMainWindowCompact,
              mainWindowViewMode == .map,
              let action = networkMapState.hoveredDropAction,
              let layout = networkMapState.lastRenderedLayout,
              let node = layout.nodes.first(where: { $0.id == action.targetNodeID })?.node else {
            return false
        }

        networkMapState.selectedNodeID = node.id
        networkMapState.hoveredDropAction = nil
        networkMapState.firePulse(toNodeID: node.id, layout: layout, roundTrip: true)
        executeNetworkMapDropAction(action, on: node, externalURLs: [], inAppPayload: payload)
        return true
    }

    /// Unified completion handler for in-app drags originating from an AFP File Browser
    /// (Icon or List View) or a Disk Image Browser (Icon or List View).
    /// Checks Network Map nodes first, then open writable AFP File Browser windows
    /// (supporting same-volume move, cross-volume/cross-server copy, and disk-image-to-AFP copy).
    @discardableResult
    func completeInAppDragDrop(payload: ActiveDragPayload) -> Bool {
        guard !payload.items.isEmpty else { return false }

        // 1. Drop onto a hovered droppable Network Map node
        if handleInAppDropOnNetworkMap(payload: payload) {
            return true
        }

        // 2. Drop onto another open writable AFP File Browser window (same or different server/volume!)
        guard let target = Self.crossWindowDropTarget(for: payload, among: browserSessions) else { return false }
        deliverDrop(externalURLs: [], inAppPayload: payload, into: target)
        return true
    }

    /// The browser window that would take `payload` if it were dropped now: the window that is
    /// visibly under the pointer, if it is a writable browser other than the source.
    ///
    /// A browser window hidden behind the one under the pointer is never the target. Highlight and
    /// drop both ask here, so they cannot disagree.
    static func crossWindowDropTarget(
        for payload: ActiveDragPayload,
        among sessions: [BrowserSession],
        isPointerOver: (BrowserSession) -> Bool = { UI.isPointerOverWindow(key: "###browser_\($0.id)") }
    ) -> BrowserSession? {
        guard let target = sessions.first(where: { $0.isOpen && isPointerOver($0) }),
              target !== payload.sourceSession,
              !target.isReadOnly else {
            return nil
        }
        return target
    }

    /// True if `targetSession` is currently hovered by an in-app cross-window drag payload
    /// that can be moved or copied into it.
    func isSessionHoveredByCrossWindowDrag(_ targetSession: BrowserSession) -> Bool {
        guard let drag = activeDrag else { return false }
        return Self.crossWindowDropTarget(for: drag, among: browserSessions) === targetSession
    }

    /// Dispatches a resolved `NetworkMapDropAction` for either external OS files or an in-app drag payload.
    func executeNetworkMapDropAction(
        _ action: NetworkMapDropAction,
        on node: NetworkMapNode,
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?
    ) {
        switch action {
        case .printToPrinter:
            handleDropOntoPrinter(node: node, externalURLs: externalURLs, inAppPayload: inAppPayload)

        case .uploadToOpenAFPVolume:
            handleDropOntoOpenAFPMac(node: node, externalURLs: externalURLs, inAppPayload: inAppPayload)

        case .uploadToAFPServer:
            handleDropOntoClosedAFPMac(node: node, externalURLs: externalURLs, inAppPayload: inAppPayload)

        case .copyViaANA:
            handleDropOntoANAMac(node: node, externalURLs: externalURLs, inAppPayload: inAppPayload)

        case .openDiskImage:
            handleDropDiskImagesOntoHub(externalURLs: externalURLs, inAppPayload: inAppPayload)

        case .inspectArchive:
            handleDropArchiveOntoHub(externalURLs: externalURLs, inAppPayload: inAppPayload)

        case .shareViaAfterTalk:
            handleDropShareOntoHub(externalURLs: externalURLs, inAppPayload: inAppPayload)
        }
    }

    // MARK: - Printer Node Drop

    private func resolvePrinterServer(for node: NetworkMapNode) -> DiscoveredServer? {
        if let printer = networkMapPrinter(for: node) { return printer }
        if let net = node.appleTalkNetwork, let nd = node.appleTalkNode {
            let nbpType = node.rawServiceNames.first(where: { PrinterDrivers.driver(forNBPType: $0) != nil })
                ?? "LaserWriter"
            return DiscoveredServer(
                object: node.title,
                type: nbpType,
                zone: node.zone.isEmpty ? "*" : node.zone,
                network: net,
                node: nd,
                socket: 129,
                interface: node.interfaceName ?? links.defaultInterface
            )
        }
        return nil
    }

    private func handleDropOntoPrinter(
        node: NetworkMapNode,
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?
    ) {
        guard let printer = resolvePrinterServer(for: node) else {
            showError(title: "Printer Unavailable", message: "Could not resolve an AppleTalk address for \"\(node.title)\".")
            return
        }

        if !externalURLs.isEmpty {
            let files = externalURLs.compactMap { url -> NetworkMapPrintFile? in
                var isDir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                guard NetworkMapDroppedFileClassifier.isPrintableCandidate(
                    filename: url.lastPathComponent, isDirectory: exists && isDir.boolValue
                ) else { return nil }
                let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
                return NetworkMapPrintFile(
                    url: url, name: url.lastPathComponent, size: size?.int64Value ?? 0, isTemporary: false
                )
            }
            openPrintDropDialog(
                printer: printer, nodeTitle: node.title, files: files, skippedCount: externalURLs.count - files.count
            )
            return
        }

        // In-app drag onto a printer: stage the printable files locally and open Print dialog
        guard let payload = inAppPayload else { return }
        let items = payload.items.filter {
            NetworkMapDroppedFileClassifier.isPrintableCandidate(filename: $0.name, isDirectory: $0.isDirectory)
        }
        Task { @MainActor [weak self] in
            var files: [NetworkMapPrintFile] = []
            do {
                for item in items {
                    guard let self else { break }
                    let staged = try await self.stageInAppItem(item: item, from: payload.source)
                    files.append(NetworkMapPrintFile(
                        url: staged.url, name: item.name, size: staged.size, isTemporary: true
                    ))
                }
                guard let self else { throw CancellationError() }
                self.openPrintDropDialog(
                    printer: printer, nodeTitle: node.title, files: files,
                    skippedCount: payload.items.count - files.count
                )
            } catch {
                for file in files { StagedItem.remove(at: file.url) }
                self?.showError(
                    title: "Could Not Prepare File for Printing",
                    message: PlatinumForm.friendlyError(error)
                )
            }
        }
    }

    func openPrintDropDialog(
        printer: DiscoveredServer, nodeTitle: String, files: [NetworkMapPrintFile], skippedCount: Int = 0
    ) {
        guard !files.isEmpty else { return }
        // The dialog of an earlier drop may still be open.
        cancelPendingNetworkMapPrint()
        networkMapState.pendingPrintDrop = NetworkMapPendingPrintDrop(
            printer: printer, nodeTitle: nodeTitle, files: files, skippedCount: skippedCount
        )
        SetWindowFocus.now(AfterTalkWindowID.networkMapPrintDrop)
    }

    func confirmPendingNetworkMapPrint() {
        guard let pending = networkMapState.pendingPrintDrop else { return }
        let printer = pending.printer
        networkMapState.pendingPrintDrop = nil
        if let idx = chooserPrinters.printers.firstIndex(where: { $0.id == printer.id }) {
            chooserPrinters.select(at: Int32(idx))
        }
        for file in pending.files {
            chooserPrinters.printFile(file.url, to: printer) {
                if file.isTemporary { StagedItem.remove(at: file.url) }
            }
        }
    }

    func cancelPendingNetworkMapPrint() {
        for file in networkMapState.pendingPrintDrop?.files ?? [] where file.isTemporary {
            StagedItem.remove(at: file.url)
        }
        networkMapState.pendingPrintDrop = nil
    }

    // MARK: - AFP Mac Node Drops (Open Volume, Volume Picker, or Connect-then-Upload)

    private func handleDropOntoOpenAFPMac(
        node: NetworkMapNode,
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?
    ) {
        let candidates = matchingOpenAFPSessions(for: node)
        guard !candidates.isEmpty else {
            handleDropOntoClosedAFPMac(node: node, externalURLs: externalURLs, inAppPayload: inAppPayload)
            return
        }

        // Deduplicate by unique volume (if two folders of the same volume are open, prefer focused or root)
        if candidates.count == 1, let target = candidates.first {
            deliverDrop(externalURLs: externalURLs, inAppPayload: inAppPayload, into: target)
            return
        }

        if let focused = _focusedSession, candidates.contains(where: { $0 === focused }) {
            deliverDrop(externalURLs: externalURLs, inAppPayload: inAppPayload, into: focused)
            return
        }

        // Multiple open volumes exist for this host and none is focused -> prompt cleanly!
        networkMapState.pendingVolumePicker = NetworkMapPendingVolumePicker(
            nodeID: node.id,
            serverName: node.title,
            candidateSessions: candidates,
            externalURLs: externalURLs,
            inAppPayload: inAppPayload
        )
        SetWindowFocus.now(AfterTalkWindowID.networkMapVolumePicker)
    }

    private func handleDropOntoClosedAFPMac(
        node: NetworkMapNode,
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?
    ) {
        // The login can begin later than now only for a server found with Bonjour.
        let bonjour = node.afpTransportKind == "bonjour"
            ? discovery.bonjourServers.first { $0.id == node.afpServerID } : nil
        networkMapState.pendingAFPDropAfterConnect = NetworkMapPendingAFPDrop(
            externalURLs: externalURLs,
            inAppPayload: inAppPayload,
            awaitedBonjourName: bonjour?.serviceName
        )
        connectNetworkMapNodeAFP(node)
        // No login has begun and none will, for example because the server has no method that AfterTalk knows.
        if let pending = networkMapState.pendingAFPDropAfterConnect, pending.selection == nil,
           pending.awaitedBonjourName == nil || bonjour?.hasCompatibleUAM != true {
            networkMapState.pendingAFPDropAfterConnect = nil
        }
    }

    /// Completes any deferred Network Map drop waiting for a newly opened AFP volume session.
    func consumePendingNetworkMapAFPDropIfMatching(session: BrowserSession) {
        guard let pending = networkMapState.pendingAFPDropAfterConnect,
              let selection = clientContexts[ObjectIdentifier(session.client)]?.selection,
              selection.transport == pending.selection?.transport else { return }
        guard !session.isReadOnly else {
            networkMapState.pendingAFPDropAfterConnect = nil
            showError(
                title: "Volume Is Read-Only",
                message: "\"\(session.volumeName)\" was opened read-only and cannot accept dropped files."
            )
            return
        }
        networkMapState.pendingAFPDropAfterConnect = nil
        deliverDrop(
            externalURLs: pending.externalURLs,
            inAppPayload: pending.inAppPayload,
            into: session
        )
    }

    /// Transfers external OS URLs or in-app dragged items into a specific writable AFP `BrowserSession`.
    func deliverDrop(
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?,
        into targetSession: BrowserSession
    ) {
        SetWindowFocus.now("###browser_\(targetSession.id)")
        if !externalURLs.isEmpty {
            targetSession.uploadURLs(externalURLs, autoDecodeArchives: autoDecodeArchivesOnUpload)
            return
        }
        guard let payload = inAppPayload else { return }
        switch payload.source {
        case .afpBrowser(let srcSession):
            if ObjectIdentifier(srcSession.client) == ObjectIdentifier(targetSession.client)
                && srcSession.volumeID == targetSession.volumeID {
                targetSession.moveItems(
                    payload.items,
                    to: targetSession.currentDirectoryID,
                    sourceSession: srcSession
                )
            } else {
                targetSession.pasteItems(from: FileClipboard(
                    client: srcSession.client,
                    volumeID: srcSession.volumeID,
                    items: payload.items
                ))
            }
        case .diskImage(let diskSession):
            diskSession.copyItems(payload.items, to: targetSession)
        }
    }

    // MARK: - ANA Copy Items Fallback Drops

    private func handleDropOntoANAMac(
        node: NetworkMapNode,
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?
    ) {
        let host = remoteControlHost(for: node)
        guard let machine = host.flatMap({ anaMachine(for: $0) }) else {
            showError(
                title: "Apple Network Assistant Unavailable",
                message: "Could not locate an Apple Network Assistant endpoint for \"\(node.title)\"."
            )
            return
        }

        let count = externalURLs.isEmpty ? inAppPayload?.items.count ?? 0 : externalURLs.count
        guard count <= 1 else {
            showError(
                title: "Only One Item at a Time",
                message: "Network Assistant copies one file or folder at a time, so nothing was copied to "
                    + "\"\(node.title)\". Put the items in a folder on this computer and drop that."
            )
            return
        }

        if let firstURL = externalURLs.first {
            anaService.setCopySource(firstURL)
            networkMapState.dropANACopyTarget = machine
            networkMapState.showDropANACopyModal = true
            return
        }

        if let payload = inAppPayload, let firstItem = payload.items.first {
            stageInAppItem(
                item: firstItem, from: payload.source, errorTitle: "Could Not Prepare Item"
            ) { [self] staged in
                anaService.setCopySource(staged.url, isStaged: true)
                networkMapState.dropANACopyTarget = machine
                networkMapState.showDropANACopyModal = true
            }
        }
    }

    // MARK: - Center AfterTalk Hub Drops

    private func handleDropDiskImagesOntoHub(
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?
    ) {
        let diskURLs = externalURLs.filter {
            NetworkMapDroppedFileClassifier.classify(filename: $0.lastPathComponent) == .diskImage
        }
        if !diskURLs.isEmpty {
            if fileSharingService.isRunning {
                networkMapState.pendingDiskImageDrop = NetworkMapPendingDiskImageDrop(urls: diskURLs)
                SetWindowFocus.now(AfterTalkWindowID.networkMapDiskImageDrop)
            } else {
                for url in diskURLs {
                    openLocalDiskImage(url: url)
                }
            }
            return
        }

        if let payload = inAppPayload,
           let item = payload.items.first(where: {
               NetworkMapDroppedFileClassifier.classify(filename: $0.name, isDirectory: $0.isDirectory) == .diskImage
           }) {
            if case .afpBrowser(let srcSession) = payload.source {
                srcSession.openDiskImages([item], appState: self)
            } else {
                stageInAppItem(
                    item: item, from: payload.source, errorTitle: "Could Not Open Disk Image"
                ) { [self] staged in
                    let opening = openLocalDiskImage(url: staged.url)
                    Task {
                        await opening.value
                        StagedItem.remove(at: staged.url)
                    }
                }
            }
        }
    }

    private func handleDropArchiveOntoHub(
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?
    ) {
        if let firstArchive = externalURLs.first(where: {
            NetworkMapDroppedFileClassifier.classify(filename: $0.lastPathComponent) == .classicArchive
        }) {
            inspectLocalClassicArchive(url: firstArchive)
            return
        }

        if let payload = inAppPayload,
           let item = payload.items.first(where: {
               NetworkMapDroppedFileClassifier.classify(filename: $0.name, isDirectory: $0.isDirectory) == .classicArchive
           }) {
            stageInAppItem(
                item: item, from: payload.source, errorTitle: "Could Not Open Archive"
            ) { [self] staged in
                inspectLocalClassicArchive(url: staged.url, displayName: item.name) {
                    StagedItem.remove(at: staged.url)
                }
            }
        }
    }

    /// Largest local archive read into memory for inspection.
    nonisolated private static let maximumArchiveBytes: Int64 = 128 * 1024 * 1024

    /// Read and list a local archive in the background, then show the archive window.
    /// - Parameter finished: called on the main actor once `url` is no longer needed.
    func inspectLocalClassicArchive(
        url: URL, displayName: String? = nil, finished: (@MainActor () -> Void)? = nil
    ) {
        let name = displayName ?? url.lastPathComponent
        Task { @MainActor [weak self] in
            defer { finished?() }
            do {
                let data = try await PlatformBridge.readLocalFileForksAsync(
                    at: url, maxBytes: Self.maximumArchiveBytes
                ).dataFork
                let listing = try await Task.detached(priority: .userInitiated) {
                    try Self.listClassicArchive(data, name: name)
                }.value
                guard let self else { return }
                self.networkMapState.pendingArchiveDrop = NetworkMapPendingArchiveDrop(
                    fileURL: url,
                    archiveName: name,
                    formatLabel: listing.formatLabel,
                    entries: listing.entries,
                    rawArchiveData: data,
                    archiveFormat: listing.format
                )
                SetWindowFocus.now(AfterTalkWindowID.networkMapArchiveDrop)
            } catch {
                self?.showError(
                    title: "Could Not Inspect \"\(name)\"",
                    message: PlatinumForm.friendlyError(error)
                )
            }
        }
    }

    nonisolated private static func listClassicArchive(
        _ data: Data, name: String
    ) throws -> (formatLabel: String, format: ClassicMacArchiveFormat, entries: [NetworkMapArchiveEntryRow]) {
        let detected = ClassicMacArchiveFormat.detect(filename: name)
        let entries: [NetworkMapArchiveEntryRow]
        let formatLabel: String
        let resolvedFormat: ClassicMacArchiveFormat

        if detected == .stuffIt || StuffItArchive.isStuffIt(data) {
            let archive = try StuffItArchive.parse(data)
            formatLabel = archive.truncation == nil ? "StuffIt Archive" : "StuffIt Archive, Incomplete"
            resolvedFormat = .stuffIt
            entries = archive.entries.map { entry in
                NetworkMapArchiveEntryRow(
                    name: entry.relativePath.isEmpty ? entry.name : entry.relativePath,
                    isDirectory: entry.isDirectory,
                    dataSize: Int64(entry.dataUncompressedLength),
                    resourceSize: Int64(entry.resourceUncompressedLength),
                    fileType: entry.fileType.stringValue,
                    creator: entry.creator.stringValue
                )
            }
        } else if detected == .binHex || BinHex4.isBinHex(data) {
            let file = try BinHex4.decode(data)
            formatLabel = "BinHex 4.0 (.hqx)"
            resolvedFormat = .binHex
            entries = [
                NetworkMapArchiveEntryRow(
                    name: file.filename,
                    isDirectory: false,
                    dataSize: Int64(file.dataFork.count),
                    resourceSize: Int64(file.resourceFork.count),
                    fileType: file.fileType.stringValue,
                    creator: file.creator.stringValue
                ),
            ]
        } else if detected == .macBinary || MacBinary.detectVersion(data) != nil {
            let file = try MacBinary.decode(data)
            formatLabel = "MacBinary (.bin)"
            resolvedFormat = .macBinary
            entries = [
                NetworkMapArchiveEntryRow(
                    name: file.filename,
                    isDirectory: false,
                    dataSize: Int64(file.dataFork.count),
                    resourceSize: Int64(file.resourceFork.count),
                    fileType: file.fileType.stringValue,
                    creator: file.creator.stringValue
                ),
            ]
        } else {
            throw ClassicMacArchiveError.invalidFormat(
                "AfterTalk could not recognize \"\(name)\" as a StuffIt, BinHex, or MacBinary archive."
            )
        }
        return (formatLabel, resolvedFormat, entries)
    }

    private func handleDropShareOntoHub(
        externalURLs: [URL],
        inAppPayload: ActiveDragPayload?
    ) {
        guard fileSharingService.isRunning else {
            showError(
                title: "AppleShare Is Off",
                message: "Turn on AppleShare in Settings to share files via AfterTalk."
            )
            return
        }
        guard let sharedVol = fileSharingService.volumes.first(where: { vol in
            vol.kind == .folder && !vol.isReadOnly && !vol.path.isEmpty && !vol.path.hasPrefix("fsa://")
        }) else {
            showError(
                title: "No Shared Folder Configured",
                message: "Add a writable shared folder in Settings > AppleShare to share files via AfterTalk."
            )
            return
        }

        let destRoot = URL(fileURLWithPath: sharedVol.path, isDirectory: true)
        if !externalURLs.isEmpty {
            let urls = externalURLs
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
                    try LocalNaming.copyFiles(urls, into: destRoot)
                    await MainActor.run { [weak self] in
                        self?.networkMapState.blinkLED(nodeID: NetworkMapSnapshot.hubNodeID, mode: .tx)
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        self?.showError(
                            title: "Could Not Share Files",
                            message: PlatinumForm.friendlyError(error)
                        )
                    }
                }
            }
            return
        }

        // In-app drag onto AfterTalk Hub -> download/extract directly into the local shared AFP volume!
        guard let payload = inAppPayload else { return }
        switch payload.source {
        case .afpBrowser(let srcSession):
            srcSession.downloadItems(payload.items, to: destRoot)
        case .diskImage(let diskSession):
            diskSession.extractItems(payload.items, to: destRoot)
        }
    }

    // MARK: - In-App Item Local Staging (for Printing / ANA Copy / Archive Inspection)

    private typealias StagedFile = (url: URL, size: Int64)

    /// Stages `item` and hands the copy to `use`, or shows the error.
    private func stageInAppItem(
        item: AFPFileInfo, from source: ActiveDragSource, errorTitle: String,
        use: @escaping @MainActor (StagedFile) -> Void
    ) {
        Task { @MainActor in
            do {
                use(try await stageInAppItem(item: item, from: source))
            } catch {
                showError(title: errorTitle, message: PlatinumForm.friendlyError(error))
            }
        }
    }

    /// Copies a file or folder from a server or disk image into a temporary folder. ``StagedItem/remove(at:)`` removes it.
    private func stageInAppItem(item: AFPFileInfo, from source: ActiveDragSource) async throws -> StagedFile {
        let tempDir = try PrivateTemporaryFolder.make(prefix: StagedItem.folderPrefix)
        // The name comes from a server or disk image and may contain "/" or "..".
        let destURL = tempDir.appendingPathComponent(
            DiskImageSession.safeLocalName(item.name), isDirectory: false
        )
        do {
            switch source {
            case .afpBrowser(let session):
                let client = session.client
                let volID = session.volumeID
                try await Task.detached(priority: .userInitiated) {
                    if item.isDirectory {
                        return try await BrowserSession.downloadFolder(
                            client: client, volumeID: volID, folder: item, to: destURL
                        )
                    }
                    try await BrowserSession.downloadSingleFile(
                        client: client,
                        volumeID: volID,
                        directoryID: item.parentDirectoryID,
                        item: item,
                        to: destURL,
                        onBytes: nil
                    )
                }.value

            case .diskImage(let diskSession):
                guard let hfsItem = diskSession.volume.item(nodeID: item.nodeID) else {
                    throw AFPError.afpError(code: AFPResultCode.objectNotFound.rawValue)
                }
                if item.isDirectory {
                    let volume = diskSession.volume
                    let isFromServer = diskSession.isFromServer
                    try await Task.detached(priority: .userInitiated) {
                        try DiskImageSession.extract([hfsItem], of: volume, into: tempDir, isFromServer: isFromServer)
                    }.value
                    break
                }
                let macFile = try diskSession.volume.extractFile(hfsItem)
                try DiskImageSession.writeClassicMacFileLocally(macFile, to: destURL)
                if diskSession.isFromServer { destURL.markAsDownloaded() }
            }
        } catch {
            StagedItem.remove(at: destURL)
            throw error
        }
        return (destURL, item.totalForkLength)
    }
}
