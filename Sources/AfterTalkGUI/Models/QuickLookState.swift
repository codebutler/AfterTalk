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
import ClassicMacFormats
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

/// A HyperCard stack in Quick Look, with the card that is shown.
///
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

/// A preview that draws itself in the Quick Look window.
///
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

/// Offers previews for more kinds of files than Quick Look knows itself.
///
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

/// Reads the forks of files for Quick Look, from a server or a disk image.
///
/// Async fork-reading abstraction allowing `QuickLookController` to operate identically
/// over AFP volumes (`BrowserSession`) and in-memory HFS disk images (`DiskImageSession`).
struct QuickLookForkReader {
    let readDataFork: @MainActor (AFPFileInfo, Int) async -> Data?
    let readResourceFork: @MainActor (AFPFileInfo, Int) async -> Data?
}

// MARK: - Shared Quick Look Controller

/// What one Quick Look window shows.
///
/// Manages Quick Look visibility, live selection-following, async cancellation, GPU image
/// texture lifetime, and `'snd '` audio playback for one Finder or Disk Image window.
@MainActor
final class QuickLookController {
    @State var isOpen: Bool = false
    @State var encoding: Int32 = 0 // 0 = Auto, 1 = MacRoman, 2 = UTF-8
    @State var imageFitToWindow: Bool = true
    @State var showStyledText: Bool = true
    let textState = SelectableTextState()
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
    /// The size that fits what was shown last.
    var fittedSize = ImVec2(420, 140)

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
                    ? await reader.readResourceFork(item, ResourceFork.maxForkSize)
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
        let task = Task.detached(priority: .userInitiated, operation: work)
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private nonisolated static func inspectArchive(
        _ data: Data, resourceFork: Data? = nil, filename: String, formatHint: ClassicMacArchiveFormat?
    ) async -> (summary: QuickLookArchiveSummary, volume: HFSVolume?)? {
        await inBackground {
            QuickLookClassifier.inspectArchiveSummary(
                data: data, resourceFork: resourceFork, filename: filename, formatHint: formatHint
            )
        }
    }

    /// The playable `snd ` resources of a resource fork, by ID.
    private nonisolated static func soundEntries(inResourceFork fork: Data) -> [QuickLookSoundEntry] {
        MacSoundDecoder.decodeAll(inResourceFork: fork).map { sound in
            let name = sound.name.flatMap { $0.isEmpty ? nil : $0 } ?? "Sound #\(sound.id)"
            return soundEntry(id: sound.id, name: name, decoded: sound.decoded)
        }
    }

    private nonisolated static func soundEntry(id: Int16, name: String, decoded: DecodedMacSound) -> QuickLookSoundEntry {
        QuickLookSoundEntry(id: id, name: name, decoded: decoded, peaks: decoded.waveformPeaks(bucketCount: 160))
    }

    /// Reads a file and shows its preview, unless another file was chosen in the meantime.
    ///
    /// The kind that the name and type promise is tried first, then what the contents look like.
    private func decodeAndPopulate(
        item: AFPFileInfo,
        category: QuickLookPreviewCategory,
        wherePath: String,
        reader: QuickLookForkReader,
        fullFile: Bool,
        generation gen: UInt64
    ) async {
        func fallback(_ note: String? = nil) -> QuickLookPreviewContent {
            .fallbackInfo(QuickLookFallbackInfo(item: item, wherePath: wherePath, note: note))
        }

        if category == .sound {
            let sound = await soundPreview(of: item, reader: reader, generation: gen)
            guard isCurrent(gen) else { return }
            content = sound ?? fallback()
            return
        }

        var data = Data()
        if item.dataForkLength > 0 {
            let read = await reader.readDataFork(item, Self.readLimit(for: category, fullFile: fullFile))
            guard isCurrent(gen) else { return }
            guard let read else {
                content = fallback("Could not read file contents.")
                return
            }
            data = read
        }
        guard isCurrent(gen) else { return }

        if let format = Self.archiveFormat(of: category) {
            let archive = await archivePreview(of: item, data: data, format: format, reader: reader, generation: gen)
            guard isCurrent(gen) else { return }
            content = archive ?? fallback()
            return
        }

        let picture = await Self.picturePreview(of: item, data: data, category: category)
        guard isCurrent(gen) else {
            if let picture { Self.releaseResources(of: picture) }
            return
        }
        if let picture {
            content = picture
            return
        }

        if category == .binaryFallback {
            let archive = await archivePreview(of: item, data: data, format: nil, reader: reader, generation: gen)
            guard isCurrent(gen) else { return }
            if let archive {
                content = archive
                return
            }
        }

        if category == .plainText || category == .styledText
            || (!data.isEmpty && QuickLookClassifier.looksLikePlainText(data)) {
            let styled = await styledText(of: item, data: data, reader: reader, generation: gen)
            guard isCurrent(gen) else { return }
            showText(data, styled: styled, of: item)
            return
        }

        // A file without a data fork and of unknown type can still hold a sound.
        if data.isEmpty && item.resourceForkLength > 0 {
            let entries = await soundEntriesInResourceFork(of: item, reader: reader, generation: gen)
            guard isCurrent(gen) else { return }
            if !entries.isEmpty {
                content = .sound(QuickLookSoundPreview(entries: entries, totalBytes: item.resourceForkLength))
                return
            }
        }

        content = fallback(
            Self.isRasterImage(data, category: category)
                ? "This picture can't be shown. It is damaged, too large or of an unknown kind." : nil
        )
    }

    /// Whether the file that `generation` was started for is still the one to show.
    private func isCurrent(_ generation: UInt64) -> Bool {
        !Task.isCancelled && generation == loadGeneration
    }

    /// How much of a data fork is read for a preview.
    private static func readLimit(for category: QuickLookPreviewCategory, fullFile: Bool) -> Int {
        if fullFile { return 16 * 1024 * 1024 }
        switch category {
        case .pict, .macPaint, .rasterImage: return 8 * 1024 * 1024
        case .hyperCard, .archive, .diskImage: return 16 * 1024 * 1024
        default: return 256 * 1024
        }
    }

    /// The sounds of a System 7 sound file, or of a file that holds one sound in its data fork.
    private func soundPreview(
        of item: AFPFileInfo, reader: QuickLookForkReader, generation gen: UInt64
    ) async -> QuickLookPreviewContent? {
        var entries: [QuickLookSoundEntry] = []
        if item.resourceForkLength > 0 {
            entries = await soundEntriesInResourceFork(of: item, reader: reader, generation: gen)
        }
        if entries.isEmpty, item.dataForkLength > 0,
           let data = await reader.readDataFork(item, 4 * 1024 * 1024), isCurrent(gen) {
            let name = item.name
            entries = await Self.inBackground {
                MacSoundDecoder.decode(data).map { [Self.soundEntry(id: 128, name: name, decoded: $0)] } ?? []
            }
        }
        if entries.isEmpty { return nil }
        return .sound(QuickLookSoundPreview(entries: entries, totalBytes: item.totalForkLength))
    }

    private func soundEntriesInResourceFork(
        of item: AFPFileInfo, reader: QuickLookForkReader, generation gen: UInt64
    ) async -> [QuickLookSoundEntry] {
        guard let fork = await reader.readResourceFork(item, ResourceFork.maxForkSize), isCurrent(gen) else { return [] }
        return await Self.inBackground { Self.soundEntries(inResourceFork: fork) }
    }

    private static func archiveFormat(of category: QuickLookPreviewCategory) -> ClassicMacArchiveFormat? {
        switch category {
        case .archive(let format): format
        case .diskImage: .diskImage
        default: nil
        }
    }

    /// The contents of an archive or disk image, or nil if the file is neither. Without a `format`, the data tells.
    private func archivePreview(
        of item: AFPFileInfo, data: Data, format: ClassicMacArchiveFormat?, reader: QuickLookForkReader, generation gen: UInt64
    ) async -> QuickLookPreviewContent? {
        var resourceFork: Data?
        if format == .diskImage, item.resourceForkLength > 0 {
            // The chunk map of a Disk Copy 6 (NDIF) image is there.
            resourceFork = await reader.readResourceFork(item, ResourceFork.maxForkSize)
            guard isCurrent(gen) else { return nil }
        }
        guard let inspected = await Self.inspectArchive(
            data, resourceFork: resourceFork, filename: item.name, formatHint: format
        ) else { return nil }
        return .archive(QuickLookArchivePreview(
            summary: inspected.summary,
            parsedVolume: inspected.volume,
            totalBytes: item.dataForkLength
        ))
    }

    /// A HyperCard stack, MacPaint picture, QuickDraw picture or a modern picture such as PNG, or nil if it is none.
    private static func picturePreview(
        of item: AFPFileInfo, data: Data, category: QuickLookPreviewCategory
    ) async -> QuickLookPreviewContent? {
        func image(_ texture: ImTextureID, _ width: Int, _ height: Int, _ rgba: [UInt8], _ label: String) -> QuickLookPreviewContent {
            .image(QuickLookImagePreview(
                textureID: texture, width: width, height: height, rgba: rgba, formatLabel: label,
                totalBytes: item.dataForkLength
            ))
        }

        if category == .hyperCard || HyperCardStackDecoder.looksLikeHyperCardStack(data),
           let stack = decodeAndUploadHyperCard(data, totalBytes: item.dataForkLength) {
            return .hyperCard(stack)
        }
        if category == .macPaint || MacPaintDecoder.looksLikeMacPaint(data),
           let paint = MacPaintDecoder.decode(data),
           let texture = uploadRGBATexture(paint.rgba, width: paint.width, height: paint.height) {
            return image(
                texture, paint.width, paint.height, paint.rgba,
                paint.hasCustomPatterns ? "MacPaint (v\(paint.version))" : "MacPaint"
            )
        }
        if category == .pict || MacPICTDecoder.looksLikePICT(data),
           let pict = await decodeAndUploadPICTAsync(data, hasFileHeader: nil) {
            return image(pict.texID, pict.width, pict.height, pict.rgba, pict.formatLabel)
        }
        if isRasterImage(data, category: category),
           let (rgba, width, height) = await PlatformBridge.decodeImageAsync(data),
           let texture = uploadRGBATexture(rgba, width: width, height: height) {
            return image(texture, width, height, rgba, QuickLookClassifier.detectStandardImageFormat(data) ?? "Image")
        }
        return nil
    }

    private static func isRasterImage(_ data: Data, category: QuickLookPreviewCategory) -> Bool {
        if case .rasterImage = category { return true }
        return QuickLookClassifier.detectStandardImageFormat(data) != nil
    }

    /// The fonts and styles of a SimpleText document, from its `styl` resource (128, or the first one).
    private func styledText(
        of item: AFPFileInfo, data: Data, reader: QuickLookForkReader, generation gen: UInt64
    ) async -> DecodedMacStyledText? {
        guard item.resourceForkLength > 0,
              let fork = await reader.readResourceFork(item, 1024 * 1024), isCurrent(gen),
              let resources = ResourceFork.parse(fork)?.filter({ $0.type.stringValue == "styl" }),
              let style = resources.first(where: { $0.id == 128 }) ?? resources.first,
              let styled = MacStyledTextDecoder.decode(textData: data, stylData: style.data),
              !styled.runs.isEmpty
        else { return nil }
        return styled
    }

    private func showText(_ data: Data, styled: DecodedMacStyledText?, of item: AFPFileInfo) {
        let isTruncated = Int64(data.count) < item.dataForkLength
        let preview = QuickLookTextPreview(
            rawData: data,
            text: Self.decodeText(data, encoding: encoding, isCut: isTruncated),
            styledDocument: styled,
            totalBytes: item.dataForkLength,
            isTruncated: isTruncated
        )
        if styled != nil {
            showStyledText = true
            content = .styledText(preview)
        } else {
            content = .plainText(preview)
        }
    }

    // MARK: - Synthetic / QA Direct Loaders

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

        if let decoded = MacPICTDecoder.decode(data).flatMap(Self.uploadPICT) {
            content = .image(QuickLookImagePreview(
                textureID: decoded.texID,
                width: decoded.width,
                height: decoded.height,
                rgba: decoded.rgba,
                formatLabel: decoded.formatLabel,
                totalBytes: Int64(data.count)
            ))
            if !decoded.pict.embeddedImages.isEmpty, decoded.pict.embeddedImageData == nil {
                loadTask = Task { @MainActor [weak self] in
                    guard let drawn = await PICTImages.draw(in: data, decoded: decoded.pict), let self,
                          !Task.isCancelled, gen == self.loadGeneration, self.isOpen,
                          let drawnTexture = Self.uploadRGBATexture(drawn.rgba, width: drawn.width, height: drawn.height)
                    else { return }
                    self.releaseActiveResources()
                    self.content = .image(QuickLookImagePreview(
                        textureID: drawnTexture,
                        width: drawn.width,
                        height: drawn.height,
                        rgba: drawn.rgba,
                        formatLabel: decoded.formatLabel,
                        totalBytes: Int64(data.count)
                    ))
                }
            } else if let embedded = decoded.pict.embeddedImageData,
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
        textState.clear()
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

    /// Makes a texture of a picture. One that is too large for a texture is made smaller.
    static func uploadRGBATexture(_ rgba: [UInt8], width: Int, height: Int) -> ImTextureID? {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return nil }
        let fitting = PreviewImageSize.fitTexture(rgba, width: width, height: height)
        let texID = fitting.rgba.withUnsafeBufferPointer { ptr in
            CImGui_CreateTextureRGBA(ptr.baseAddress, Int32(fitting.width), Int32(fitting.height))
        }
        return texID != ImTextureID_Invalid ? texID : nil
    }

    static func uploadPICT(_ pict: DecodedPICT)
        -> (texID: ImTextureID, width: Int, height: Int, rgba: [UInt8], pict: DecodedPICT, formatLabel: String)? {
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
        // A picture from someone else can be made to take seconds, so not on the main actor.
        let decoding = Task.detached(priority: .userInitiated) { MacPICTDecoder.decode(data, hasFileHeader: hasFileHeader) }
        guard var pict = await decoding.value else { return nil }
        if let drawn = await PICTImages.draw(in: data, decoded: pict) { pict = drawn }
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
