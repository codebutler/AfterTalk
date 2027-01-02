// ResourceViewerState.swift
// AfterTalkGUI
//
// Shared @MainActor state controller for the ResEdit-style Resource Viewer,
// reused by both live AFP file browsers (BrowserSession) and HFS disk image
// browsers (DiskImageSession) so structured previews, 68K disassembly, audio
// playback, and 1-click export stay 100% consistent with zero duplication.

import Foundation
import CImGui
import SwiftImGui
import ClassicMacArchives
import ClassicMacFormats

/// Shared ResEdit-style Resource Viewer state & texture lifecycle controller.
@MainActor
final class ResourceViewerState {
    // MARK: - Window & Loading State

    @State var isOpen: Bool = false
    @State var fileName: String = ""
    @State var rawForkData: Data = Data()
    @State var isLoading: Bool = false
    /// Why the fork could not be read.
    @State var errorText: String = ""

    // MARK: - Selection & Navigation

    @State var selectedTypeIndex: Int32 = 0
    @State var selectedResIndex: Int32 = 0
    /// Active Platinum CDEF 8 inspector tab (`0` = Preview / Disassembly, `1` = Hex Dump).
    @State var activeInspectorTab: Int32 = 0
    let styledTextState = SelectableTextState()
    @State var pictFitToWindow: Bool = true
    @State var stylShowTable: Bool = false
    @State var showCursorHotspot: Bool = true
    @State var selectedPaletteIndex: Int = 0
    @State var selectedDITLItemIndex: Int = -1
    @State var disasmFilterText: String = ""
    @State var fontSampleText: String = "The quick brown fox jumps over the lazy dog. 0123456789"
    private var lastRenderedFontSample: String = ""

    /// Fixed-width in-place Copy button feedback deadline (no layout shift).
    var copyFeedbackUntil: Date = .distantPast
    var copyFeedbackTag: String = ""

    // MARK: - Parsed Resource Fork & Active Selection

    private(set) var parsedResources: [ResourceFork.Resource] = []
    private(set) var resourceTypes: [(type: String, count: Int)] = []
    private(set) var forkHexDump: String = ""
    private(set) var selectedHexDump: String = ""
    private(set) var selectedFormattedText: String = ""
    private(set) var decodedResource: DecodedMacResource? = nil
    private(set) var soundPeaks: [(min: Float, max: Float)] = []
    private(set) var lastSelectedKey: String = ""

    // MARK: - GPU Textures (Primary, Mask / Secondary, Tiled Swatch)

    var primaryTextureID: ImTextureID = ImTextureID_Invalid
    var primaryTextureSize: ImVec2 = ImVec2(0, 0)
    var primaryRGBA: [UInt8] = []

    var secondaryTextureID: ImTextureID = ImTextureID_Invalid
    var secondaryTextureSize: ImVec2 = ImVec2(0, 0)

    let soundPlayer = MacSoundPlayer()

    /// Goes up with each resource that is shown. Another file can have one with the same type and number.
    private var previewCount = 0

    // MARK: - Lifecycle & Loading

    func beginLoading(fileName: String) {
        destroyTextures()
        soundPlayer.stop()
        self.fileName = fileName
        rawForkData = Data()
        parsedResources = []
        resourceTypes = []
        forkHexDump = ""
        selectedHexDump = ""
        selectedFormattedText = ""
        decodedResource = nil
        soundPeaks = []
        selectedTypeIndex = 0
        selectedResIndex = 0
        activeInspectorTab = 0
        selectedPaletteIndex = 0
        selectedDITLItemIndex = -1
        disasmFilterText = ""
        lastSelectedKey = ""
        errorText = ""
        isLoading = true
        isOpen = true
    }

    func showError(_ message: String) {
        errorText = message
        isLoading = false
    }

    func load(data: Data, fileName: String) {
        destroyTextures()
        soundPlayer.stop()
        rawForkData = data
        errorText = ""
        self.fileName = fileName
        forkHexDump = MacResourceDecoder.formatHexDump(data, limit: 8192)
        selectedTypeIndex = 0
        selectedResIndex = 0
        activeInspectorTab = 0
        selectedPaletteIndex = 0
        selectedDITLItemIndex = -1
        disasmFilterText = ""
        lastSelectedKey = ""
        isLoading = false

        if let parsed = ResourceFork.parse(data), !parsed.isEmpty {
            parsedResources = parsed
            var counts: [String: Int] = [:]
            for r in parsed {
                counts[r.type.stringValue, default: 0] += 1
            }
            resourceTypes = counts
                .map { (type: $0.key, count: $0.value) }
                .sorted { $0.type.localizedCaseInsensitiveCompare($1.type) == .orderedAscending }
            updateSelectedResourcePreview()
        } else {
            parsedResources = []
            resourceTypes = []
            selectedHexDump = forkHexDump
            selectedFormattedText = ""
            decodedResource = nil
        }
        isOpen = true
    }

    func resourcesForSelectedType() -> [ResourceFork.Resource] {
        let idx = Int(selectedTypeIndex)
        guard idx >= 0, idx < resourceTypes.count else { return [] }
        let typeStr = resourceTypes[idx].type
        return parsedResources
            .filter { $0.type.stringValue == typeStr }
            .sorted { $0.id < $1.id }
    }

    func currentResource() -> ResourceFork.Resource? {
        let list = resourcesForSelectedType()
        let idx = Int(selectedResIndex)
        guard idx >= 0, idx < list.count else { return nil }
        return list[idx]
    }

    /// Re-decodes the selected resource and uploads any preview textures (icon, mask, cursor, pattern, font, PICT).
    func updateSelectedResourcePreview(force: Bool = false) {
        let list = resourcesForSelectedType()
        guard !list.isEmpty else {
            lastSelectedKey = ""
            selectedHexDump = ""
            selectedFormattedText = ""
            decodedResource = nil
            soundPeaks = []
            destroyTextures()
            return
        }
        if selectedResIndex < 0 || Int(selectedResIndex) >= list.count {
            selectedResIndex = 0
        }
        let res = list[Int(selectedResIndex)]
        let key = "\(res.type.stringValue)#\(res.id)"
        guard force || key != lastSelectedKey else { return }
        lastSelectedKey = key
        previewCount += 1

        soundPlayer.stop()
        destroyTextures()
        decodedResource = nil
        soundPeaks = []
        primaryRGBA = []
        selectedPaletteIndex = 0
        selectedDITLItemIndex = -1
        lastRenderedFontSample = ""

        selectedHexDump = MacResourceDecoder.formatHexDump(res.data, limit: 8192)

        let typeStr = res.type.stringValue
        let decoded = MacResourceDecoder.decode(
            type: typeStr,
            id: res.id,
            data: res.data,
            allResources: parsedResources
        )
        decodedResource = decoded
        selectedFormattedText = decoded.map { MacResourceDecoder.formatText(for: $0) } ?? ""

        // If the resource has no structured preview, show Hex Dump tab immediately.
        if decoded == nil {
            activeInspectorTab = 1
        } else if activeInspectorTab != 0 && activeInspectorTab != 1 {
            activeInspectorTab = 0
        }

        guard let decoded else { return }

        switch decoded {
        case .sound(let sound):
            soundPeaks = sound.waveformPeaks(bucketCount: 160)

        case .pict(let pict):
            if let uploaded = QuickLookController.uploadPICT(pict) {
                primaryRGBA = uploaded.rgba
                primaryTextureID = uploaded.texID
                primaryTextureSize = ImVec2(Float(uploaded.width), Float(uploaded.height))
                if !pict.embeddedImages.isEmpty, pict.embeddedImageData == nil {
                    let expected = previewCount
                    Task { @MainActor [weak self] in
                        guard let drawn = await PICTImages.draw(in: res.data, decoded: pict), let self, self.isOpen,
                              self.previewCount == expected,
                              let texID = QuickLookController.uploadRGBATexture(
                                  drawn.rgba, width: drawn.width, height: drawn.height
                              ) else { return }
                        self.destroyPrimaryTexture()
                        self.primaryRGBA = drawn.rgba
                        self.primaryTextureID = texID
                        self.primaryTextureSize = ImVec2(Float(drawn.width), Float(drawn.height))
                    }
                } else if let embedded = pict.embeddedImageData,
                   PlatformBridge.decodeImage(embedded) == nil {
                    let expected = previewCount
                    Task { @MainActor [weak self] in
                        guard let self,
                              let asyncDecoded = await PlatformBridge.decodeImageAsync(embedded),
                              self.isOpen,
                              self.previewCount == expected,
                              let texID = QuickLookController.uploadRGBATexture(
                                asyncDecoded.rgba,
                                width: asyncDecoded.width,
                                height: asyncDecoded.height
                              ) else {
                            return
                        }
                        self.destroyPrimaryTexture()
                        self.primaryRGBA = asyncDecoded.rgba
                        self.primaryTextureID = texID
                        self.primaryTextureSize = ImVec2(Float(asyncDecoded.width), Float(asyncDecoded.height))
                    }
                }
            }

        case .styledText(_, let doc):
            stylShowTable = (doc == nil)

        case .icon(let icon, let maskRGBA):
            let bytes = [UInt8](icon.rgba)
            uploadPrimary(bytes, width: icon.width, height: icon.height)
            if let maskRGBA {
                uploadSecondary(maskRGBA, width: icon.width, height: icon.height)
            }

        case .cicn(let cicn):
            uploadPrimary(cicn.rgba, width: cicn.width, height: cicn.height)
            uploadSecondary(cicn.maskRGBA, width: cicn.width, height: cicn.height)

        case .curs(let curs):
            uploadPrimary(curs.rgba, width: curs.width, height: curs.height)
            uploadSecondary(curs.maskRGBA, width: curs.width, height: curs.height)

        case .crsr(let crsr):
            uploadPrimary(crsr.rgba, width: crsr.width, height: crsr.height)
            uploadSecondary(crsr.monochromeFallback.maskRGBA, width: 16, height: 16)

        case .pat(let pat):
            uploadPrimary(pat.rgba, width: 8, height: 8)
            let tiled = pat.renderTiledRGBA(tilesX: 16, tilesY: 8)
            uploadSecondary(tiled.rgba, width: tiled.width, height: tiled.height)

        case .ppat(let ppat):
            uploadPrimary(ppat.rgba, width: ppat.width, height: ppat.height)
            let tiled = ppat.renderTiledRGBA(targetWidth: 160, targetHeight: 80)
            uploadSecondary(tiled.rgba, width: tiled.width, height: tiled.height)

        case .font(let font):
            refreshFontPreviewTexture(font: font)

        default:
            break
        }
    }

    /// Re-renders the live bitmap font sample texture whenever the user edits the sample input.
    func refreshFontPreviewTextureIfNeeded(font: MacFontResource) {
        let trimmed = fontSampleText.isEmpty ? "The quick brown fox jumps over the lazy dog." : fontSampleText
        guard trimmed != lastRenderedFontSample else { return }
        refreshFontPreviewTexture(font: font)
    }

    private func refreshFontPreviewTexture(font: MacFontResource) {
        let customLine = fontSampleText.isEmpty ? "The quick brown fox jumps over the lazy dog." : fontSampleText
        lastRenderedFontSample = customLine
        let lines = [
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
            "abcdefghijklmnopqrstuvwxyz",
            "0123456789 !@#$%&*()+-=.,?",
            customLine,
        ]
        let rendered = font.renderSampleRGBA(lines: lines, scale: 2, padding: 8)
        destroyPrimaryTexture()
        uploadPrimary(rendered.rgba, width: rendered.width, height: rendered.height)
    }

    // MARK: - 1-Click Copy & Export Actions

    /// Returns `true` while the fixed-width in-place "Copied!" button confirmation is active for `tag`.
    func isShowingCopyFeedback(tag: String) -> Bool {
        copyFeedbackTag == tag && Date() < copyFeedbackUntil
    }

    /// Copies text to the OS/browser clipboard and activates fixed-width confirmation for 1.5s.
    func copyToClipboard(_ text: String, tag: String) {
        guard !text.isEmpty else { return }
        PlatformBridge.writeClipboard(text: text, pngImage: nil)
        copyFeedbackTag = tag
        copyFeedbackUntil = Date().addingTimeInterval(1.5)
    }

    /// Generates a safe base filename for exporting the given resource.
    func defaultExportStem(for res: ResourceFork.Resource) -> String {
        let rawName: String
        if let n = res.name, !n.isEmpty {
            rawName = n
        } else {
            let cleanType = res.type.stringValue.filter { $0 != " " && $0 != "/" && $0 != ":" }
            rawName = "\(cleanType.isEmpty ? "rsrc" : cleanType)_\(res.id)"
        }
        let cleaned = rawName.map { ch -> Character in
            (ch == "/" || ch == "\\" || ch == ":" || ch == "\0") ? "-" : ch
        }
        let result = String(cleaned)
        return result.isEmpty ? "resource_\(res.id)" : result
    }

    /// Exports the currently decoded visual resource (or PICT async-decoded RGBA) as PNG.
    func exportCurrentPNG(for res: ResourceFork.Resource) {
        let pngData: Data?
        let w = Int(primaryTextureSize.x)
        let h = Int(primaryTextureSize.y)
        if case .pict = decodedResource, !primaryRGBA.isEmpty, w > 0, h > 0 {
            pngData = MacIconParser.encodePNG(rgba: Data(primaryRGBA), width: w, height: h)
        } else if let decoded = decodedResource {
            pngData = MacResourceDecoder.exportPNG(for: decoded)
        } else {
            pngData = nil
        }
        guard let pngData else { return }
        let stem = defaultExportStem(for: res)
        let name = stem.lowercased().hasSuffix(".png") ? stem : "\(stem).png"
        PlatformBridge.exportFile(title: "Export Resource as PNG", defaultName: name, data: pngData)
    }

    /// Exports a `'snd '` resource as a PCM WAV file.
    func exportCurrentWAV(sound: DecodedMacSound, res: ResourceFork.Resource) {
        let stem = defaultExportStem(for: res)
        let name = stem.lowercased().hasSuffix(".wav") ? stem : "\(stem).wav"
        PlatformBridge.exportFile(title: "Export Sound as WAV", defaultName: name, data: sound.wavData())
    }

    /// Exports 68K disassembly as `.s` or decoded text/hex as `.txt`.
    func exportText(_ text: String, res: ResourceFork.Resource, ext: String, title: String) {
        let stem = defaultExportStem(for: res)
        let suffix = ".\(ext)"
        let name = stem.lowercased().hasSuffix(suffix) ? stem : "\(stem)\(suffix)"
        PlatformBridge.exportFile(title: title, defaultName: name, data: Data(text.utf8))
    }

    /// Exports the raw resource bytes as `.bin`.
    func exportRawBytes(for res: ResourceFork.Resource) {
        let stem = defaultExportStem(for: res)
        let name = "\(stem).bin"
        PlatformBridge.exportFile(title: "Export Raw Resource Bytes", defaultName: name, data: res.data)
    }

    /// Whether the currently decoded resource supports PNG export.
    var canExportPNG: Bool {
        guard let decoded = decodedResource else { return false }
        switch decoded {
        case .pict, .icon, .cicn, .curs, .crsr, .pat, .ppat, .font:
            return true
        default:
            return false
        }
    }

    // MARK: - Texture Cleanup

    func close() {
        isOpen = false
        soundPlayer.stop()
        decodedResource = nil
        soundPeaks = []
        primaryRGBA = []
        lastSelectedKey = ""
        styledTextState.clear()
        destroyTextures()
    }

    func destroyTextures() {
        destroyPrimaryTexture()
        destroySecondaryTexture()
    }

    private func uploadPrimary(_ rgba: [UInt8], width: Int, height: Int) {
        guard let tex = QuickLookController.uploadRGBATexture(rgba, width: width, height: height) else { return }
        primaryTextureID = tex
        primaryTextureSize = ImVec2(Float(width), Float(height))
        primaryRGBA = rgba
    }

    private func uploadSecondary(_ rgba: [UInt8], width: Int, height: Int) {
        guard let tex = QuickLookController.uploadRGBATexture(rgba, width: width, height: height) else { return }
        secondaryTextureID = tex
        secondaryTextureSize = ImVec2(Float(width), Float(height))
    }

    private func destroyPrimaryTexture() {
        if primaryTextureID != ImTextureID_Invalid {
            let tex = primaryTextureID
            primaryTextureID = ImTextureID_Invalid
            primaryTextureSize = ImVec2(0, 0)
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(tex)
            }
        }
    }

    private func destroySecondaryTexture() {
        if secondaryTextureID != ImTextureID_Invalid {
            let tex = secondaryTextureID
            secondaryTextureID = ImTextureID_Invalid
            secondaryTextureSize = ImVec2(0, 0)
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(tex)
            }
        }
    }
}
