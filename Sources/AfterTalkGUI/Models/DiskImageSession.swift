// DiskImageSession.swift
// AfterTalkGUI
//
// Read-only Platinum Finder browser session backed by a parsed Classic Mac HFS volume
// (.dsk, .img, .smi, Disk Copy 4.2, Apple Partition Map).

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
import ClassicMacFormats
import Utilities

/// State for a single read-only HFS Disk Image browser window.
@MainActor
final class DiskImageSession: Identifiable {
    let id = UUID()
    let volume: HFSVolume
    let sourceName: String
    let sourceLocation: String
    /// Whether the image is on a server, or in an archive there. What is taken out then gets the mark of a download.
    let isFromServer: Bool

    var onError: ((String) -> Void)?

    @State var currentDirectoryID: UInt32 = HFSVolume.rootDirectoryID
    @State var pathComponents: [String] = []
    @State var items: [AFPFileInfo] = []
    @State var selectedNodeIDs: Set<UInt32> = []
    var selectionAnchorNodeID: UInt32? = nil
    @State var sortColumn: SortColumn = .name
    @State var sortAscending: Bool = true
    @State var viewMode: ViewMode = .list
    @State var showInvisibleFiles: Bool = false
    @State var isOpen: Bool = true

    /// Expandable List View state
    @State var expandedFolders: Set<UInt32> = []
    private(set) var listRows: [ListRow] = []

    /// Navigation history
    var directoryStack: [(directoryID: UInt32, pathComponents: [String])] = []

    /// Optional custom icon textures parsed directly from HFS resource forks (nodeID -> texture)
    private var iconTextures: [UInt32: ImTextureID] = [:]
    private var iconChecked: Set<UInt32> = []
    /// Files whose icon is still to be looked up, and the one task that does it.
    private var iconQueue: [HFSCatalogItem] = []
    private(set) var iconTask: Task<Void, Never>?

    /// Unified Finder-style Quick Look controller (PICT, images, SimpleText, plain text, sound, archives, fallback info)
    let quickLook = QuickLookController()

    var showContentViewer: Bool {
        get { quickLook.isOpen }
        set {
            if !newValue { quickLook.close() } else { quickLook.isOpen = true }
        }
    }

    var contentViewerFileName: String {
        quickLook.fileName
    }

    /// Shared ResEdit-style Resource Viewer controller
    let resourceViewer = ResourceViewerState()

    var showResourceViewer: Bool {
        get { resourceViewer.isOpen }
        set {
            if !newValue { resourceViewer.close() } else { resourceViewer.isOpen = true }
        }
    }

    var resourceViewerFileName: String { resourceViewer.fileName }

    /// Demo/QA hook for automated screenshot capture to open a context menu on a specific node.
    var demoOpenContextMenuNodeID: UInt32? = nil

    /// In-app drag-out tracking (dragging HFS items onto the Network Map or an open AFP File Browser window)
    var dragCandidateNodeID: UInt32? = nil
    var dragStartGlobalPos: ImVec2 = ImVec2(0, 0)
    var isDraggingItems: Bool = false

    var windowTitle: String {
        if pathComponents.isEmpty {
            return volume.volumeName
        }
        return pathComponents.last ?? volume.volumeName
    }

    var hfsPath: String {
        if pathComponents.isEmpty {
            return "\(volume.volumeName):"
        }
        return "\(volume.volumeName):\(pathComponents.joined(separator: ":")):"
    }

    var canGoBack: Bool {
        !directoryStack.isEmpty
    }

    var canOpenParent: Bool {
        currentDirectoryID != HFSVolume.rootDirectoryID
    }

    init(volume: HFSVolume, sourceName: String, sourceLocation: String, isFromServer: Bool) {
        self.volume = volume
        self.sourceName = sourceName
        self.sourceLocation = sourceLocation
        self.isFromServer = isFromServer
        loadCurrentDirectory()
        // Default to Icon View if root items have Finder positions, otherwise List View
        let hasPositions = items.contains { item in
            guard let fi = item.finderInfo else { return false }
            return fi.location.h != 0 || fi.location.v != 0
        }
        self.viewMode = hasPositions ? .icon : .list
    }

    func close() {
        quickLook.close()
        resourceViewer.close()
        iconQueue.removeAll()
        iconTask?.cancel()
        for (_, tex) in iconTextures {
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(tex)
            }
        }
        iconTextures.removeAll()
    }

    // MARK: - Catalog Conversion & Navigation

    static func makeAFPFileInfo(from hfs: HFSCatalogItem) -> AFPFileInfo {
        var info = AFPFileInfo()
        info.nodeID = hfs.nodeID
        info.parentDirectoryID = hfs.parentID
        info.isDirectory = hfs.isDirectory
        info.name = hfs.name
        info.dataForkLength = hfs.dataForkLength
        info.resourceForkLength = hfs.resourceForkLength
        info.offspringCount = hfs.offspringCount
        info.creationDate = hfs.creationDate
        info.modificationDate = hfs.modificationDate
        info.finderInfo = hfs.finderInfo
        if hfs.isLocked {
            info.attributes.insert([.writeInhibit, .renameInhibit, .deleteInhibit])
        }
        if hfs.finderInfo.finderFlags.contains(.isInvisible) {
            info.attributes.insert(.invisible)
        }
        return info
    }

    func loadCurrentDirectory() {
        let raw = volume.contents(ofDirectoryID: currentDirectoryID).map(Self.makeAFPFileInfo)
        items = sortItems(raw)
        rebuildListRows()
        let validIDs = Set(items.map(\.nodeID)).union(listRows.map { $0.item.nodeID })
        selectedNodeIDs = selectedNodeIDs.intersection(validIDs)
    }

    func sortItems(_ source: [AFPFileInfo]) -> [AFPFileInfo] {
        let filtered: [AFPFileInfo]
        if showInvisibleFiles {
            filtered = source
        } else {
            filtered = source.filter { item in
                if item.attributes.contains(.invisible) { return false }
                if item.finderInfo?.finderFlags.contains(.isInvisible) == true { return false }
                if item.name == "Desktop DB" || item.name == "Desktop DF" || item.name == "Desktop" { return false }
                return true
            }
        }
        return filtered.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let (lhs, rhs) = sortAscending ? (a, b) : (b, a)
            switch sortColumn {
            case .name:
                let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
            case .size:
                let lSize = lhs.totalForkLength
                let rSize = rhs.totalForkLength
                if lSize != rSize { return lSize < rSize }
            case .kind:
                let cmp = Formatters.kindString(for: lhs).localizedCaseInsensitiveCompare(Formatters.kindString(for: rhs))
                if cmp != .orderedSame { return cmp == .orderedAscending }
            case .date:
                let lDate = lhs.modificationDate ?? .distantPast
                let rDate = rhs.modificationDate ?? .distantPast
                if lDate != rDate { return lDate < rDate }
            }
            return a.nodeID < b.nodeID
        }
    }

    func resort() {
        loadCurrentDirectory()
    }

    func rebuildListRows() {
        var rows: [ListRow] = []
        var visited: Set<UInt32> = [currentDirectoryID]

        func appendRows(from list: [AFPFileInfo], parentDirID: UInt32, depth: Int) {
            for item in list {
                rows.append(ListRow(item: item, parentDirectoryID: parentDirID, depth: depth))
                if item.isDirectory, expandedFolders.contains(item.nodeID), depth < 16 {
                    guard visited.insert(item.nodeID).inserted else { continue }
                    let rawChildren = volume.contents(ofDirectoryID: item.nodeID).map(Self.makeAFPFileInfo)
                    let sortedChildren = sortItems(rawChildren)
                    appendRows(from: sortedChildren, parentDirID: item.nodeID, depth: depth + 1)
                }
            }
        }

        appendRows(from: items, parentDirID: currentDirectoryID, depth: 0)
        listRows = rows
    }

    func toggleFolderExpanded(_ folder: AFPFileInfo) {
        guard folder.isDirectory else { return }
        if expandedFolders.contains(folder.nodeID) {
            expandedFolders.remove(folder.nodeID)
        } else {
            expandedFolders.insert(folder.nodeID)
        }
        rebuildListRows()
    }

    func navigateInto(_ folder: AFPFileInfo) {
        guard folder.isDirectory else { return }
        directoryStack.append((directoryID: currentDirectoryID, pathComponents: pathComponents))
        pathComponents += listRows.folderNames(enclosing: folder.nodeID) + [folder.name]
        currentDirectoryID = folder.nodeID
        selectedNodeIDs.removeAll()
        expandedFolders.removeAll()
        loadCurrentDirectory()
    }

    func navigateBack() {
        guard let prev = directoryStack.popLast() else { return }
        currentDirectoryID = prev.directoryID
        pathComponents = prev.pathComponents
        selectedNodeIDs.removeAll()
        expandedFolders.removeAll()
        loadCurrentDirectory()
    }

    func navigateUp() {
        guard canOpenParent else { return }
        if let curItem = volume.item(nodeID: currentDirectoryID), curItem.parentID != 0 {
            directoryStack.append((directoryID: currentDirectoryID, pathComponents: pathComponents))
            currentDirectoryID = curItem.parentID
            if !pathComponents.isEmpty { pathComponents.removeLast() }
            selectedNodeIDs.removeAll()
            expandedFolders.removeAll()
            loadCurrentDirectory()
        } else {
            currentDirectoryID = HFSVolume.rootDirectoryID
            pathComponents = []
            selectedNodeIDs.removeAll()
            expandedFolders.removeAll()
            loadCurrentDirectory()
        }
    }

    var selectedItems: [AFPFileInfo] {
        guard !selectedNodeIDs.isEmpty else { return [] }
        if viewMode == .list {
            return listRows.compactMap { selectedNodeIDs.contains($0.item.nodeID) ? $0.item : nil }
        }
        return items.filter { selectedNodeIDs.contains($0.nodeID) }
    }

    func selectAll() {
        if viewMode == .list {
            selectedNodeIDs = Set(listRows.map { $0.item.nodeID })
        } else {
            selectedNodeIDs = Set(items.map(\.nodeID))
        }
    }

    // MARK: - Custom Icon Extraction from HFS Resource Forks

    func resolvedIconTexture(for item: AFPFileInfo, size: Float, selected: Bool) -> (textureID: ImTextureID, tint: ImVec4) {
        let tint = selected ? ImVec4(0.45, 0.45, 0.45, 1.0) : ImVec4(1, 1, 1, 1)
        if !item.isDirectory && item.resourceForkLength > 0 {
            if !iconChecked.contains(item.nodeID) {
                iconChecked.insert(item.nodeID)
                if let hfsItem = volume.item(nodeID: item.nodeID) {
                    iconQueue.append(hfsItem)
                    lookUpQueuedIcons()
                }
            }
            if let custom = iconTextures[item.nodeID] {
                return (custom, tint)
            }
        }
        let tex = SystemIconTextures.shared.textureFor(item: item, large: size >= 24, transform: [])
        return (tex, tint)
    }

    /// Reads the icons of the queued files one after another, away from the main actor: a damaged resource fork can
    /// take long. Until an icon is there, the window shows the standard one.
    private func lookUpQueuedIcons() {
        guard iconTask == nil else { return }
        let volume = self.volume
        iconTask = Task { [weak self] in
            while !Task.isCancelled, let item = self?.nextQueuedIcon() {
                let icon = await Task.detached(priority: .utility) {
                    (try? volume.readResourceFork(of: item)).flatMap {
                        MacIconParser.extractIconWithMetadata(from: $0, preferSmall: false)?.icon
                    }
                }.value
                guard let icon, !Task.isCancelled else { continue }
                self?.showIcon(icon, for: item.nodeID)
            }
            self?.iconTask = nil
        }
    }

    private func nextQueuedIcon() -> HFSCatalogItem? {
        iconQueue.isEmpty ? nil : iconQueue.removeFirst()
    }

    private func showIcon(_ icon: MacIconParser.MacIcon, for nodeID: UInt32) {
        let texture = [UInt8](icon.rgba).withUnsafeBufferPointer { pixels in
            CImGui_CreateTextureRGBA(pixels.baseAddress, Int32(icon.width), Int32(icon.height))
        }
        guard texture != ImTextureID_Invalid else { return }
        iconTextures[nodeID] = texture
        Application.requestRedraw()
    }

    // MARK: - Finder-Style Quick Look & Resource Viewers

    var quickLookOrderedItems: [AFPFileInfo] {
        viewMode == .list ? listRows.map(\.item) : items
    }

    var quickLookWherePath: String {
        sourceLocation.isEmpty ? hfsPath : "\(sourceName) — \(hfsPath)"
    }

    var quickLookForkReader: QuickLookForkReader {
        QuickLookForkReader(
            readDataFork: { [weak self] item, maxLen in
                guard let self, !item.isDirectory, let hfsItem = self.volume.item(nodeID: item.nodeID) else {
                    return nil
                }
                guard let data = try? self.volume.readDataFork(of: hfsItem) else { return nil }
                return data.count > maxLen ? Data(data.prefix(maxLen)) : data
            },
            readResourceFork: { [weak self] item, maxLen in
                guard let self, !item.isDirectory, let hfsItem = self.volume.item(nodeID: item.nodeID) else {
                    return nil
                }
                guard let data = try? self.volume.readResourceFork(of: hfsItem) else { return nil }
                return data.count > maxLen ? Data(data.prefix(maxLen)) : data
            }
        )
    }

    func openQuickLook(for item: AFPFileInfo, fullFile: Bool = false) {
        quickLook.open(
            item: item,
            wherePath: quickLookWherePath,
            reader: quickLookForkReader,
            fullFile: fullFile
        )
    }

    func toggleQuickLook() {
        quickLook.toggle(
            selectedItem: selectedItems.first,
            wherePath: quickLookWherePath,
            reader: quickLookForkReader
        )
    }

    func syncQuickLookSelection() {
        quickLook.syncSelectionIfNeeded(
            selectedItem: selectedItems.first,
            wherePath: quickLookWherePath,
            reader: quickLookForkReader
        )
    }

    func stepQuickLookSelection(delta: Int) {
        let ordered = quickLookOrderedItems
        let orderedIDs = ordered.map(\.nodeID)
        guard let stepped = QuickLookSelectionStepper.steppedItemID(
            orderedIDs: orderedIDs,
            selectedIDs: selectedNodeIDs,
            delta: delta,
            mode: .clamp
        ) else {
            return
        }
        let target = ordered[stepped.index]
        guard target.nodeID != quickLook.currentItem?.nodeID || !selectedNodeIDs.contains(target.nodeID) else {
            return
        }
        selectedNodeIDs = [target.nodeID]
        selectionAnchorNodeID = target.nodeID
        openQuickLook(for: target)
    }

    func openContentViewer(for item: AFPFileInfo) {
        openQuickLook(for: item)
    }

    func closeContentViewer() {
        quickLook.close()
    }

    func openResourceViewer(for item: AFPFileInfo) {
        guard !item.isDirectory, let hfsItem = volume.item(nodeID: item.nodeID) else { return }
        do {
            let data = try volume.readResourceFork(of: hfsItem)
            resourceViewer.load(data: data, fileName: item.name)
        } catch {
            onError?(error.localizedDescription)
        }
    }

    func closeResourceViewer() {
        resourceViewer.close()
    }

    // MARK: - Extraction & Export

    /// Run extraction or encoding away from the main actor and report a failure in an alert.
    private func runExport(_ work: @escaping @Sendable () throws -> Void) {
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try work()
            } catch {
                let message = error.localizedDescription
                await MainActor.run { [weak self] in self?.onError?(message) }
            }
        }
    }

    /// Extract a single file from the HFS volume to a local file URL with ResourceFork + FinderInfo xattrs.
    func extractSingleFile(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory, let hfsItem = volume.item(nodeID: item.nodeID) else { return }
        let volume = self.volume
        let isFromServer = self.isFromServer
        runExport {
            try Self.writeClassicMacFileLocally(volume.extractFile(hfsItem), to: localURL)
            if isFromServer { localURL.markAsDownloaded() }
            PlatformBridge.finalizeExportFile(at: localURL)
        }
    }

    /// The items without those that sit in a folder that is selected too and brings them along.
    func topLevelItems(_ targetItems: [AFPFileInfo]) -> [AFPFileInfo] {
        SelectionScope.topLevel(
            targetItems,
            parents: Dictionary(
                listRows.map { ($0.item.nodeID, $0.parentDirectoryID) },
                uniquingKeysWith: { first, _ in first }
            )
        )
    }

    /// Extract one or more files/folders (recursively) into a local directory with ResourceFork + FinderInfo preserved.
    func extractItems(_ targetItems: [AFPFileInfo], to destinationDirectory: URL) {
        let volume = self.volume
        let hfsItems = topLevelItems(targetItems).compactMap { volume.item(nodeID: $0.nodeID) }
        guard !hfsItems.isEmpty else { return }
        let isFromServer = self.isFromServer
        runExport {
            try Self.extract(hfsItems, of: volume, into: destinationDirectory, isFromServer: isFromServer)
            PlatformBridge.finalizeExportDirectory(at: destinationDirectory)
        }
    }

    /// Extract the entire HFS volume into a local folder named after the volume.
    func extractEntireVolume(to parentDirectory: URL) {
        let volume = self.volume
        let isFromServer = self.isFromServer
        runExport {
            try FileManager.default.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
            let canonicalParent = parentDirectory.standardizedFileURL.resolvingSymlinksInPath().path
            let volFolder = try Self.resolveSafeExtractionURL(
                canonicalRootPath: canonicalParent,
                parentURL: parentDirectory,
                componentName: LocalNaming.uniqueName(
                    for: Self.safeLocalName(volume.volumeName), in: parentDirectory
                ),
                isDirectory: true
            )
            try Self.extract(
                volume.contents(ofDirectoryID: HFSVolume.rootDirectoryID), of: volume, into: volFolder,
                isFromServer: isFromServer
            )
            PlatformBridge.finalizeExportDirectory(at: parentDirectory)
        }
    }

    /// Copies `items` with everything in them into a folder. Ends with an error when that is more than the image can hold.
    nonisolated static func extract(
        _ items: [HFSCatalogItem], of volume: HFSVolume, into destinationDirectory: URL, isFromServer: Bool
    ) throws {
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let canonicalRoot = destinationDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        var allowance = volume.extractionAllowance
        for item in items {
            try extractRecursive(
                item, of: volume, allowance: &allowance, canonicalRoot: canonicalRoot, into: destinationDirectory,
                isFromServer: isFromServer, depth: 0
            )
        }
    }

    /// Export a single HFS file cleanly as MacBinary III (`.bin`).
    func exportAsMacBinary(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory, let hfsItem = volume.item(nodeID: item.nodeID) else { return }
        let volume = self.volume
        runExport {
            let encoded = MacBinary.encode(try volume.extractFile(hfsItem), version: .v3)
            try PlatformBridge.writeExportFile(data: encoded, to: localURL)
        }
    }

    /// Copy selected HFS items directly into an open writable AFP Finder window with resource forks + FinderInfo intact.
    func copyItems(_ targetItems: [AFPFileInfo], to targetSession: BrowserSession) {
        let hfsItems = topLevelItems(targetItems).compactMap { volume.item(nodeID: $0.nodeID) }
        guard !hfsItems.isEmpty else { return }
        targetSession.uploadHFSItems(hfsItems, from: volume)
    }

    nonisolated private static func extractRecursive(
        _ item: HFSCatalogItem,
        of volume: HFSVolume,
        allowance: inout HFSVolume.ExtractionAllowance,
        canonicalRoot: String,
        into parentDir: URL,
        isFromServer: Bool,
        depth: Int
    ) throws {
        guard depth < 64 else {
            throw BrowserTransferError.maxDepthExceeded
        }
        try allowance.charge(item)
        let safeName = LocalNaming.uniqueName(for: safeLocalName(item.name), in: parentDir, withMetadata: true)
        let targetURL = try Self.resolveSafeExtractionURL(
            canonicalRootPath: canonicalRoot,
            parentURL: parentDir,
            componentName: safeName,
            isDirectory: item.isDirectory
        )
        if item.isDirectory {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            for child in volume.contents(ofDirectoryID: item.nodeID) {
                try extractRecursive(
                    child, of: volume, allowance: &allowance, canonicalRoot: canonicalRoot, into: targetURL,
                    isFromServer: isFromServer, depth: depth + 1
                )
            }
            // Restore directory FinderInfo and timestamps AFTER extracting children so child creation
            // does not overwrite the directory's modification date.
            Self.applyLocalDirectoryMetadata(
                at: targetURL,
                finderInfo: item.finderInfo,
                creationDate: item.creationDate,
                modificationDate: item.modificationDate
            )
        } else {
            let macFile = try volume.extractFile(item)
            try Self.writeClassicMacFileLocally(macFile, to: targetURL)
            if isFromServer { targetURL.markAsDownloaded() }
        }
    }

    /// Validate that `componentName` under `parentURL` cannot traverse outside `canonicalRootPath`
    /// via `..`, path separators, or pre-existing symbolic links. `parentURL` must exist.
    ///
    /// The folder's path is resolved and not the new item's: on macOS Foundation shortens
    /// `/private/var` to `/var` only for a path that exists, so an item still to be written looked as if
    /// it were outside its folder.
    nonisolated static func resolveSafeExtractionURL(
        canonicalRootPath: String,
        parentURL: URL,
        componentName: String,
        isDirectory: Bool = false
    ) throws -> URL {
        guard !componentName.isEmpty,
              componentName != ".",
              componentName != "..",
              !componentName.contains("\0"),
              !componentName.contains("/"),
              !componentName.contains("\\") else {
            throw BrowserTransferError.invalidRemoteName(componentName)
        }

        let fm = FileManager.default
        let candidate = parentURL.appendingPathComponent(componentName, isDirectory: isDirectory)
        // Reject existing symlinks at the destination path so writes can never follow a symlink outside root.
        if let attrs = try? fm.attributesOfItem(atPath: candidate.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw BrowserTransferError.pathEscape(componentName)
        }

        let resolvedParent = parentURL.standardizedFileURL.resolvingSymlinksInPath().path
        let requiredPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
        guard resolvedParent == canonicalRootPath || resolvedParent.hasPrefix(requiredPrefix) else {
            throw BrowserTransferError.pathEscape(componentName)
        }
        return candidate
    }

    /// Write a `ClassicMacFile` to local disk preserving data fork, resource fork, FinderInfo, and timestamps.
    ///
    /// On macOS, stores `com.apple.ResourceFork` and `com.apple.FinderInfo` as native extended attributes.
    /// On Linux (where macOS xattrs are unavailable), emits a standard AppleDouble (`._<filename>`) sidecar
    /// file whenever a resource fork or non-zero FinderInfo is present so metadata is never silently lost.
    nonisolated static func writeClassicMacFileLocally(_ file: ClassicMacFile, to localURL: URL) throws {
        try file.dataFork.writeAtomicallyIfSupported(to: localURL)
        try writeLocalMetadata(resourceFork: file.resourceFork, finderInfo: file.finderInfo.data, to: localURL)
        applyLocalDates(creationDate: file.creationDate, modificationDate: file.modificationDate, to: localURL)
    }

    /// Gives a local file or folder the dates it had where it came from. A disk that refuses them is
    /// no reason to fail a finished copy.
    nonisolated static func applyLocalDates(creationDate: Date?, modificationDate: Date?, to localURL: URL) {
        var attrs: [FileAttributeKey: Any] = [:]
        if let creationDate { attrs[.creationDate] = creationDate }
        if let modificationDate { attrs[.modificationDate] = modificationDate }
        guard !attrs.isEmpty else { return }
        try? FileManager.default.setAttributes(attrs, ofItemAtPath: localURL.path)
    }

    /// AppleDouble companion (`._<name>`) that holds a file's Mac metadata where extended attributes
    /// are unavailable (RFC 1740, Appendix B).
    nonisolated static func appleDoubleURL(for localURL: URL) -> URL {
        localURL.deletingLastPathComponent()
            .appendingPathComponent("._\(localURL.lastPathComponent)", isDirectory: false)
    }

    /// Store a resource fork and 32-byte FinderInfo with a local file: as extended attributes on
    /// macOS, in an AppleDouble companion elsewhere. Throws when the disk refuses them, because
    /// losing the resource fork of a classic application loses its code.
    nonisolated static func writeLocalMetadata(
        resourceFork: Data, finderInfo: Data?, to localURL: URL
    ) throws {
        // All zeros means that the item has none.
        let info = finderInfo.flatMap { $0.count == 32 && $0.contains(where: { $0 != 0 }) ? $0 : nil }
        #if os(macOS)
        if !resourceFork.isEmpty,
           !PlatformBridge.writeXattr(localURL.path, name: ClassicMacMetadata.resourceFork, data: resourceFork) {
            throw BrowserTransferError.metadataNotSaved(localURL.lastPathComponent)
        }
        if let info, !PlatformBridge.writeXattr(localURL.path, name: ClassicMacMetadata.finderInfo, data: info) {
            throw BrowserTransferError.metadataNotSaved(localURL.lastPathComponent)
        }
        #else
        if !resourceFork.isEmpty || info != nil {
            let sidecar = AppleDouble.build(
                finderInfo: info,
                resourceFork: resourceFork.isEmpty ? nil : resourceFork
            )
            try sidecar.writeAtomicallyIfSupported(to: appleDoubleURL(for: localURL))
        }
        #endif
    }

    /// Apply Classic Mac FinderInfo and creation/modification timestamps to a locally extracted directory.
    nonisolated static func applyLocalDirectoryMetadata(
        at dirURL: URL,
        finderInfo: FinderInfo?,
        creationDate: Date?,
        modificationDate: Date?
    ) {
        if let fiData = finderInfo?.data, fiData.count == 32, fiData.contains(where: { $0 != 0 }) {
            #if os(macOS)
            PlatformBridge.writeXattr(dirURL.path, name: ClassicMacMetadata.finderInfo, data: fiData)
            #else
            let sidecarURL = dirURL.deletingLastPathComponent()
                .appendingPathComponent("._\(dirURL.lastPathComponent)", isDirectory: false)
            let adData = AppleDouble.build(finderInfo: fiData, resourceFork: nil)
            try? adData.writeAtomicallyIfSupported(to: sidecarURL)
            #endif
        }
        applyLocalDates(creationDate: creationDate, modificationDate: modificationDate, to: dirURL)
    }

    nonisolated static func safeLocalName(_ name: String) -> String {
        let cleaned = name
            .replacingScalars { $0 == "/" ? ":" : $0 == "\\" ? "-" : $0 == "\0" ? nil : $0 }
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "Untitled"
        }
        return cleaned
    }
}
