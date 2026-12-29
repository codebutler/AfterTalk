// BrowserSession+Viewers.swift
// AfterTalkGUI
//
// Text/SimpleText/PICT/image content viewer and ResEdit-style resource fork viewer.

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
import Utilities

extension BrowserSession {
    // MARK: - File Content Reading & Text/Image Viewer

    /// Read up to `length` bytes of a file's data or resource fork in chunks
    func readFork(_ item: AFPFileInfo, resourceFork: Bool, maxLength: Int) async -> Data? {
        guard !item.isDirectory else { return nil }
        let forkLen = resourceFork ? item.resourceForkLength : item.dataForkLength
        let dirID = directoryID(for: item)
        do {
            let forkRef = try await client.openFork(
                volumeID: volumeID,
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
        } catch {
            return nil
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

    func openContentViewer(for item: AFPFileInfo, fullFile: Bool = false) {
        openQuickLook(for: item, fullFile: fullFile)
    }

    /// Directly load a QuickDraw PICT image into Quick Look (used for previews & screenshot QA).
    func setContentViewerPICT(_ data: Data, fileName: String) {
        quickLook.setPICT(data, fileName: fileName)
    }

    /// Directly load a MacPaint ('PNTG') document into Quick Look (used for previews & screenshot QA).
    func setContentViewerMacPaint(_ data: Data, fileName: String) {
        quickLook.setMacPaint(data, fileName: fileName)
    }

    /// Directly load a HyperCard ('STAK') stack into Quick Look (used for previews & screenshot QA).
    func setContentViewerHyperCard(_ data: Data, fileName: String) {
        quickLook.setHyperCard(data, fileName: fileName)
    }

    /// Directly load a SimpleText / TeachText TEXT + styl pair into Quick Look.
    func setContentViewerStyledText(textData: Data, stylData: Data, fileName: String) {
        quickLook.setStyledText(textData: textData, stylData: stylData, fileName: fileName)
    }

    /// Directly load plain text bytes into Quick Look (used for previews & screenshot QA).
    func setContentViewerPlainText(_ data: Data, fileName: String, encoding: Int32 = 0) {
        quickLook.setPlainText(data, fileName: fileName, encoding: encoding)
    }

    /// Export the currently displayed image (PICT/PNG/etc.) to a PNG file on disk.
    @discardableResult
    func exportContentViewerImagePNG(to url: URL) -> Bool {
        quickLook.exportImagePNG(to: url)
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
        destroyResourcePreviewTexture()

        resourceViewerFileName = item.name
        resourceViewerData = Data()
        resourceViewerParsed = []
        resourceViewerTypes = []
        resourceViewerHexDump = ""
        resourceViewerSelectedHex = ""
        resourceViewerSelectedDecoded = ""
        resourceViewerSelectedTypeIndex = 0
        resourceViewerSelectedResIndex = 0
        lastSelectedResKey = ""
        resourceViewerIsLoading = true
        showResourceViewer = true

        resourceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let data = await self.readFork(item, resourceFork: true, maxLength: 4 * 1024 * 1024) ?? Data()
            guard !Task.isCancelled else { return }
            self.setResourceViewer(data: data, fileName: item.name)
            self.resourceViewerIsLoading = false
        }
    }

    func setResourceViewer(data: Data, fileName: String) {
        destroyResourcePreviewTexture()
        resourceViewerData = data
        resourceViewerFileName = fileName
        resourceViewerHexDump = Self.buildHexDump(data, limit: 8192)
        resourceViewerSelectedTypeIndex = 0
        resourceViewerSelectedResIndex = 0
        lastSelectedResKey = ""

        if let parsed = ResourceFork.parse(data), !parsed.isEmpty {
            resourceViewerParsed = parsed
            var counts: [String: Int] = [:]
            for r in parsed {
                counts[r.type.stringValue, default: 0] += 1
            }
            resourceViewerTypes = counts
                .map { (type: $0.key, count: $0.value) }
                .sorted { $0.type.localizedCaseInsensitiveCompare($1.type) == .orderedAscending }
            updateSelectedResourcePreview()
        } else {
            resourceViewerParsed = []
            resourceViewerTypes = []
            resourceViewerSelectedHex = resourceViewerHexDump
            resourceViewerSelectedDecoded = ""
        }
        showResourceViewer = true
    }

    func resourcesForSelectedType() -> [ResourceFork.Resource] {
        let idx = Int(resourceViewerSelectedTypeIndex)
        guard idx >= 0, idx < resourceViewerTypes.count else { return [] }
        let typeStr = resourceViewerTypes[idx].type
        return resourceViewerParsed
            .filter { $0.type.stringValue == typeStr }
            .sorted { $0.id < $1.id }
    }

    func updateSelectedResourcePreview() {
        let list = resourcesForSelectedType()
        if list.isEmpty {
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

        resourceSoundPlayer.stop()
        destroyResourcePreviewTexture()
        resourceViewerPreviewKind = .none
        resourceViewerDecodedSound = nil
        resourceViewerSoundPeaks = []
        resourceViewerDecodedPICT = nil
        resourceViewerPreviewRGBA = []
        resourceViewerStyledDocument = nil
        resourceViewerStyleRecords = []
        resourceViewerSelectedHex = Self.buildHexDump(res.data, limit: 8192)
        resourceViewerSelectedDecoded = Self.decodeResourcePreview(res)

        let typeStr = res.type.stringValue

        // 1. Classic Mac 'snd ' sound resource
        if typeStr == "snd " {
            if let decoded = MacSoundDecoder.decode(res.data) {
                resourceViewerDecodedSound = decoded
                resourceViewerSoundPeaks = decoded.waveformPeaks(bucketCount: 160)
                resourceViewerPreviewKind = .sound
            }
            return
        }

        // 2. Classic Mac 'PICT' resource (SimpleText, Scrapbook, PICT resources)
        if typeStr == "PICT" {
            if let decoded = QuickLookController.decodeAndUploadPICT(res.data, hasFileHeader: false) {
                resourceViewerDecodedPICT = decoded.pict
                resourceViewerPreviewRGBA = decoded.rgba
                resourceViewerPreviewTextureID = decoded.texID
                resourceViewerPreviewImageSize = ImVec2(Float(decoded.width), Float(decoded.height))
                resourceViewerPreviewKind = .pict
                if let embedded = decoded.pict.embeddedImageData,
                   PlatformBridge.decodeImage(embedded) == nil {
                    let expectedKey = key
                    Task { @MainActor [weak self] in
                        guard let self,
                              let asyncDecoded = await PlatformBridge.decodeImageAsync(embedded),
                              self.showResourceViewer,
                              self.lastSelectedResKey == expectedKey,
                              let texID = QuickLookController.uploadRGBATexture(asyncDecoded.rgba, width: asyncDecoded.width, height: asyncDecoded.height) else {
                            return
                        }
                        self.destroyResourcePreviewTexture()
                        self.resourceViewerPreviewRGBA = asyncDecoded.rgba
                        self.resourceViewerPreviewTextureID = texID
                        self.resourceViewerPreviewImageSize = ImVec2(Float(asyncDecoded.width), Float(asyncDecoded.height))
                    }
                }
            }
            return
        }

        // 3. SimpleText / TeachText 'styl' resource (paired with sibling 'TEXT' resource if present)
        if typeStr == "styl" {
            if let records = MacStyledTextDecoder.parseStyleRecords(res.data) {
                resourceViewerStyleRecords = records
                let textCandidates = resourceViewerParsed.filter { $0.type.stringValue == "TEXT" }
                let pairedText = textCandidates.first { $0.id == res.id } ?? (textCandidates.count == 1 ? textCandidates.first : nil)
                if let textRes = pairedText {
                    resourceViewerStyledDocument = MacStyledTextDecoder.decode(textData: textRes.data, stylData: res.data)
                    resourceViewerStylShowTable = false
                } else {
                    resourceViewerStylShowTable = true
                }
                resourceViewerPreviewKind = .styledText
            }
            return
        }

        // 4. 'TEXT' resource paired with matching 'styl' resource in the same fork
        if typeStr == "TEXT" {
            if let stylRes = resourceViewerParsed.first(where: { $0.type.stringValue == "styl" && $0.id == res.id }),
               let styled = MacStyledTextDecoder.decode(textData: res.data, stylData: stylRes.data) {
                resourceViewerStyleRecords = styled.styleRecords
                resourceViewerStyledDocument = styled
                resourceViewerStylShowTable = false
                resourceViewerPreviewKind = .styledText
            }
            return
        }

        // 5. Classic Mac icon previews (ICN#, icl8, icl4, ics#, ics8, ics4)
        let iconTypes = ["ICN#", "icl8", "icl4", "ics#", "ics8", "ics4"]
        if iconTypes.contains(typeStr) {
            let maskType = typeStr.hasPrefix("ics") ? "ics#" : "ICN#"
            let maskData = (typeStr == maskType)
                ? nil
                : resourceViewerParsed.first { $0.type.stringValue == maskType && $0.id == res.id }?.data
            if let icon = MacIconParser.parseIcon(data: res.data, type: typeStr, maskData: maskData) {
                let bytes = [UInt8](icon.rgba)
                if let texID = QuickLookController.uploadRGBATexture(bytes, width: icon.width, height: icon.height) {
                    resourceViewerPreviewTextureID = texID
                    resourceViewerPreviewImageSize = ImVec2(Float(icon.width), Float(icon.height))
                    resourceViewerPreviewRGBA = bytes
                    resourceViewerPreviewKind = .icon
                }
            }
        }
    }

    @discardableResult
    func exportResourcePreviewPNG(to url: URL) -> Bool {
        let w = Int(resourceViewerPreviewImageSize.x)
        let h = Int(resourceViewerPreviewImageSize.y)
        guard !resourceViewerPreviewRGBA.isEmpty, w > 0, h > 0 else { return false }
        return PlatformBridge.writePNG(rgba: resourceViewerPreviewRGBA, width: w, height: h, to: url)
    }

    func closeResourceViewer() {
        resourceTask?.cancel()
        resourceTask = nil
        showResourceViewer = false
        resourceSoundPlayer.stop()
        resourceViewerDecodedSound = nil
        resourceViewerSoundPeaks = []
        resourceViewerDecodedPICT = nil
        resourceViewerPreviewRGBA = []
        resourceViewerStyledDocument = nil
        resourceViewerStyleRecords = []
        resourceViewerPreviewKind = .none
        destroyResourcePreviewTexture()
    }

    func destroyResourcePreviewTexture() {
        if resourceViewerPreviewTextureID != ImTextureID_Invalid {
            let tex = resourceViewerPreviewTextureID
            resourceViewerPreviewTextureID = ImTextureID_Invalid
            resourceViewerPreviewImageSize = ImVec2(0, 0)
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(tex)
            }
        }
    }

    private static func decodeResourcePreview(_ res: ResourceFork.Resource) -> String {
        let typeStr = res.type.stringValue
        let data = res.data
        switch typeStr {
        case "TEXT":
            let text = MacRomanCodec.decode(data) ?? String(data: data, encoding: .macOSRoman) ?? ""
            return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        case "STR ":
            guard !data.isEmpty else { return "(empty)" }
            let len = Int(data[0])
            guard 1 + len <= data.count else { return "(truncated Pascal string)" }
            let slice = data.subdata(in: 1..<(1 + len))
            return MacRomanCodec.decode(slice) ?? String(data: slice, encoding: .macOSRoman) ?? ""

        case "STR#":
            guard data.count >= 2 else { return "(empty)" }
            let count = Int(UInt16(data[0]) << 8 | UInt16(data[1]))
            var offset = 2
            var lines: [String] = []
            for idx in 1...max(1, min(count, 2000)) {
                guard offset < data.count else { break }
                let len = Int(data[offset])
                offset += 1
                guard offset + len <= data.count else { break }
                let slice = data.subdata(in: offset..<(offset + len))
                offset += len
                let str = MacRomanCodec.decode(slice) ?? String(data: slice, encoding: .macOSRoman) ?? ""
                lines.append("[\(idx)] \(str)")
            }
            return lines.isEmpty ? "(no strings)" : lines.joined(separator: "\n")

        case "vers":
            // Classic Mac 'vers' resource: major BCD (1), minor/bugfix BCD (1), stage (1), nonRel (1), region (2), short P-string, long P-string
            guard data.count >= 7 else { return "(invalid vers resource)" }
            let major = Int(data[0])
            let minor = Int((data[1] >> 4) & 0x0F)
            let bugfix = Int(data[1] & 0x0F)
            let stageByte = data[2]
            let stageName: String = switch stageByte {
            case 0x20: "development"
            case 0x40: "alpha"
            case 0x60: "beta"
            case 0x80: "final"
            default: String(format: "0x%02X", stageByte)
            }
            var offset = 6
            var shortVer = ""
            var longVer = ""
            if offset < data.count {
                let sLen = Int(data[offset]); offset += 1
                if offset + sLen <= data.count {
                    shortVer = MacRomanCodec.decode(data.subdata(in: offset..<(offset + sLen))) ?? ""
                    offset += sLen
                }
            }
            if offset < data.count {
                let lLen = Int(data[offset]); offset += 1
                if offset + lLen <= data.count {
                    longVer = MacRomanCodec.decode(data.subdata(in: offset..<(offset + lLen))) ?? ""
                }
            }
            var out = "Numeric version: \(major).\(minor).\(bugfix) (\(stageName))"
            if !shortVer.isEmpty { out += "\nShort version: \(shortVer)" }
            if !longVer.isEmpty { out += "\nGet Info string: \(longVer)" }
            return out

        default:
            return ""
        }
    }

    private static func buildHexDump(_ data: Data, limit: Int = 4096) -> String {
        let displaySize = min(data.count, limit)
        var lines: [String] = []
        lines.reserveCapacity((displaySize + 15) / 16)

        var offset = 0
        while offset < displaySize {
            let lineEnd = min(offset + 16, displaySize)
            let lineBytes = data[offset..<lineEnd]

            var line = String(format: "%04X: ", offset)
            for (i, byte) in lineBytes.enumerated() {
                line += String(format: "%02X ", byte)
                if i == 7 { line += " " }
            }
            let missing = 16 - lineBytes.count
            if missing > 0 {
                for i in 0..<missing {
                    line += "   "
                    if lineBytes.count + i == 7 { line += " " }
                }
            }
            line += " "
            for byte in lineBytes {
                if byte >= 0x20 && byte <= 0x7E {
                    line += String(UnicodeScalar(byte))
                } else {
                    line += "."
                }
            }
            lines.append(line)
            offset += 16
        }
        return lines.joined(separator: "\n")
    }

}
