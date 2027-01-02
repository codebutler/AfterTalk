// BrowserSession+Viewers.swift
// AfterTalkGUI
//
// Text/SimpleText/PICT/image content viewer and ResEdit-style resource fork viewer.

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
import ClassicMacFormats

extension BrowserSession {
    // MARK: - File Content Reading & Text/Image Viewer

    /// Read up to `length` bytes of a file's data or resource fork in chunks
    func readFork(_ item: AFPFileInfo, resourceFork: Bool, maxLength: Int) async -> Data? {
        guard !item.isDirectory else { return nil }
        return try? await forkData(of: item, resourceFork: resourceFork, maxLength: maxLength)
    }

    /// The first `maxLength` bytes of a fork.
    private func forkData(of item: AFPFileInfo, resourceFork: Bool, maxLength: Int) async throws -> Data {
        let forkLen = resourceFork ? item.resourceForkLength : item.dataForkLength
        let dirID = directoryID(for: item)
        let forkRef = try await Self.openFork(
            client: client, volumeID: volumeID,
            directoryID: dirID,
            path: item.name,
            resourceFork: resourceFork,
            accessMode: .readOnly
        )
        do {
            let capped = min(Int64(max(0, maxLength)), max(0, forkLen))
            let totalToRead = Int32(min(capped, Int64(Int32.max)))
            var result = Data()
            result.reserveCapacity(Int(totalToRead))
            var offset: Int32 = 0
            let chunkSize: Int32 = 65536
            while offset < totalToRead {
                try Task.checkCancellation()
                let toRead = min(chunkSize, totalToRead - offset)
                let chunk = try await client.read(forkRefNum: forkRef, offset: offset, length: toRead)
                if chunk.isEmpty { break }
                result.append(chunk)
                offset += Int32(chunk.count)
            }
            try? await client.closeFork(forkRef)
            return result
        } catch {
            try? await client.closeFork(forkRef)
            throw error
        }
    }

    func readFileHead(_ item: AFPFileInfo, length: Int = 4096) async -> Data? {
        await readFork(item, resourceFork: false, maxLength: length)
    }

    // MARK: - Finder-Style Quick Look & Content Viewer

    /// Ordered items matching the current browser view mode (Icon View items or expanded List View rows).
    var quickLookOrderedItems: [AFPFileInfo] {
        viewMode == .list ? listRows.map(\.item) : items
    }

    /// Formatted HFS location string for Quick Look fallback info cards.
    var quickLookWherePath: String {
        serverName.isEmpty ? hfsPath : "\(serverName) — \(hfsPath)"
    }

    /// Async AFP fork reader feeding `QuickLookController`.
    var quickLookForkReader: QuickLookForkReader {
        QuickLookForkReader(
            readDataFork: { [weak self] item, maxLen in
                guard let self else { return nil }
                return await self.readFork(item, resourceFork: false, maxLength: maxLen)
            },
            readResourceFork: { [weak self] item, maxLen in
                guard let self else { return nil }
                return await self.readFork(item, resourceFork: true, maxLength: maxLen)
            }
        )
    }

    /// Open Quick Look for `item` (files, folders, images, PICT, SimpleText, sound, archives, binary fallback).
    func openQuickLook(for item: AFPFileInfo, fullFile: Bool = false) {
        quickLook.open(
            item: item,
            wherePath: quickLookWherePath,
            reader: quickLookForkReader,
            fullFile: fullFile
        )
    }

    /// Toggle Quick Look open or closed for the currently selected item (Spacebar shortcut).
    func toggleQuickLook() {
        quickLook.toggle(
            selectedItem: selectedItem,
            wherePath: quickLookWherePath,
            reader: quickLookForkReader
        )
    }

    /// Live selection-following hook invoked each frame while the browser renders.
    func syncQuickLookSelection() {
        quickLook.syncSelectionIfNeeded(
            selectedItem: selectedItem,
            wherePath: quickLookWherePath,
            reader: quickLookForkReader
        )
    }

    /// Step selection forward or backward from Quick Look Prev/Next buttons or arrow keys.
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

    /// Opens items as a double click does: a folder in a window, a disk image in its own browser,
    /// and any other file in Quick Look.
    func openItems(_ items: [AFPFileInfo], appState: AppState?) {
        var images: [AFPFileInfo] = []
        for item in items {
            if item.isDirectory {
                if let appState { openFolderInNewWindow(item, appState: appState) }
            } else if appState != nil, ClassicMacArchiveFormat.detect(
                filename: item.name,
                fileType: item.finderInfo?.fileType,
                creator: item.finderInfo?.creator
            ) == .diskImage {
                images.append(item)
            } else {
                openContentViewer(for: item)
            }
        }
        if let appState, !images.isEmpty { openDiskImages(images, appState: appState) }
    }

    func openContentViewer(for item: AFPFileInfo, fullFile: Bool = false) {
        openQuickLook(for: item, fullFile: fullFile)
    }

    /// Directly load a QuickDraw PICT image into Quick Look (used for previews & screenshot QA).
    func setContentViewerPICT(_ data: Data, fileName: String) {
        quickLook.setPICT(data, fileName: fileName)
    }

    /// Directly load a SimpleText / TeachText TEXT + styl pair into Quick Look.
    func setContentViewerStyledText(textData: Data, stylData: Data, fileName: String) {
        quickLook.setStyledText(textData: textData, stylData: stylData, fileName: fileName)
    }

    /// Directly load plain text bytes into Quick Look (used for previews & screenshot QA).
    func setContentViewerPlainText(_ data: Data, fileName: String, encoding: Int32 = 0) {
        quickLook.setPlainText(data, fileName: fileName, encoding: encoding)
    }

    func closeContentViewer() {
        viewerTask?.cancel()
        viewerTask = nil
        quickLook.close()
    }

    // MARK: - ResEdit-Style Resource Viewer

    func openResourceViewer(for item: AFPFileInfo) {
        guard !item.isDirectory else { return }
        resourceTask?.cancel()
        resourceViewer.beginLoading(fileName: item.name)

        resourceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let data = item.resourceForkLength > 0
                    ? try await self.forkData(of: item, resourceFork: true, maxLength: ResourceFork.maxForkSize)
                    : Data()
                guard !Task.isCancelled else { return }
                self.resourceViewer.load(data: data, fileName: item.name)
            } catch {
                guard !Task.isCancelled else { return }
                self.resourceViewer.showError("The resource fork could not be read. \(error.localizedDescription)")
            }
        }
    }

    func setResourceViewer(data: Data, fileName: String) {
        resourceViewer.load(data: data, fileName: fileName)
    }

    func resourcesForSelectedType() -> [ResourceFork.Resource] {
        resourceViewer.resourcesForSelectedType()
    }

    func updateSelectedResourcePreview() {
        resourceViewer.updateSelectedResourcePreview()
    }

    func closeResourceViewer() {
        resourceTask?.cancel()
        resourceTask = nil
        resourceViewer.close()
    }

}
