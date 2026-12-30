// NetworkMapDropAction.swift
// AfterTalkClient
//
// Pure-Swift drag-and-drop capability classification, file-extension classification,
// action routing, and viewport hit-testing for AfterTalk's interactive Network Map.
// Zero SwiftImGui / UI / Foundation dependencies (strictly WASI & 32-bit Int safe).

// MARK: - Dropped File Classification

/// Coarse semantic category of a file or folder being dragged onto a Network Map node.
public enum NetworkMapDroppedFileKind: String, CaseIterable, Equatable, Sendable, Hashable, Codable {
    /// Classic Mac disk images (`.dsk`, `.img`, `.iso`, `.toast`, `.hda`, `.image`, `.smi`, `.dc42`, `.ndif`).
    case diskImage
    /// Classic Mac archives & encodings (`.sit`, `.sitx`, `.hqx`, `.bin`, `.cpt`, `.sea`).
    case classicArchive
    /// macOS / Classic Mac `.zip` archive (potentially containing `__MACOSX` AppleDouble forks).
    case macZip
    /// Printable document or image (`.pdf`, `.ps`, `.eps`, `.txt`, `.text`, `.md`, `.rtf`, raster/PICT images).
    case printableDocument
    /// Directory / folder.
    case folder
    /// Any other regular file.
    case regularFile
}

/// Pure ASCII-safe filename & extension classifier for Network Map drag-and-drop routing.
public enum NetworkMapDroppedFileClassifier {
    public static let diskImageExtensions: Set<String> = [
        "dsk", "img", "iso", "toast", "hda", "image", "smi", "dc42", "ndif",
    ]

    public static let classicArchiveExtensions: Set<String> = [
        "sit", "sitx", "hqx", "bin", "cpt", "sea",
    ]

    public static let printableExtensions: Set<String> = [
        "pdf", "ps", "eps",
        "txt", "text", "md", "rtf",
        "png", "jpg", "jpeg", "gif", "bmp", "tif", "tiff", "pict", "pct",
    ]

    /// Extracts the lowercased ASCII file extension (without leading dot), or `""` when none exists.
    public static func lowercasedExtension(of filename: String) -> String {
        // Strip any trailing path separators or leading directory components cleanly without NSString.
        let baseName: Substring = {
            if let slashIdx = filename.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
                return filename[filename.index(after: slashIdx)...]
            }
            return filename[...]
        }()
        guard let dotIdx = baseName.lastIndex(of: ".") else { return "" }
        // Ignore leading dot on hidden files like ".DS_Store" when it's the only dot.
        if dotIdx == baseName.startIndex { return "" }
        let afterDot = baseName[baseName.index(after: dotIdx)...]
        guard !afterDot.isEmpty else { return "" }
        return String(afterDot).lowercased()
    }

    /// Classifies a single file or folder by its filename and directory flag.
    public static func classify(filename: String, isDirectory: Bool = false) -> NetworkMapDroppedFileKind {
        if isDirectory {
            return .folder
        }
        let ext = lowercasedExtension(of: filename)
        if diskImageExtensions.contains(ext) {
            return .diskImage
        }
        if classicArchiveExtensions.contains(ext) {
            return .classicArchive
        }
        if ext == "zip" {
            return .macZip
        }
        if printableExtensions.contains(ext) {
            return .printableDocument
        }
        return .regularFile
    }

    /// True if a single item is a reasonable candidate to print via PAP (explicit printable
    /// document/image extension, or an extensionless regular file such as a Classic Mac SimpleText doc).
    public static func isPrintableCandidate(filename: String, isDirectory: Bool = false) -> Bool {
        guard !isDirectory else { return false }
        let kind = classify(filename: filename, isDirectory: false)
        if kind == .printableDocument {
            return true
        }
        if kind == .regularFile {
            return lowercasedExtension(of: filename).isEmpty
        }
        return false
    }
}

// MARK: - Drop Payload & Context

/// Origin of a drag-and-drop operation hovering or landing on the Network Map.
public enum NetworkMapDropSourceKind: String, Equatable, Sendable, Hashable, Codable {
    /// Files or folders dragged from the host OS (macOS Finder, Linux file manager, or browser).
    case externalOSFiles
    /// Items dragged from an open AfterTalk AFP File Browser window.
    case inAppAFPItems
    /// Items dragged from an open AfterTalk Disk Image Browser window.
    case inAppDiskImageItems
}

/// Lightweight description of one item in a drag-and-drop payload.
public struct NetworkMapDroppedItem: Equatable, Sendable, Hashable, Codable {
    public let filename: String
    public let isDirectory: Bool
    public let kind: NetworkMapDroppedFileKind

    public init(filename: String, isDirectory: Bool = false) {
        self.filename = filename
        self.isDirectory = isDirectory
        self.kind = NetworkMapDroppedFileClassifier.classify(filename: filename, isDirectory: isDirectory)
    }

    /// True if this item can be submitted to a Classic Mac printer via PAP.
    public var isPrintableCandidate: Bool {
        NetworkMapDroppedFileClassifier.isPrintableCandidate(filename: filename, isDirectory: isDirectory)
    }
}

/// Summary of all items currently dragged over or dropped onto a Network Map node.
/// An empty `items` array represents an opaque OS drag-hover where filenames are not
/// exposed by the compositor/browser until drop (e.g. Linux Wayland or HTML5 `dragover`).
public struct NetworkMapDropPayloadSummary: Equatable, Sendable, Hashable, Codable {
    public let source: NetworkMapDropSourceKind
    public let items: [NetworkMapDroppedItem]

    public init(source: NetworkMapDropSourceKind = .externalOSFiles, items: [NetworkMapDroppedItem] = []) {
        self.source = source
        self.items = items
    }

    /// Convenience initializer for a list of filenames (all non-directories unless `hasDirectory` is true).
    public init(source: NetworkMapDropSourceKind = .externalOSFiles, filenames: [String], hasDirectory: Bool = false) {
        self.source = source
        if filenames.isEmpty && hasDirectory {
            self.items = [NetworkMapDroppedItem(filename: "Folder", isDirectory: true)]
        } else {
            self.items = filenames.map { NetworkMapDroppedItem(filename: $0, isDirectory: false) }
        }
    }

    public var isOpaqueHover: Bool { items.isEmpty }
    public var containsDiskImage: Bool { items.contains { $0.kind == .diskImage } }
    public var containsClassicArchive: Bool { items.contains { $0.kind == .classicArchive } }
    public var containsMacZip: Bool { items.contains { $0.kind == .macZip } }
    public var containsFolder: Bool { items.contains { $0.isDirectory } }

    /// True when the payload can be sent to a printer node:
    /// - Opaque OS hover (`items.isEmpty`) returns `true` so printers highlight during Wayland/HTML5 hover.
    /// - Known items require at least one printable file (rejects folders-only, disk-images-only, archives-only).
    public var hasPrintableCandidate: Bool {
        if items.isEmpty { return true }
        return items.contains { $0.isPrintableCandidate }
    }
}

/// Live local/session context used when resolving what dropping onto a specific node will do.
public struct NetworkMapDropContext: Equatable, Sendable, Hashable, Codable {
    /// Whether AfterTalk's local AFP File Sharing server is currently running.
    public let isLocalFileSharingRunning: Bool
    /// Whether AfterTalk's local AFP File Sharing has at least one writable shared folder configured.
    public let hasLocalSharedFolder: Bool
    /// Whether an open writable AFP File Browser window already exists for this target node.
    public let hasOpenAFPVolumeForNode: Bool
    /// Display name of the open AFP volume for this node, when known.
    public let openAFPVolumeTitle: String?
    /// Whether this target node matches a saved AFP server entry.
    public let hasSavedAFPServerForNode: Bool
    /// True when dragging in-app AFP items back onto the exact same AFP node they came from.
    public let isSourceSameAFPNode: Bool

    public init(
        isLocalFileSharingRunning: Bool = false,
        hasLocalSharedFolder: Bool = false,
        hasOpenAFPVolumeForNode: Bool = false,
        openAFPVolumeTitle: String? = nil,
        hasSavedAFPServerForNode: Bool = false,
        isSourceSameAFPNode: Bool = false
    ) {
        self.isLocalFileSharingRunning = isLocalFileSharingRunning
        self.hasLocalSharedFolder = hasLocalSharedFolder
        self.hasOpenAFPVolumeForNode = hasOpenAFPVolumeForNode
        self.openAFPVolumeTitle = openAFPVolumeTitle
        self.hasSavedAFPServerForNode = hasSavedAFPServerForNode
        self.isSourceSameAFPNode = isSourceSameAFPNode
    }
}

// MARK: - Resolved Drop Action

/// Concrete user-facing drop action resolved for a `(NetworkMapNode, payload, context)` tuple.
public enum NetworkMapDropAction: Equatable, Sendable, Hashable, Codable {
    /// Open the Print dialog pre-targeted to `printerName` with the dropped printable file ready.
    case printToPrinter(nodeID: String, printerName: String)
    /// Upload or copy directly into an already-open AFP browser window for `serverName`.
    case uploadToOpenAFPVolume(
        nodeID: String,
        serverName: String,
        volumeTitle: String,
        isInAppCopy: Bool
    )
    /// Connect/select volume on an AFP server node and upload/copy the dropped items.
    case uploadToAFPServer(
        nodeID: String,
        serverName: String,
        isInAppCopy: Bool
    )
    /// Open Apple Network Assistant "Copy Items" pre-targeted to `hostName` (when AFP is unavailable).
    case copyViaANA(nodeID: String, hostName: String)
    /// Trigger Timbuktu Send Files / remote transfer to `hostName` (when AFP and ANA are unavailable).
    case sendViaTimbuktu(nodeID: String, hostName: String)
    /// Open dropped Classic Mac disk image(s) in the Disk Image Browser (center Hub node).
    case openDiskImage(nodeID: String)
    /// Open dropped Classic Mac archive(s) (`.sit`, `.hqx`, `.bin`) for archive inspection (center Hub node).
    case inspectArchive(nodeID: String)
    /// Copy regular files/folders into AfterTalk's local shared AFP volume (center Hub node).
    case shareViaAfterTalk(nodeID: String)

    /// ID of the target `NetworkMapNode`.
    public var targetNodeID: String {
        switch self {
        case .printToPrinter(let id, _),
             .uploadToOpenAFPVolume(let id, _, _, _),
             .uploadToAFPServer(let id, _, _),
             .copyViaANA(let id, _),
             .sendViaTimbuktu(let id, _),
             .openDiskImage(let id),
             .inspectArchive(let id),
             .shareViaAfterTalk(let id):
            return id
        }
    }

    /// Crisp 1-line Classic Mac Platinum placard/tooltip text shown over the hovered drop target.
    public var placardTitle: String {
        switch self {
        case .printToPrinter(_, let printerName):
            return "Print to \(printerName)"
        case .uploadToOpenAFPVolume(_, let serverName, _, let isInAppCopy):
            return isInAppCopy ? "Copy to \(serverName)" : "Upload to \(serverName)"
        case .uploadToAFPServer(_, let serverName, let isInAppCopy):
            return isInAppCopy ? "Copy to \(serverName)" : "Upload to \(serverName)"
        case .copyViaANA(_, let hostName):
            return "Copy Items to \(hostName)"
        case .sendViaTimbuktu(_, let hostName):
            return "Send to \(hostName)"
        case .openDiskImage:
            return "Open Disk Image"
        case .inspectArchive:
            return "Inspect Archive"
        case .shareViaAfterTalk:
            return "Share via AfterTalk"
        }
    }
}

// MARK: - Capability & Action Resolver

/// Pure capability classifier and drop-action router for `NetworkMapNode`s.
public enum NetworkMapDropResolver {
    /// Returns `true` when `node` can accept at least one kind of drop in the given `context`.
    /// Pure routers (`routerGateway`), local ports (`localPort`), `arapGateway`, and devices
    /// advertising no drop-capable services (AFP, PAP, ANA, Timbuktu) return `false`.
    public static func isNodeDroppable(
        _ node: NetworkMapNode,
        context: NetworkMapDropContext = NetworkMapDropContext()
    ) -> Bool {
        switch node.kind {
        case .hub:
            // Center AfterTalk hub always accepts disk images & archives (and shares files when File Sharing is on).
            return true
        case .localPort, .routerGateway, .arapGateway, .zoneGroup:
            // Pure transport/router/dial-in/zone containers are never drop targets.
            return false
        case .p2pPeer:
            // Connected P2P peers can host AFP or PAP directly on their card.
            return node.supportsAFP || node.supportsPrinting
        case .localDevice, .remoteDevice, .arapClient:
            if context.isSourceSameAFPNode && !node.supportsPrinting {
                return false
            }
            return node.supportsAFP
                || node.supportsPrinting
                || node.services.contains(.ana)
                || node.services.contains(.timbuktu)
        }
    }

    /// Resolves the concrete `NetworkMapDropAction` for dropping `payload` onto `node`,
    /// or `nil` when `node` cannot accept `payload` (so no drop highlight is shown).
    public static func resolveAction(
        for node: NetworkMapNode,
        payload: NetworkMapDropPayloadSummary,
        context: NetworkMapDropContext = NetworkMapDropContext()
    ) -> NetworkMapDropAction? {
        guard isNodeDroppable(node, context: context) else { return nil }

        let isInAppCopy = (payload.source != .externalOSFiles)

        switch node.kind {
        case .hub:
            // In-app items dropped onto the Hub: share via local File Sharing when running
            // (or open if dragging a disk image).
            if payload.containsDiskImage {
                return .openDiskImage(nodeID: node.id)
            }
            if payload.containsClassicArchive {
                return .inspectArchive(nodeID: node.id)
            }
            if context.isLocalFileSharingRunning && context.hasLocalSharedFolder {
                return .shareViaAfterTalk(nodeID: node.id)
            }
            // During an opaque OS drag-hover (filenames unknown until drop), allow Hub highlighting
            // so users can drop disk images/archives even when File Sharing is off.
            if payload.isOpaqueHover {
                return context.isLocalFileSharingRunning
                    ? .shareViaAfterTalk(nodeID: node.id)
                    : .openDiskImage(nodeID: node.id)
            }
            // Regular files/folders when File Sharing is off: if dropping a folder, Hub can share it
            // only when File Sharing is running; otherwise return nil so non-actionable drops don't mislead.
            return nil

        case .localPort, .routerGateway, .arapGateway, .zoneGroup:
            return nil

        case .p2pPeer, .localDevice, .remoteDevice, .arapClient:
            // 1. Dedicated printer (or PAP-only device): strictly accepts printable candidates.
            if node.isDedicatedPrinter || (node.supportsPrinting && !node.supportsAFP && !node.services.contains(.ana) && !node.services.contains(.timbuktu)) {
                guard payload.hasPrintableCandidate else { return nil }
                return .printToPrinter(nodeID: node.id, printerName: node.title)
            }

            // 2. Mac / File server with AFP: prefer open volume upload/copy, else connect/prompt volume.
            if node.supportsAFP {
                if context.isSourceSameAFPNode {
                    // Don't offer uploading a Mac's own files straight back to the same Mac unless it also shares a printer!
                    if node.supportsPrinting && payload.hasPrintableCandidate {
                        return .printToPrinter(nodeID: node.id, printerName: node.title)
                    }
                    return nil
                }
                if context.hasOpenAFPVolumeForNode, let volTitle = context.openAFPVolumeTitle, !volTitle.isEmpty {
                    return .uploadToOpenAFPVolume(
                        nodeID: node.id,
                        serverName: node.title,
                        volumeTitle: volTitle,
                        isInAppCopy: isInAppCopy
                    )
                }
                return .uploadToAFPServer(
                    nodeID: node.id,
                    serverName: node.title,
                    isInAppCopy: isInAppCopy
                )
            }

            // 3. ANA Copy Items fallback (Mac without AFP, with Apple Network Assistant).
            if node.services.contains(.ana) {
                return .copyViaANA(nodeID: node.id, hostName: node.title)
            }

            // 4. Timbuktu Send Files fallback (Mac without AFP or ANA, with Timbuktu Host).
            if node.services.contains(.timbuktu) {
                return .sendViaTimbuktu(nodeID: node.id, hostName: node.title)
            }

            // 5. Fallback printer capability if present.
            if node.supportsPrinting && payload.hasPrintableCandidate {
                return .printToPrinter(nodeID: node.id, printerName: node.title)
            }

            return nil
        }
    }
}

// MARK: - Pure Viewport Projection & Hit-Testing

/// Pure camera projection parameters mapping Network Map world coordinates to canvas screen coordinates.
/// Matches `NetworkMapView.worldToScreen` bit-for-bit so hit-testing is deterministic and unit-testable.
public struct NetworkMapViewportTransform: Equatable, Sendable, Codable {
    public let viewportRect: NetworkMapRect
    public let panX: Double
    public let panY: Double
    public let zoom: Double

    public init(
        viewportRect: NetworkMapRect,
        panX: Double,
        panY: Double,
        zoom: Double
    ) {
        self.viewportRect = viewportRect
        self.panX = panX
        self.panY = panY
        self.zoom = zoom > 0.0001 ? zoom : 1.0
    }

    public func worldToScreen(_ pt: NetworkMapPoint) -> NetworkMapPoint {
        let cx = viewportRect.minX + viewportRect.width * 0.5
        let cy = viewportRect.minY + viewportRect.height * 0.5
        return NetworkMapPoint(
            x: cx + (pt.x - panX) * zoom,
            y: cy + (pt.y - panY) * zoom
        )
    }

    public func worldToScreen(_ rect: NetworkMapRect) -> NetworkMapRect {
        let p0 = worldToScreen(NetworkMapPoint(x: rect.minX, y: rect.minY))
        let p1 = worldToScreen(NetworkMapPoint(x: rect.maxX, y: rect.maxY))
        return NetworkMapRect(
            x: p0.x,
            y: p0.y,
            width: p1.x - p0.x,
            height: p1.y - p0.y
        )
    }

    public func screenToWorld(_ pt: NetworkMapPoint) -> NetworkMapPoint {
        let cx = viewportRect.minX + viewportRect.width * 0.5
        let cy = viewportRect.minY + viewportRect.height * 0.5
        return NetworkMapPoint(
            x: panX + (pt.x - cx) / zoom,
            y: panY + (pt.y - cy) / zoom
        )
    }
}

/// Pure hit-tester mapping a pointer or drop coordinate inside the Network Map viewport
/// to the topmost `NetworkMapNodeLayout` card under that coordinate.
public enum NetworkMapDropHitTester {
    /// Returns the topmost node card containing `screenPoint`, or `nil` if `screenPoint`
    /// lies outside `transform.viewportRect` or over empty canvas space.
    public static func hitTestNode(
        atScreenPoint screenPoint: NetworkMapPoint,
        in layout: NetworkMapLayout,
        transform: NetworkMapViewportTransform
    ) -> NetworkMapNodeLayout? {
        guard transform.viewportRect.contains(screenPoint) else { return nil }
        let worldPoint = transform.screenToWorld(screenPoint)
        for item in layout.nodes.reversed() {
            if item.rect.contains(worldPoint) {
                return item
            }
        }
        return nil
    }
}
