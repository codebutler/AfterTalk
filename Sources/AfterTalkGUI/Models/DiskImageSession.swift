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
import Utilities

/// State for a single read-only HFS Disk Image browser window.
@MainActor
final class DiskImageSession: Identifiable {
    let id = UUID()
    let volume: HFSVolume
    let sourceName: String
    let sourceLocation: String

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

    /// Inline Content Viewer (Text / Image)
    @State var showContentViewer: Bool = false
    @State var contentViewerFileName: String = ""
    @State var contentViewerText: String = ""
    @State var contentViewerEncoding: Int32 = 0 // 0 = Auto, 1 = MacRoman, 2 = UTF-8
    var contentViewerRawData: Data = Data()
    var contentViewerImageTextureID: ImTextureID = ImTextureID_Invalid
    var contentViewerImageSize: ImVec2 = ImVec2(0, 0)
    private var contentViewerDecodeTask: Task<Void, Never>?

    /// Inline Resource Viewer (ResEdit-style)
    @State var showResourceViewer: Bool = false
    @State var resourceViewerFileName: String = ""
    @State var resourceViewerSelectedTypeIndex: Int32 = 0
    @State var resourceViewerSelectedResIndex: Int32 = 0
    @State var resourceViewerShowHex: Bool = false
    private(set) var resourceViewerParsed: [ResourceFork.Resource] = []
    private(set) var resourceViewerTypes: [(type: String, count: Int)] = []
    private(set) var resourceViewerSelectedHex: String = ""
    private(set) var resourceViewerSelectedDecoded: String = ""
    var resourceViewerPreviewTextureID: ImTextureID = ImTextureID_Invalid
    var resourceViewerPreviewImageSize: ImVec2 = ImVec2(0, 0)
    private var lastSelectedResKey: String = ""

    /// Demo/QA hook for automated screenshot capture to open a context menu on a specific node.
    var demoOpenContextMenuNodeID: UInt32? = nil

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

    init(volume: HFSVolume, sourceName: String, sourceLocation: String) {
        self.volume = volume
        self.sourceName = sourceName
        self.sourceLocation = sourceLocation
        loadCurrentDirectory()
        // Default to Icon View if root items have Finder positions, otherwise List View
        let hasPositions = items.contains { item in
            guard let fi = item.finderInfo else { return false }
            return fi.location.h != 0 || fi.location.v != 0
        }
        self.viewMode = hasPositions ? .icon : .list
    }

    func close() {
        destroyContentViewerTexture()
        destroyResourcePreviewTexture()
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
                let lSize = lhs.dataForkLength + lhs.resourceForkLength
                let rSize = rhs.dataForkLength + rhs.resourceForkLength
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
        currentDirectoryID = folder.nodeID
        pathComponents.append(folder.name)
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
                if let hfsItem = volume.item(nodeID: item.nodeID),
                   let rsrc = try? volume.readResourceFork(of: hfsItem),
                   let parsed = ResourceFork.parse(rsrc),
                   let icon = Self.extractBestIcon(from: parsed) {
                    let bytes = [UInt8](icon.rgba)
                    let tex = bytes.withUnsafeBufferPointer { ptr in
                        CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(icon.width), Int32(icon.height))
                    }
                    if tex != ImTextureID_Invalid {
                        iconTextures[item.nodeID] = tex
                    }
                }
            }
            if let custom = iconTextures[item.nodeID] {
                return (custom, tint)
            }
        }
        let tex = SystemIconTextures.shared.textureFor(item: item, large: size >= 24, transform: [])
        return (tex, tint)
    }

    private static func extractBestIcon(from resources: [ResourceFork.Resource]) -> MacIconParser.MacIcon? {
        MacIconParser.extractIconWithMetadata(from: resources, preferSmall: false)?.icon
    }

    // MARK: - Content & Resource Viewers

    func openContentViewer(for item: AFPFileInfo) {
        guard !item.isDirectory, let hfsItem = volume.item(nodeID: item.nodeID) else { return }
        contentViewerDecodeTask?.cancel()
        contentViewerDecodeTask = nil
        destroyContentViewerTexture()
        do {
            let data = try volume.readDataFork(of: hfsItem)
            contentViewerFileName = item.name
            contentViewerRawData = data
            if let (rgba, w, h) = PlatformBridge.decodeImage(data), w > 0, h > 0, w <= 4096, h <= 4096 {
                let tex = rgba.withUnsafeBufferPointer { ptr in
                    CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(w), Int32(h))
                }
                if tex != ImTextureID_Invalid {
                    contentViewerImageTextureID = tex
                    contentViewerImageSize = ImVec2(Float(w), Float(h))
                }
            } else if Self.looksLikeNonPNGImageData(data) {
                contentViewerText = ""
                let targetName = item.name
                contentViewerDecodeTask = Task { @MainActor [weak self] in
                    let decoded = await PlatformBridge.decodeImageAsync(data)
                    guard let self,
                          !Task.isCancelled,
                          self.showContentViewer,
                          self.contentViewerFileName == targetName else {
                        return
                    }
                    if let (rgba, w, h) = decoded, w > 0, h > 0, w <= 4096, h <= 4096 {
                        let tex = rgba.withUnsafeBufferPointer { ptr in
                            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(w), Int32(h))
                        }
                        if tex != ImTextureID_Invalid {
                            self.destroyContentViewerTexture()
                            self.contentViewerImageTextureID = tex
                            self.contentViewerImageSize = ImVec2(Float(w), Float(h))
                            return
                        }
                    }
                    self.decodeContentViewerText()
                }
            } else {
                decodeContentViewerText()
            }
            showContentViewer = true
        } catch {
            onError?(error.localizedDescription)
        }
    }

    private static func looksLikeNonPNGImageData(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let base = data.startIndex
        if data[base] == 0xFF && data[base + 1] == 0xD8 && data[base + 2] == 0xFF { return true } // JPEG
        if data[base] == 0x47 && data[base + 1] == 0x49 && data[base + 2] == 0x46 && data[base + 3] == 0x38 { return true } // GIF
        if data[base] == 0x42 && data[base + 1] == 0x4D { return true } // BMP
        if data.count >= 12
            && data[base] == 0x52 && data[base + 1] == 0x49 && data[base + 2] == 0x46 && data[base + 3] == 0x46
            && data[base + 8] == 0x57 && data[base + 9] == 0x45 && data[base + 10] == 0x42 && data[base + 11] == 0x50 { return true } // WebP
        if (data[base] == 0x49 && data[base + 1] == 0x49 && data[base + 2] == 0x2A && data[base + 3] == 0x00)
            || (data[base] == 0x4D && data[base + 1] == 0x4D && data[base + 2] == 0x00 && data[base + 3] == 0x2A) { return true } // TIFF
        return false
    }

    func decodeContentViewerText() {
        let data = contentViewerRawData
        let decoded: String
        switch contentViewerEncoding {
        case 1:
            decoded = MacRomanCodec.decode(data) ?? "(binary data, \(data.count) bytes)"
        case 2:
            decoded = String(data: data, encoding: .utf8) ?? "(not valid UTF-8, \(data.count) bytes)"
        default:
            decoded = String(data: data, encoding: .utf8)
                ?? MacRomanCodec.decode(data)
                ?? "(binary data, \(data.count) bytes)"
        }
        contentViewerText = decoded
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    func closeContentViewer() {
        contentViewerDecodeTask?.cancel()
        contentViewerDecodeTask = nil
        showContentViewer = false
        contentViewerRawData = Data()
        contentViewerText = ""
        destroyContentViewerTexture()
    }

    private func destroyContentViewerTexture() {
        if contentViewerImageTextureID != ImTextureID_Invalid {
            let tex = contentViewerImageTextureID
            contentViewerImageTextureID = ImTextureID_Invalid
            contentViewerImageSize = ImVec2(0, 0)
            DeferredActionQueue.shared.enqueue { CImGui_DestroyTexture(tex) }
        }
    }

    func openResourceViewer(for item: AFPFileInfo) {
        guard !item.isDirectory, let hfsItem = volume.item(nodeID: item.nodeID) else { return }
        destroyResourcePreviewTexture()
        do {
            let data = try volume.readResourceFork(of: hfsItem)
            resourceViewerFileName = item.name
            resourceViewerSelectedTypeIndex = 0
            resourceViewerSelectedResIndex = 0
            lastSelectedResKey = ""
            if let parsed = ResourceFork.parse(data), !parsed.isEmpty {
                resourceViewerParsed = parsed
                var counts: [String: Int] = [:]
                for r in parsed { counts[r.type.stringValue, default: 0] += 1 }
                resourceViewerTypes = counts
                    .map { (type: $0.key, count: $0.value) }
                    .sorted { $0.type.localizedCaseInsensitiveCompare($1.type) == .orderedAscending }
                updateSelectedResourcePreview()
            } else {
                resourceViewerParsed = []
                resourceViewerTypes = []
                resourceViewerSelectedHex = Self.hexDump(data, limit: 8192)
                resourceViewerSelectedDecoded = ""
            }
            showResourceViewer = true
        } catch {
            onError?(error.localizedDescription)
        }
    }

    func resourcesForSelectedType() -> [ResourceFork.Resource] {
        let idx = Int(resourceViewerSelectedTypeIndex)
        guard idx >= 0, idx < resourceViewerTypes.count else { return [] }
        let typeStr = resourceViewerTypes[idx].type
        return resourceViewerParsed.filter { $0.type.stringValue == typeStr }.sorted { $0.id < $1.id }
    }

    func updateSelectedResourcePreview() {
        let list = resourcesForSelectedType()
        guard !list.isEmpty else {
            lastSelectedResKey = ""
            resourceViewerSelectedHex = ""
            resourceViewerSelectedDecoded = ""
            destroyResourcePreviewTexture()
            return
        }
        if resourceViewerSelectedResIndex < 0 || Int(resourceViewerSelectedResIndex) >= list.count {
            resourceViewerSelectedResIndex = 0
        }
        let res = list[Int(resourceViewerSelectedResIndex)]
        let key = "\(res.type.stringValue)#\(res.id)"
        guard key != lastSelectedResKey else { return }
        lastSelectedResKey = key

        destroyResourcePreviewTexture()
        resourceViewerSelectedHex = Self.hexDump(res.data, limit: 8192)
        resourceViewerSelectedDecoded = Self.decodeResourceText(res)

        let typeStr = res.type.stringValue
        if ["ICN#", "icl8", "icl4", "ics#", "ics8", "ics4"].contains(typeStr) {
            let maskType = typeStr.hasPrefix("ics") ? "ics#" : "ICN#"
            let maskData = (typeStr == maskType)
                ? nil
                : resourceViewerParsed.first { $0.type.stringValue == maskType && $0.id == res.id }?.data
            if let icon = MacIconParser.parseIcon(data: res.data, type: typeStr, maskData: maskData) {
                let bytes = [UInt8](icon.rgba)
                let tex = bytes.withUnsafeBufferPointer { ptr in
                    CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(icon.width), Int32(icon.height))
                }
                if tex != ImTextureID_Invalid {
                    resourceViewerPreviewTextureID = tex
                    resourceViewerPreviewImageSize = ImVec2(Float(icon.width), Float(icon.height))
                }
            }
        }
    }

    func closeResourceViewer() {
        showResourceViewer = false
        destroyResourcePreviewTexture()
    }

    private func destroyResourcePreviewTexture() {
        if resourceViewerPreviewTextureID != ImTextureID_Invalid {
            let tex = resourceViewerPreviewTextureID
            resourceViewerPreviewTextureID = ImTextureID_Invalid
            resourceViewerPreviewImageSize = ImVec2(0, 0)
            DeferredActionQueue.shared.enqueue { CImGui_DestroyTexture(tex) }
        }
    }

    // MARK: - Extraction & Export

    /// Extract a single file from the HFS volume to a local file URL with ResourceFork + FinderInfo xattrs.
    func extractSingleFile(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory, let hfsItem = volume.item(nodeID: item.nodeID) else { return }
        do {
            let macFile = try volume.extractFile(hfsItem)
            try Self.writeClassicMacFileLocally(macFile, to: localURL)
            PlatformBridge.finalizeExportFile(at: localURL)
        } catch {
            onError?(error.localizedDescription)
        }
    }

    /// Extract one or more files/folders (recursively) into a local directory with ResourceFork + FinderInfo preserved.
    func extractItems(_ targetItems: [AFPFileInfo], to destinationDirectory: URL) {
        let hfsItems = targetItems.compactMap { volume.item(nodeID: $0.nodeID) }
        guard !hfsItems.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            let canonicalRoot = destinationDirectory.standardizedFileURL.resolvingSymlinksInPath().path
            for hfsItem in hfsItems {
                try extractRecursive(hfsItem, canonicalRoot: canonicalRoot, into: destinationDirectory, depth: 0)
            }
            PlatformBridge.finalizeExportDirectory(at: destinationDirectory)
        } catch {
            onError?(error.localizedDescription)
        }
    }

    /// Extract the entire HFS volume into a local folder named after the volume.
    func extractEntireVolume(to parentDirectory: URL) {
        do {
            try FileManager.default.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
            let canonicalParent = parentDirectory.standardizedFileURL.resolvingSymlinksInPath().path
            let volFolder = try Self.resolveSafeExtractionURL(
                canonicalRootPath: canonicalParent,
                parentURL: parentDirectory,
                componentName: Self.safeLocalName(volume.volumeName),
                isDirectory: true
            )
            let rootItems = volume.contents(ofDirectoryID: HFSVolume.rootDirectoryID).map(Self.makeAFPFileInfo)
            extractItems(rootItems, to: volFolder)
            PlatformBridge.finalizeExportDirectory(at: parentDirectory)
        } catch {
            onError?(error.localizedDescription)
        }
    }

    /// Export a single HFS file cleanly as MacBinary III (`.bin`).
    func exportAsMacBinary(_ item: AFPFileInfo, to localURL: URL) {
        guard !item.isDirectory, let hfsItem = volume.item(nodeID: item.nodeID) else { return }
        do {
            let macFile = try volume.extractFile(hfsItem)
            let encoded = MacBinary.encode(macFile, version: .v3)
            try PlatformBridge.writeExportFile(data: encoded, to: localURL)
        } catch {
            onError?(error.localizedDescription)
        }
    }

    /// Copy selected HFS items directly into an open writable AFP Finder window with resource forks + FinderInfo intact.
    func copyItems(_ targetItems: [AFPFileInfo], to targetSession: BrowserSession) {
        let hfsItems = targetItems.compactMap { volume.item(nodeID: $0.nodeID) }
        guard !hfsItems.isEmpty else { return }
        targetSession.uploadHFSItems(hfsItems, from: volume)
    }

    private func extractRecursive(
        _ item: HFSCatalogItem,
        canonicalRoot: String,
        into parentDir: URL,
        depth: Int
    ) throws {
        guard depth < 64 else {
            throw BrowserTransferError.maxDepthExceeded
        }
        let safeName = Self.safeLocalName(item.name)
        let targetURL = try Self.resolveSafeExtractionURL(
            canonicalRootPath: canonicalRoot,
            parentURL: parentDir,
            componentName: safeName,
            isDirectory: item.isDirectory
        )
        if item.isDirectory {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            for child in volume.contents(ofDirectoryID: item.nodeID) {
                try extractRecursive(child, canonicalRoot: canonicalRoot, into: targetURL, depth: depth + 1)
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
        }
    }

    /// Validate that `componentName` under `parentURL` cannot traverse outside `canonicalRootPath`
    /// via `..`, path separators, or pre-existing symbolic links.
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

        let resolvedPath = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        let requiredPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
        guard resolvedPath.hasPrefix(requiredPrefix) else {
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
        let fiData = file.finderInfo.data
        #if os(macOS)
        if !file.resourceFork.isEmpty {
            PlatformBridge.writeXattr(localURL.path, name: ClassicMacMetadata.resourceFork, data: file.resourceFork)
        }
        if fiData.count == 32 {
            PlatformBridge.writeXattr(localURL.path, name: ClassicMacMetadata.finderInfo, data: fiData)
        }
        #else
        let hasFinderInfo = fiData.count == 32 && fiData.contains(where: { $0 != 0 })
        if !file.resourceFork.isEmpty || hasFinderInfo {
            let sidecarURL = localURL.deletingLastPathComponent()
                .appendingPathComponent("._\(localURL.lastPathComponent)", isDirectory: false)
            let adData = AppleDouble.build(
                finderInfo: hasFinderInfo ? fiData : nil,
                resourceFork: file.resourceFork.isEmpty ? nil : file.resourceFork
            )
            try adData.writeAtomicallyIfSupported(to: sidecarURL)
        }
        #endif
        var attrs: [FileAttributeKey: Any] = [:]
        if let cr = file.creationDate { attrs[.creationDate] = cr }
        if let md = file.modificationDate { attrs[.modificationDate] = md }
        if !attrs.isEmpty {
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: localURL.path)
        }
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
        var attrs: [FileAttributeKey: Any] = [:]
        if let cr = creationDate { attrs[.creationDate] = cr }
        if let md = modificationDate { attrs[.modificationDate] = md }
        if !attrs.isEmpty {
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: dirURL.path)
        }
    }

    nonisolated static func safeLocalName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: ":")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: "\0", with: "")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "Untitled"
        }
        return cleaned
    }

    private static func decodeResourceText(_ res: ResourceFork.Resource) -> String {
        switch res.type.stringValue {
        case "TEXT":
            return (MacRomanCodec.decode(res.data) ?? "")
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        case "STR ":
            guard !res.data.isEmpty else { return "(empty)" }
            let len = Int(res.data[0])
            guard 1 + len <= res.data.count else { return "(truncated)" }
            return MacRomanCodec.decode(res.data.subdata(in: 1..<(1 + len))) ?? ""
        case "STR#":
            guard res.data.count >= 2 else { return "(empty)" }
            let count = Int(res.data.readUInt16(at: 0))
            var offset = 2
            var lines: [String] = []
            for idx in 1...max(1, min(count, 2000)) {
                guard offset < res.data.count else { break }
                let len = Int(res.data[offset]); offset += 1
                guard offset + len <= res.data.count else { break }
                let str = MacRomanCodec.decode(res.data.subdata(in: offset..<(offset + len))) ?? ""
                offset += len
                lines.append("[\(idx)] \(str)")
            }
            return lines.joined(separator: "\n")
        default:
            return ""
        }
    }

    private static func hexDump(_ data: Data, limit: Int = 4096) -> String {
        let displaySize = min(data.count, limit)
        var lines: [String] = []
        var offset = 0
        while offset < displaySize {
            let lineEnd = min(offset + 16, displaySize)
            let bytes = data[offset..<lineEnd]
            var line = String(format: "%04X: ", offset)
            for (i, b) in bytes.enumerated() {
                line += String(format: "%02X ", b)
                if i == 7 { line += " " }
            }
            let missing = 16 - bytes.count
            if missing > 0 {
                for i in 0..<missing {
                    line += "   "
                    if bytes.count + i == 7 { line += " " }
                }
            }
            line += " "
            for b in bytes {
                line += (b >= 0x20 && b <= 0x7E) ? String(UnicodeScalar(b)) : "."
            }
            lines.append(line)
            offset += 16
        }
        return lines.joined(separator: "\n")
    }
}
