// QuickLookState.swift
// AfterTalkGUI
//
// Pluggable Finder-style Quick Look preview model, provider registry, and shared
// controller powering both FileBrowserScreen (AFP) and DiskImageBrowserScreen (HFS).

import Foundation
import CImGui
import SwiftImGui
import AFPProtocol
import ClassicMacArchives
import Utilities

// MARK: - Preview Content Payloads

/// Decoded raster or QuickDraw `PICT` image ready for Platinum Quick Look display.
struct QuickLookImagePreview {
    let textureID: ImTextureID
    let width: Int
    let height: Int
    let rgba: [UInt8]
    let formatLabel: String
    let totalBytes: Int64
}

/// Decoded SimpleText styled document or plain-text preview payload.
struct QuickLookTextPreview {
    var rawData: Data
    var text: String
    var styledDocument: DecodedMacStyledText?
    let totalBytes: Int64
    let isTruncated: Bool
}

/// A single decoded `'snd '` audio track inside a System 7 Sound (`sfil`) or standalone sound file.
struct QuickLookSoundEntry {
    let id: Int16
    let name: String
    let decoded: DecodedMacSound
    let peaks: [(min: Float, max: Float)]
}

/// Decoded Classic Mac audio preview payload supporting one or more `'snd '` resources.
struct QuickLookSoundPreview {
    let entries: [QuickLookSoundEntry]
    let totalBytes: Int64
}

/// Decoded archive or disk-image summary card payload (with optional parsed HFS volume for instant browsing).
struct QuickLookArchivePreview {
    let summary: QuickLookArchiveSummary
    let parsedVolume: HFSVolume?
    let totalBytes: Int64
}

/// Decoded HyperCard 1.x/2.x stack preview payload holding parsed stack metadata,
/// active card index, GPU texture for the active card's 1-bit background+card artwork,
/// and all extracted HyperTalk scripts.
struct QuickLookHyperCardPreview {
    let stack: HyperCardStack
    var cardIndex: Int
    var cardTextureID: ImTextureID
    var cardWidth: Int
    var cardHeight: Int
    let scripts: [HyperCardScriptEntry]
    let totalBytes: Int64
}

/// Classic Mac Fallback Info Card payload for folders, applications, and binary/unknown files.
struct QuickLookFallbackInfo {
    let item: AFPFileInfo
    let wherePath: String
    let note: String?
}

/// Extension protocol allowing future Classic Mac previewers (such as MacPaint `'PNTG'`,
/// HyperCard `'STAK'`, or structured ResEdit inspectors) to render custom content inside
/// `QuickLookDialog` without modifying the dialog itself.
@MainActor
protocol QuickLookCustomPreview: AnyObject {
    /// Short subtitle shown in the Quick Look header bar (e.g. `"MacPaint, 576 × 720 px"`).
    var headerSubtitle: String { get }
    /// Render the preview body inside `QuickLookDialog`'s `@UIBuilder` content region.
    @UIBuilder func renderBody() -> Void
    /// Release any GPU textures or playback handles when Quick Look navigates away or closes.
    func cleanup()
}

/// Pluggable provider interface checked before built-in Quick Look decoders so upcoming
/// previewers (MacPaint `'PNTG'`, HyperCard `'STAK'`, ResEdit) can register cleanly.
@MainActor
protocol QuickLookPreviewProvider: AnyObject {
    /// Stable unique provider identifier (e.g. `"com.aftertalk.quicklook.macpaint"`).
    var identifier: String { get }
    /// Return `true` if this provider handles `item` (given its pre-read `category`).
    func canHandle(item: AFPFileInfo, category: QuickLookPreviewCategory) -> Bool
    /// Decode `item` from its data and/or resource fork into a `QuickLookPreviewContent`.
    func decode(item: AFPFileInfo, dataFork: Data?, resourceFork: Data?) async -> QuickLookPreviewContent?
}

/// Global registry for pluggable Quick Look preview providers.
@MainActor
final class QuickLookProviderRegistry {
    static let shared = QuickLookProviderRegistry()

    private var providers: [any QuickLookPreviewProvider] = []

    func register(_ provider: any QuickLookPreviewProvider) {
        if let idx = providers.firstIndex(where: { $0.identifier == provider.identifier }) {
            providers[idx] = provider
        } else {
            providers.append(provider)
        }
    }

    func unregister(identifier: String) {
        providers.removeAll { $0.identifier == identifier }
    }

    func matchingProvider(for item: AFPFileInfo, category: QuickLookPreviewCategory) -> (any QuickLookPreviewProvider)? {
        providers.first { $0.canHandle(item: item, category: category) }
    }
}

/// Unified decoded content displayed inside `QuickLookDialog`.
@MainActor
enum QuickLookPreviewContent {
    case loading(fileName: String)
    case image(QuickLookImagePreview)
    case styledText(QuickLookTextPreview)
    case plainText(QuickLookTextPreview)
    case sound(QuickLookSoundPreview)
    case archive(QuickLookArchivePreview)
    case hyperCard(QuickLookHyperCardPreview)
    case fallbackInfo(QuickLookFallbackInfo)
    case custom(any QuickLookCustomPreview)

    var headerSubtitle: String {
        switch self {
        case .loading:
            return "Loading..."
        case .image(let img):
            let prefix = img.formatLabel.isEmpty ? "Image" : img.formatLabel
            return "\(prefix), \(img.width) x \(img.height) px"
        case .styledText(let doc):
            let runs = doc.styledDocument?.runs.count ?? 0
            return "SimpleText, \(runs) \(runs == 1 ? "run" : "runs")"
        case .plainText(let doc):
            return "Plain Text, \(Formatters.formatSize(doc.totalBytes))"
        case .sound(let snd):
            if let first = snd.entries.first {
                return "Sound, \(String(format: "%.2f s", first.decoded.duration))"
            }
            return "Sound"
        case .archive(let arc):
            if arc.summary.itemCount > 0 {
                let unit = arc.summary.itemCount == 1 ? "item" : "items"
                return "\(arc.summary.formatLabel), \(arc.summary.itemCount) \(unit)"
            }
            return arc.summary.formatLabel
        case .hyperCard(let hc):
            let total = max(1, hc.stack.cards.count)
            return "HyperCard, Card \(hc.cardIndex + 1) of \(total)"
        case .fallbackInfo(let info):
            return Formatters.kindString(for: info.item)
        case .custom(let custom):
            return custom.headerSubtitle
        }
    }
}

// MARK: - Fork Reader Abstraction (AFP Browser & HFS Disk Image)

/// Async fork-reading abstraction allowing `QuickLookController` to operate identically
/// over AFP volumes (`BrowserSession`) and in-memory HFS disk images (`DiskImageSession`).
struct QuickLookForkReader {
    let readDataFork: @MainActor (AFPFileInfo, Int) async -> Data?
    let readResourceFork: @MainActor (AFPFileInfo, Int) async -> Data?
}

// MARK: - Shared Quick Look Controller

/// Manages Quick Look visibility, live selection-following, async cancellation, GPU image
/// texture lifetime, and `'snd '` audio playback for one Finder or Disk Image window.
@MainActor
final class QuickLookController {
    @State var isOpen: Bool = false
    @State var encoding: Int32 = 0 // 0 = Auto, 1 = MacRoman, 2 = UTF-8
    @State var imageFitToWindow: Bool = true
    @State var showStyledText: Bool = true
    @State var selectedSoundIndex: Int32 = 0
    @State var hyperCardTabIndex: Int32 = 0
    @State var hyperCardShowPartOverlays: Bool = true
    @State var hyperCardSelectedScriptIndex: Int32 = 0

    private(set) var currentItem: AFPFileInfo?
    private(set) var fileName: String = ""
    private(set) var wherePath: String = ""
    private(set) var content: QuickLookPreviewContent = .loading(fileName: "")
    let soundPlayer = MacSoundPlayer()

    /// When `true`, changing browser selection automatically updates Quick Look.
    var followsSelection: Bool = true
    /// Last browser item `nodeID` synced into Quick Look (prevents redundant reloads).
    var lastFollowedNodeID: UInt32?
    /// Guard flag preventing Spacebar from opening and closing Quick Look on the same frame.
    var didToggleThisFrame: Bool = false
    /// Content-fit signature last applied to the Quick Look window so it resizes cleanly
    /// to fit each item's content without overriding subsequent user drags.
    var lastAppliedFitKey: String = ""

    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0

    var isLoading: Bool {
        if case .loading = content { return true }
        return false
    }

    /// Toggle Quick Look open or closed for the currently selected item.
    func toggle(
        selectedItem: AFPFileInfo?,
        wherePath: String,
        reader: QuickLookForkReader
    ) {
        didToggleThisFrame = true
        if isOpen {
            close()
            return
        }
        guard let item = selectedItem else { return }
        open(item: item, wherePath: wherePath, reader: reader)
    }

    /// Live selection-following hook called from the owning browser window each frame.
    func syncSelectionIfNeeded(
        selectedItem: AFPFileInfo?,
        wherePath: String,
        reader: QuickLookForkReader
    ) {
        guard isOpen, followsSelection, let item = selectedItem else { return }
        guard item.nodeID != lastFollowedNodeID else { return }
        open(item: item, wherePath: wherePath, reader: reader)
    }

    /// Cancel any in-flight preview load, stop audio, release previous texture, and load `item`.
    func open(
        item: AFPFileInfo,
        wherePath: String,
        reader: QuickLookForkReader,
        fullFile: Bool = false
    ) {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        let gen = loadGeneration

        soundPlayer.stop()
        releaseActiveResources()

        currentItem = item
        fileName = item.name
        self.wherePath = wherePath
        followsSelection = true
        lastFollowedNodeID = item.nodeID
        imageFitToWindow = true
        showStyledText = true
        selectedSoundIndex = 0
        hyperCardTabIndex = 0
        hyperCardShowPartOverlays = true
        hyperCardSelectedScriptIndex = 0
        isOpen = true

        let category = QuickLookClassifier.classifyMetadata(
            name: item.name,
            isDirectory: item.isDirectory,
            fileType: item.finderInfo?.fileType,
            creator: item.finderInfo?.creator,
            dataForkLength: item.dataForkLength,
            resourceForkLength: item.resourceForkLength
        )

        // Folders render instantaneously as a Classic Mac Fallback Info Card (zero network I/O)
        if category == .folder {
            content = .fallbackInfo(QuickLookFallbackInfo(item: item, wherePath: wherePath, note: nil))
            return
        }

        // Check registered custom providers before built-in decoders (e.g. MacPaint / HyperCard / ResEdit)
        if let customProvider = QuickLookProviderRegistry.shared.matchingProvider(for: item, category: category) {
            content = .loading(fileName: item.name)
            loadTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let data = item.dataForkLength > 0
                    ? await reader.readDataFork(item, 8 * 1024 * 1024)
                    : nil
                guard !Task.isCancelled, gen == self.loadGeneration else { return }
                let rsrc = item.resourceForkLength > 0
                    ? await reader.readResourceFork(item, 4 * 1024 * 1024)
                    : nil
                guard !Task.isCancelled, gen == self.loadGeneration else { return }
                let customContent = await customProvider.decode(item: item, dataFork: data, resourceFork: rsrc)
                guard !Task.isCancelled, gen == self.loadGeneration else {
                    if let customContent { Self.releaseResources(of: customContent) }
                    return
                }
                if let customContent {
                    self.content = customContent
                    return
                }
                self.content = .fallbackInfo(QuickLookFallbackInfo(item: item, wherePath: wherePath, note: nil))
            }
            return
        }

        // Known binary executables / system files (e.g. APPL, INIT, cdev) render immediately as Info Card
        if category == .binaryFallback,
           !QuickLookClassifier.shouldProbeDataFork(
               name: item.name,
               isDirectory: item.isDirectory,
               fileType: item.finderInfo?.fileType,
               dataForkLength: item.dataForkLength
           ) {
            content = .fallbackInfo(QuickLookFallbackInfo(item: item, wherePath: wherePath, note: nil))
            return
        }

        // Oversized archives/disk images show an instant metadata summary card rather than pulling 100 MB on scrub
        let archiveCapBytes: Int64 = 16 * 1024 * 1024
        if case .archive(let fmt) = category, item.dataForkLength > archiveCapBytes {
            let summary = QuickLookClassifier.metadataOnlyArchiveSummary(
                filename: item.name,
                format: fmt,
                fileSize: item.dataForkLength
            )
            content = .archive(QuickLookArchivePreview(summary: summary, parsedVolume: nil, totalBytes: item.dataForkLength))
            return
        }
        if category == .diskImage, item.dataForkLength > archiveCapBytes {
            let summary = QuickLookClassifier.metadataOnlyArchiveSummary(
                filename: item.name,
                format: .diskImage,
                fileSize: item.dataForkLength
            )
            content = .archive(QuickLookArchivePreview(summary: summary, parsedVolume: nil, totalBytes: item.dataForkLength))
            return
        }

        content = .loading(fileName: item.name)

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.decodeAndPopulate(
                item: item,
                category: category,
                wherePath: wherePath,
                reader: reader,
                fullFile: fullFile,
                generation: gen
            )
        }
    }

    /// Decoding a large archive or sound takes long enough to hold up drawing, so it runs off the main actor.
    private nonisolated static func inBackground<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result {
        await Task.detached(priority: .userInitiated, operation: work).value
    }

    private nonisolated static func inspectArchive(
        _ data: Data, filename: String, formatHint: ClassicMacArchiveFormat?
    ) async -> (summary: QuickLookArchiveSummary, volume: HFSVolume?)? {
        await inBackground {
            QuickLookClassifier.inspectArchiveSummary(data: data, filename: filename, formatHint: formatHint)
        }
    }

    /// The playable `snd ` resources of a resource fork, by ID.
    private nonisolated static func soundEntries(inResourceFork fork: Data) -> [QuickLookSoundEntry] {
        (ResourceFork.parse(fork) ?? [])
            .filter { $0.type.stringValue == "snd " }
            .sorted { $0.id < $1.id }
            .compactMap { resource in
                guard let decoded = MacSoundDecoder.decode(resource.data) else { return nil }
                let name = resource.name.flatMap { $0.isEmpty ? nil : $0 } ?? "Sound #\(resource.id)"
                return soundEntry(id: resource.id, name: name, decoded: decoded)
            }
    }

    private nonisolated static func soundEntry(id: Int16, name: String, decoded: DecodedMacSound) -> QuickLookSoundEntry {
        QuickLookSoundEntry(id: id, name: name, decoded: decoded, peaks: decoded.waveformPeaks(bucketCount: 160))
    }

    private func decodeAndPopulate(
        item: AFPFileInfo,
        category: QuickLookPreviewCategory,
        wherePath: String,
        reader: QuickLookForkReader,
        fullFile: Bool,
        generation gen: UInt64
    ) async {
        // 1. Classic Mac Audio ('sfil' System 7 Sound & standalone 'snd ')
        if category == .sound {
            var soundEntries: [QuickLookSoundEntry] = []
            if item.resourceForkLength > 0,
               let rsrcData = await reader.readResourceFork(item, 4 * 1024 * 1024),
               !Task.isCancelled, gen == loadGeneration {
                soundEntries = await Self.inBackground { Self.soundEntries(inResourceFork: rsrcData) }
            }
            if soundEntries.isEmpty, item.dataForkLength > 0,
               let data = await reader.readDataFork(item, 4 * 1024 * 1024),
               !Task.isCancelled, gen == loadGeneration {
                let name = item.name
                soundEntries = await Self.inBackground {
                    MacSoundDecoder.decode(data).map { [Self.soundEntry(id: 128, name: name, decoded: $0)] } ?? []
                }
            }
            guard !Task.isCancelled, gen == loadGeneration else { return }
            if !soundEntries.isEmpty {
                let totalBytes = item.totalForkLength
                content = .sound(QuickLookSoundPreview(entries: soundEntries, totalBytes: totalBytes))
            } else {
                content = .fallbackInfo(QuickLookFallbackInfo(item: item, wherePath: wherePath, note: nil))
            }
            return
        }

        // 2. Determine fork read cap based on category
        let capBytes: Int = {
            if fullFile { return 16 * 1024 * 1024 }
            switch category {
            case .pict, .macPaint, .rasterImage:
                return 8 * 1024 * 1024
            case .hyperCard, .archive, .diskImage:
                return 16 * 1024 * 1024
            case .plainText, .styledText:
                return 256 * 1024
            default:
                return 256 * 1024
            }
        }()

        let data: Data
        if item.dataForkLength > 0 {
            guard let read = await reader.readDataFork(item, capBytes) else {
                guard !Task.isCancelled, gen == loadGeneration else { return }
                content = .fallbackInfo(QuickLookFallbackInfo(
                    item: item,
                    wherePath: wherePath,
                    note: "Could not read file contents."
                ))
                return
            }
            data = read
        } else {
            data = Data()
        }
        guard !Task.isCancelled, gen == loadGeneration else { return }

        let isTruncated = Int64(data.count) < item.dataForkLength

        // 3. Archives & Disk Images
        if case .archive(let fmt) = category {
            let inspected = await Self.inspectArchive(data, filename: item.name, formatHint: fmt)
            guard !Task.isCancelled, gen == loadGeneration else { return }
            if let inspected {
                content = .archive(QuickLookArchivePreview(
                    summary: inspected.summary,
                    parsedVolume: inspected.volume,
                    totalBytes: item.dataForkLength
                ))
                return
            }
            content = .fallbackInfo(QuickLookFallbackInfo(item: item, wherePath: wherePath, note: nil))
            return
        }
        if category == .diskImage {
            let inspected = await Self.inspectArchive(data, filename: item.name, formatHint: .diskImage)
            guard !Task.isCancelled, gen == loadGeneration else { return }
            if let inspected {
                content = .archive(QuickLookArchivePreview(
                    summary: inspected.summary,
                    parsedVolume: inspected.volume,
                    totalBytes: item.dataForkLength
                ))
                return
            }
            content = .fallbackInfo(QuickLookFallbackInfo(item: item, wherePath: wherePath, note: nil))
            return
        }

        // 3b. HyperCard 1.x / 2.x Stack ('STAK')
        if (category == .hyperCard || HyperCardStackDecoder.looksLikeHyperCardStack(data)),
           let hcPreview = Self.decodeAndUploadHyperCard(data, totalBytes: item.dataForkLength) {
            content = .hyperCard(hcPreview)
            return
        }

        // 3c. MacPaint ('PNTG') 1-bit monochrome bitmap
        if (category == .macPaint || MacPaintDecoder.looksLikeMacPaint(data)),
           let mp = MacPaintDecoder.decode(data),
           let texID = Self.uploadRGBATexture(mp.rgba, width: mp.width, height: mp.height) {
            content = .image(QuickLookImagePreview(
                textureID: texID,
                width: mp.width,
                height: mp.height,
                rgba: mp.rgba,
                formatLabel: mp.hasCustomPatterns ? "MacPaint (v\(mp.version))" : "MacPaint",
                totalBytes: item.dataForkLength
            ))
            return
        }

        // 4. QuickDraw PICT (v1/v2)
        if (category == .pict || MacPICTDecoder.looksLikePICT(data)),
           let decoded = await Self.decodeAndUploadPICTAsync(data, hasFileHeader: nil) {
            let preview = QuickLookPreviewContent.image(QuickLookImagePreview(
                textureID: decoded.texID,
                width: decoded.width,
                height: decoded.height,
                rgba: decoded.rgba,
                formatLabel: decoded.formatLabel,
                totalBytes: item.dataForkLength
            ))
            guard !Task.isCancelled, gen == loadGeneration else {
                Self.releaseResources(of: preview)
                return
            }
            content = preview
            return
        }
        guard !Task.isCancelled, gen == loadGeneration else { return }

        // 5. Standard raster images (PNG, JPEG, GIF, WebP, BMP, TIFF)
        let detectedImgFmt = QuickLookClassifier.detectStandardImageFormat(data)
        if case .rasterImage = category,
           let (rgba, w, h) = await PlatformBridge.decodeImageAsync(data),
           !Task.isCancelled, gen == loadGeneration,
           let texID = Self.uploadRGBATexture(rgba, width: w, height: h) {
            content = .image(QuickLookImagePreview(
                textureID: texID,
                width: w,
                height: h,
                rgba: rgba,
                formatLabel: detectedImgFmt ?? "Image",
                totalBytes: item.dataForkLength
            ))
            return
        }
        guard !Task.isCancelled, gen == loadGeneration else { return }
        if let imgFmt = detectedImgFmt,
           let (rgba, w, h) = await PlatformBridge.decodeImageAsync(data),
           !Task.isCancelled, gen == loadGeneration,
           let texID = Self.uploadRGBATexture(rgba, width: w, height: h) {
            content = .image(QuickLookImagePreview(
                textureID: texID,
                width: w,
                height: h,
                rgba: rgba,
                formatLabel: imgFmt,
                totalBytes: item.dataForkLength
            ))
            return
        }

        guard !Task.isCancelled, gen == loadGeneration else { return }

        // 6. Content-sniffed archive on untyped files
        if category == .binaryFallback,
           let sniffedArchive = await Self.inspectArchive(data, filename: item.name, formatHint: nil),
           !Task.isCancelled, gen == loadGeneration {
            content = .archive(QuickLookArchivePreview(
                summary: sniffedArchive.summary,
                parsedVolume: sniffedArchive.volume,
                totalBytes: item.dataForkLength
            ))
            return
        }

        guard !Task.isCancelled, gen == loadGeneration else { return }

        // 7. Plain Text & SimpleText ('TEXT' + 'styl') — only if explicitly text or passes plain-text heuristic
        let shouldShowText = (category == .plainText || category == .styledText)
            || (!data.isEmpty && QuickLookClassifier.looksLikePlainText(data))

        if shouldShowText {
            let decodedText = Self.decodeText(data, encoding: encoding, isCut: isTruncated)
            var styledDoc: DecodedMacStyledText?
            if item.resourceForkLength > 0,
               let rsrcData = await reader.readResourceFork(item, 1024 * 1024),
               !Task.isCancelled, gen == loadGeneration,
               let parsed = ResourceFork.parse(rsrcData) {
                let stylResources = parsed.filter { $0.type.stringValue == "styl" }
                if let stylRes = stylResources.first(where: { $0.id == 128 }) ?? stylResources.first,
                   let styled = MacStyledTextDecoder.decode(textData: data, stylData: stylRes.data),
                   !styled.runs.isEmpty {
                    styledDoc = styled
                }
            }
            guard !Task.isCancelled, gen == loadGeneration else { return }

            let payload = QuickLookTextPreview(
                rawData: data,
                text: decodedText,
                styledDocument: styledDoc,
                totalBytes: item.dataForkLength,
                isTruncated: isTruncated
            )
            if styledDoc != nil {
                showStyledText = true
                content = .styledText(payload)
            } else {
                content = .plainText(payload)
            }
            return
        }

        // 8. Check if an untyped empty-data-fork file carries a playable 'snd ' resource
        if data.isEmpty && item.resourceForkLength > 0,
           let rsrcData = await reader.readResourceFork(item, 4 * 1024 * 1024),
           !Task.isCancelled, gen == loadGeneration {
            let sndEntries = await Self.inBackground { Self.soundEntries(inResourceFork: rsrcData) }
            guard !Task.isCancelled, gen == loadGeneration else { return }
            if !sndEntries.isEmpty {
                content = .sound(QuickLookSoundPreview(
                    entries: sndEntries,
                    totalBytes: item.resourceForkLength
                ))
                return
            }
        }

        guard !Task.isCancelled, gen == loadGeneration else { return }

        // 9. Classic Mac Fallback Info Card for unknown/binary files
        content = .fallbackInfo(QuickLookFallbackInfo(item: item, wherePath: wherePath, note: nil))
    }

    // MARK: - Synthetic / QA Direct Loaders

    /// Directly populate Quick Look with a MacPaint (`'PNTG'`) document (used by previews & QA hooks).
    func setMacPaint(_ data: Data, fileName: String) {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        soundPlayer.stop()
        releaseActiveResources()

        currentItem = nil
        self.fileName = fileName
        followsSelection = false
        lastFollowedNodeID = nil
        imageFitToWindow = true

        if let mp = MacPaintDecoder.decode(data),
           let texID = Self.uploadRGBATexture(mp.rgba, width: mp.width, height: mp.height) {
            content = .image(QuickLookImagePreview(
                textureID: texID,
                width: mp.width,
                height: mp.height,
                rgba: mp.rgba,
                formatLabel: mp.hasCustomPatterns ? "MacPaint (v\(mp.version))" : "MacPaint",
                totalBytes: Int64(data.count)
            ))
        } else {
            content = .plainText(QuickLookTextPreview(
                rawData: data,
                text: "Could not decode MacPaint document.",
                styledDocument: nil,
                totalBytes: Int64(data.count),
                isTruncated: false
            ))
        }
        isOpen = true
    }

    /// Directly populate Quick Look with a HyperCard (`'STAK'`) stack (used by previews & QA hooks).
    func setHyperCard(_ data: Data, fileName: String) {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        soundPlayer.stop()
        releaseActiveResources()

        currentItem = nil
        self.fileName = fileName
        followsSelection = false
        lastFollowedNodeID = nil
        imageFitToWindow = true
        hyperCardTabIndex = 0
        hyperCardShowPartOverlays = true
        hyperCardSelectedScriptIndex = 0

        if let hcPreview = Self.decodeAndUploadHyperCard(data, totalBytes: Int64(data.count)) {
            content = .hyperCard(hcPreview)
        } else {
            content = .plainText(QuickLookTextPreview(
                rawData: data,
                text: "Could not decode HyperCard stack.",
                styledDocument: nil,
                totalBytes: Int64(data.count),
                isTruncated: false
            ))
        }
        isOpen = true
    }

    /// Navigate to a specific 0-based card index inside the active HyperCard preview.
    func selectHyperCardCard(index: Int) {
        guard case .hyperCard(var hc) = content, !hc.stack.cards.isEmpty else { return }
        let clamped = max(0, min(hc.stack.cards.count - 1, index))
        guard clamped != hc.cardIndex else { return }

        let oldTex = hc.cardTextureID
        let rendered = hc.stack.renderCardRGBA(cardIndex: clamped, includePartOverlays: false)
        let newTex = Self.uploadRGBATexture(rendered.rgba, width: rendered.width, height: rendered.height) ?? ImTextureID_Invalid
        hc.cardIndex = clamped
        hc.cardTextureID = newTex
        hc.cardWidth = rendered.width
        hc.cardHeight = rendered.height
        content = .hyperCard(hc)

        if oldTex != ImTextureID_Invalid {
            DeferredActionQueue.shared.enqueue {
                CImGui_DestroyTexture(oldTex)
            }
        }
    }

    /// Step the active HyperCard preview backward or forward by `delta` cards.
    func stepHyperCardCard(delta: Int) {
        guard case .hyperCard(let hc) = content else { return }
        selectHyperCardCard(index: hc.cardIndex + delta)
    }

    /// Export the active HyperCard card (with composited 1-bit artwork and optional part overlays) to PNG.
    @discardableResult
    func exportHyperCardCardPNG(to url: URL) -> Bool {
        guard case .hyperCard(let hc) = content else { return false }
        let rendered = hc.stack.renderCardRGBA(
            cardIndex: hc.cardIndex,
            includePartOverlays: hyperCardShowPartOverlays
        )
        return PlatformBridge.writePNG(
            rgba: rendered.rgba,
            width: rendered.width,
            height: rendered.height,
            to: url
        )
    }

    /// Directly populate Quick Look with a QuickDraw `PICT` payload (used by QA screenshot hooks).
    func setPICT(_ data: Data, fileName: String) {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        let gen = loadGeneration
        soundPlayer.stop()
        releaseActiveResources()

        currentItem = nil
        self.fileName = fileName
        followsSelection = false
        lastFollowedNodeID = nil
        imageFitToWindow = true

        if let decoded = Self.decodeAndUploadPICT(data, hasFileHeader: nil) {
            content = .image(QuickLookImagePreview(
                textureID: decoded.texID,
                width: decoded.width,
                height: decoded.height,
                rgba: decoded.rgba,
                formatLabel: decoded.formatLabel,
                totalBytes: Int64(data.count)
            ))
            if let embedded = decoded.pict.embeddedImageData,
               PlatformBridge.decodeImage(embedded) == nil {
                loadTask = Task { @MainActor [weak self] in
                    guard let self,
                          let asyncDecoded = await PlatformBridge.decodeImageAsync(embedded),
                          !Task.isCancelled,
                          gen == self.loadGeneration,
                          self.isOpen,
                          let texID = Self.uploadRGBATexture(
                              asyncDecoded.rgba,
                              width: asyncDecoded.width,
                              height: asyncDecoded.height
                          ) else {
                        return
                    }
                    self.releaseActiveResources()
                    let label = decoded.pict.embeddedImageFormat.map {
                        "PICT v\(decoded.pict.version) (QuickTime \($0))"
                    } ?? decoded.formatLabel
                    self.content = .image(QuickLookImagePreview(
                        textureID: texID,
                        width: asyncDecoded.width,
                        height: asyncDecoded.height,
                        rgba: asyncDecoded.rgba,
                        formatLabel: label,
                        totalBytes: Int64(data.count)
                    ))
                }
            }
        } else {
            content = .plainText(QuickLookTextPreview(
                rawData: data,
                text: Self.decodeText(data, encoding: encoding),
                styledDocument: nil,
                totalBytes: Int64(data.count),
                isTruncated: false
            ))
        }
        isOpen = true
    }

    /// Directly populate Quick Look with a SimpleText `TEXT` + `'styl'` pair.
    func setStyledText(textData: Data, stylData: Data, fileName: String) {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        soundPlayer.stop()
        releaseActiveResources()

        currentItem = nil
        self.fileName = fileName
        followsSelection = false
        lastFollowedNodeID = nil
        encoding = 1 // MacRoman

        let text = Self.decodeText(textData, encoding: 1)
        let styled = MacStyledTextDecoder.decode(textData: textData, stylData: stylData)
        showStyledText = (styled != nil)
        let payload = QuickLookTextPreview(
            rawData: textData,
            text: text,
            styledDocument: styled,
            totalBytes: Int64(textData.count),
            isTruncated: false
        )
        content = styled != nil ? .styledText(payload) : .plainText(payload)
        isOpen = true
    }

    /// Directly populate Quick Look with plain text bytes.
    func setPlainText(_ data: Data, fileName: String, encoding: Int32 = 0) {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        soundPlayer.stop()
        releaseActiveResources()

        currentItem = nil
        self.fileName = fileName
        followsSelection = false
        lastFollowedNodeID = nil
        self.encoding = encoding

        let text = Self.decodeText(data, encoding: encoding)
        content = .plainText(QuickLookTextPreview(
            rawData: data,
            text: text,
            styledDocument: nil,
            totalBytes: Int64(data.count),
            isTruncated: false
        ))
        isOpen = true
    }

    // MARK: - Actions & Cleanup

    /// Re-decode text content after the user changes the encoding Combo (`Auto` / `MacRoman` / `UTF-8`).
    func redecodeText() {
        switch content {
        case .plainText(var doc):
            doc.text = Self.decodeText(doc.rawData, encoding: encoding, isCut: doc.isTruncated)
            content = .plainText(doc)
        case .styledText(var doc):
            doc.text = Self.decodeText(doc.rawData, encoding: encoding, isCut: doc.isTruncated)
            content = .styledText(doc)
        default:
            break
        }
    }

    /// Export the currently previewed image (PICT or standard raster) as a PNG file.
    @discardableResult
    func exportImagePNG(to url: URL) -> Bool {
        guard case .image(let img) = content,
              !img.rgba.isEmpty, img.width > 0, img.height > 0 else {
            return false
        }
        return PlatformBridge.writePNG(rgba: img.rgba, width: img.width, height: img.height, to: url)
    }

    /// Close Quick Look cleanly, cancelling any in-flight read, stopping audio, and freeing textures.
    func close() {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        soundPlayer.stop()
        releaseActiveResources()
        isOpen = false
        currentItem = nil
        lastFollowedNodeID = nil
        lastAppliedFitKey = ""
        content = .loading(fileName: "")
    }

    private func releaseActiveResources() {
        Self.releaseResources(of: content)
    }

    /// Free the textures of a preview that is being replaced or was never shown.
    private static func releaseResources(of content: QuickLookPreviewContent) {
        switch content {
        case .image(let img):
            if img.textureID != ImTextureID_Invalid {
                let tex = img.textureID
                DeferredActionQueue.shared.enqueue {
                    CImGui_DestroyTexture(tex)
                }
            }
        case .hyperCard(let hc):
            if hc.cardTextureID != ImTextureID_Invalid {
                let tex = hc.cardTextureID
                DeferredActionQueue.shared.enqueue {
                    CImGui_DestroyTexture(tex)
                }
            }
        case .custom(let custom):
            custom.cleanup()
        default:
            break
        }
    }

    // MARK: - Decoding Helpers

    /// - Parameter isCut: The data is only the start of a file, so its last character may be incomplete.
    static func decodeText(_ data: Data, encoding: Int32, isCut: Bool = false) -> String {
        let utf8Data = isCut ? data.prefix(completeUTF8Length(data)) : data
        let decoded: String
        switch encoding {
        case 1:
            decoded = MacRomanCodec.decode(data)
                ?? "(binary data, \(data.count) bytes)"
        case 2:
            decoded = String(data: utf8Data, encoding: .utf8)
                ?? "(not valid UTF-8, \(data.count) bytes)"
        default:
            decoded = String(data: utf8Data, encoding: .utf8)
                ?? MacRomanCodec.decode(data)
                ?? "(binary data, \(data.count) bytes)"
        }
        return decoded
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// The length of `data` without a UTF-8 sequence that is cut off at its end (RFC 3629, section 3).
    private static func completeUTF8Length(_ data: Data) -> Int {
        for (back, byte) in data.suffix(3).reversed().enumerated() {
            switch byte {
            case 0x80...0xBF: continue  // Continuation byte: its lead byte is further back.
            case 0xC2...0xDF: return back + 1 < 2 ? data.count - back - 1 : data.count
            case 0xE0...0xEF: return back + 1 < 3 ? data.count - back - 1 : data.count
            case 0xF0...0xF4: return data.count - back - 1
            default: return data.count
            }
        }
        return data.count
    }

    static func uploadRGBATexture(_ rgba: [UInt8], width: Int, height: Int) -> ImTextureID? {
        guard width > 0, height > 0, width <= 4096, height <= 4096,
              rgba.count >= width * height * 4 else {
            return nil
        }
        let texID = rgba.withUnsafeBufferPointer { ptr in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(width), Int32(height))
        }
        return texID != ImTextureID_Invalid ? texID : nil
    }

    static func decodeAndUploadPICT(
        _ data: Data,
        hasFileHeader: Bool?
    ) -> (texID: ImTextureID, width: Int, height: Int, rgba: [UInt8], pict: DecodedPICT, formatLabel: String)? {
        guard let pict = MacPICTDecoder.decode(data, hasFileHeader: hasFileHeader) else { return nil }
        var finalRGBA = pict.rgba
        var finalW = pict.width
        var finalH = pict.height
        var formatLabel = pict.isExtendedV2 ? "PICT v2 (Extended)" : "PICT v\(pict.version)"

        if let embedded = pict.embeddedImageData,
           let decoded = PlatformBridge.decodeImage(embedded),
           decoded.width > 0, decoded.height > 0 {
            finalRGBA = decoded.rgba
            finalW = decoded.width
            finalH = decoded.height
            if let fmt = pict.embeddedImageFormat {
                formatLabel = "PICT v\(pict.version) (QuickTime \(fmt))"
            }
        } else if let fmt = pict.embeddedImageFormat {
            formatLabel = "PICT v\(pict.version) (\(fmt))"
        }

        guard let texID = uploadRGBATexture(finalRGBA, width: finalW, height: finalH) else { return nil }
        return (texID, finalW, finalH, finalRGBA, pict, formatLabel)
    }

    static func decodeAndUploadPICTAsync(
        _ data: Data,
        hasFileHeader: Bool?
    ) async -> (texID: ImTextureID, width: Int, height: Int, rgba: [UInt8], pict: DecodedPICT, formatLabel: String)? {
        guard let pict = MacPICTDecoder.decode(data, hasFileHeader: hasFileHeader) else { return nil }
        var finalRGBA = pict.rgba
        var finalW = pict.width
        var finalH = pict.height
        var formatLabel = pict.isExtendedV2 ? "PICT v2 (Extended)" : "PICT v\(pict.version)"

        if let embedded = pict.embeddedImageData,
           let decoded = await PlatformBridge.decodeImageAsync(embedded),
           decoded.width > 0, decoded.height > 0 {
            finalRGBA = decoded.rgba
            finalW = decoded.width
            finalH = decoded.height
            if let fmt = pict.embeddedImageFormat {
                formatLabel = "PICT v\(pict.version) (QuickTime \(fmt))"
            }
        } else if let fmt = pict.embeddedImageFormat {
            formatLabel = "PICT v\(pict.version) (\(fmt))"
        }

        guard let texID = uploadRGBATexture(finalRGBA, width: finalW, height: finalH) else { return nil }
        return (texID, finalW, finalH, finalRGBA, pict, formatLabel)
    }

    static func decodeAndUploadHyperCard(
        _ data: Data,
        totalBytes: Int64
    ) -> QuickLookHyperCardPreview? {
        guard let stack = HyperCardStackDecoder.decode(data) else { return nil }
        let rendered = stack.renderCardRGBA(cardIndex: 0, includePartOverlays: false)
        let texID = uploadRGBATexture(rendered.rgba, width: rendered.width, height: rendered.height) ?? ImTextureID_Invalid
        return QuickLookHyperCardPreview(
            stack: stack,
            cardIndex: 0,
            cardTextureID: texID,
            cardWidth: rendered.width,
            cardHeight: rendered.height,
            scripts: stack.allScripts(),
            totalBytes: totalBytes
        )
    }
}
