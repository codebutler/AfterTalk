// QuickLookModelTests.swift
// ClassicMacArchivesTests

import Foundation
import Testing
import ClassicMacFormats
@testable import ClassicMacArchives

@Suite("Quick Look Classification, Archive Inspection & Selection Stepping")
struct QuickLookModelTests {

    // MARK: - Metadata Classification

    @Test("Classifies folders, PICT, raster images, sounds, text, archives, disk images, and binary fallback")
    func metadataClassification() {
        // Folder
        #expect(QuickLookClassifier.classifyMetadata(name: "Classic Media", isDirectory: true) == .folder)

        // QuickDraw PICT
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Banner",
            isDirectory: false,
            fileType: FourCharCode("PICT"),
            creator: FourCharCode("ttxt")
        ) == .pict)
        #expect(QuickLookClassifier.classifyMetadata(name: "Splash.pct", isDirectory: false) == .pict)
        #expect(QuickLookClassifier.classifyMetadata(name: "Artwork.PICT", isDirectory: false) == .pict)

        // MacPaint ('PNTG')
        #expect(QuickLookClassifier.classifyMetadata(
            name: "MacSketch",
            isDirectory: false,
            fileType: FourCharCode("PNTG"),
            creator: FourCharCode("MPNT")
        ) == .macPaint)
        #expect(QuickLookClassifier.classifyMetadata(name: "Drawing.pntg", isDirectory: false) == .macPaint)
        #expect(QuickLookClassifier.classifyMetadata(name: "OldArt.mac", isDirectory: false) == .macPaint)

        // HyperCard ('STAK')
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Home",
            isDirectory: false,
            fileType: FourCharCode("STAK"),
            creator: FourCharCode("WILD")
        ) == .hyperCard)
        #expect(QuickLookClassifier.classifyMetadata(name: "Addresses.stak", isDirectory: false) == .hyperCard)
        #expect(QuickLookClassifier.classifyMetadata(name: "Demo.hc", isDirectory: false) == .hyperCard)

        // Standard raster images (by HFS type & extension)
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Shot",
            isDirectory: false,
            fileType: FourCharCode("PNGf")
        ) == .rasterImage(format: "PNG"))
        #expect(QuickLookClassifier.classifyMetadata(name: "photo.jpg", isDirectory: false) == .rasterImage(format: "JPEG"))
        #expect(QuickLookClassifier.classifyMetadata(name: "anim.gif", isDirectory: false) == .rasterImage(format: "GIF"))
        #expect(QuickLookClassifier.classifyMetadata(name: "hero.webp", isDirectory: false) == .rasterImage(format: "WebP"))
        #expect(QuickLookClassifier.classifyMetadata(name: "scan.tiff", isDirectory: false) == .rasterImage(format: "TIFF"))
        #expect(QuickLookClassifier.classifyMetadata(name: "bitmap.bmp", isDirectory: false) == .rasterImage(format: "BMP"))

        // Classic Mac audio ('sfil' System 7 Sound & standalone 'snd ')
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Platinum Chime",
            isDirectory: false,
            fileType: FourCharCode("sfil"),
            creator: FourCharCode("movr"),
            resourceForkLength: 4096
        ) == .sound)
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Sosumi",
            isDirectory: false,
            fileType: FourCharCode("snd ")
        ) == .sound)
        #expect(QuickLookClassifier.classifyMetadata(name: "Quack.snd", isDirectory: false) == .sound)
        // Font suitcase 'sfil'/'DMOV' must NOT be misclassified as sound
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Geneva",
            isDirectory: false,
            fileType: FourCharCode("sfil"),
            creator: FourCharCode("DMOV")
        ) == .binaryFallback)

        // Text / SimpleText
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Read Me First",
            isDirectory: false,
            fileType: FourCharCode("TEXT"),
            creator: FourCharCode("ttxt")
        ) == .plainText)
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Hello.applescript",
            isDirectory: false
        ) == .plainText)
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Notes.txt",
            isDirectory: false
        ) == .plainText)

        // Archives (BinHex 'TEXT'/'BnHq' takes precedence over plain TEXT!)
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Archive.hqx",
            isDirectory: false,
            fileType: FourCharCode("TEXT"),
            creator: FourCharCode("BnHq")
        ) == .archive(.binHex))
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Stuff.sit",
            isDirectory: false,
            fileType: FourCharCode("SIT5"),
            creator: FourCharCode("SIT!")
        ) == .archive(.stuffIt))
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Classic Note.bin",
            isDirectory: false
        ) == .archive(.macBinary))
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Bundle.zip",
            isDirectory: false
        ) == .archive(.macZip))

        // Disk images (.dsk, .img, .iso, .toast, .hda, Disk Copy HFS types)
        #expect(QuickLookClassifier.classifyMetadata(name: "System7.dsk", isDirectory: false) == .diskImage)
        #expect(QuickLookClassifier.classifyMetadata(name: "Install.img", isDirectory: false) == .diskImage)
        #expect(QuickLookClassifier.classifyMetadata(name: "MacOS9.iso", isDirectory: false) == .diskImage)
        #expect(QuickLookClassifier.classifyMetadata(name: "CDMaster.toast", isDirectory: false) == .diskImage)
        #expect(QuickLookClassifier.classifyMetadata(name: "BlueSCSI.hda", isDirectory: false) == .diskImage)
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Floppy Image",
            isDirectory: false,
            fileType: FourCharCode("dImg"),
            creator: FourCharCode("dCpy")
        ) == .diskImage)

        // Applications & binary fallback
        #expect(QuickLookClassifier.classifyMetadata(
            name: "SimpleText",
            isDirectory: false,
            fileType: FourCharCode("APPL"),
            creator: FourCharCode("ttxt")
        ) == .binaryFallback)
        #expect(QuickLookClassifier.classifyMetadata(
            name: "Mystery.dat",
            isDirectory: false
        ) == .binaryFallback)
    }

    // MARK: - Content Sniffing & Category Refinement

    @Test("Refines category using image magic, styl resource, plain text heuristics, and binary detection")
    func contentRefinementAndHeuristics() {
        // TEXT + 'styl' upgrades to .styledText
        #expect(QuickLookClassifier.refineCategory(
            initial: .plainText,
            filename: "Read Me",
            dataFork: Data("Hello Mac OS 9".utf8),
            hasStylResource: true
        ) == .styledText)

        // Standard image magic detection
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let jpegHeader = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let gifHeader = Data("GIF89a".utf8)
        let webpHeader = Data("RIFF\u{00}\u{00}\u{00}\u{00}WEBP".utf8)
        #expect(QuickLookClassifier.detectStandardImageFormat(pngHeader) == "PNG")
        #expect(QuickLookClassifier.detectStandardImageFormat(jpegHeader) == "JPEG")
        #expect(QuickLookClassifier.detectStandardImageFormat(gifHeader) == "GIF")
        #expect(QuickLookClassifier.detectStandardImageFormat(webpHeader) == "WebP")

        // Untyped file with PNG bytes refines to rasterImage("PNG")
        #expect(QuickLookClassifier.refineCategory(
            initial: .binaryFallback,
            filename: "untyped",
            dataFork: pngHeader
        ) == .rasterImage(format: "PNG"))

        // Untyped MacPaint & HyperCard content sniffing
        let sampleMacPaint = MacPaintDecoder.encode(bitmap: [UInt8](repeating: 0, count: MacPaintDecoder.uncompressedBitmapLength))
        #expect(QuickLookClassifier.refineCategory(
            initial: .binaryFallback,
            filename: "UntypedSketch",
            dataFork: sampleMacPaint
        ) == .macPaint)

        let sampleStack = HyperCardStackDecoder.buildStack(
            backgrounds: [.init(id: 1, name: "BG", bitmapID: 0, parts: [], sharedContents: [:], script: "")],
            cards: [.init(id: 10, backgroundID: 1, name: "Card 1", bitmapID: 0)]
        )
        #expect(QuickLookClassifier.refineCategory(
            initial: .binaryFallback,
            filename: "UntypedStack",
            dataFork: sampleStack
        ) == .hyperCard)

        // Plain text vs binary heuristic
        #expect(QuickLookClassifier.looksLikePlainText(Data("Hello, Classic Mac!\r\nSecond line.\n".utf8)))
        // The sample of 4,096 bytes ends at each of the three places in a character.
        for start in ["", "a", "ab"] {
            #expect(QuickLookClassifier.looksLikePlainText(Data((start + String(repeating: "\u{65E5}", count: 2_000)).utf8)))
        }
        #expect(!QuickLookClassifier.looksLikePlainText(Data([0x00, 0x01, 0x02, 0x03, 0xFF, 0xFE])))
        #expect(QuickLookClassifier.refineCategory(
            initial: .binaryFallback,
            filename: "README",
            dataFork: Data("Plain untyped text\r".utf8)
        ) == .plainText)
        #expect(QuickLookClassifier.refineCategory(
            initial: .binaryFallback,
            filename: "blob",
            dataFork: Data([0x7F, 0x45, 0x4C, 0x46, 0x00, 0x00, 0x01, 0x02])
        ) == .binaryFallback)

        // Sound without playable 'snd ' falls back to binaryFallback
        #expect(QuickLookClassifier.refineCategory(
            initial: .sound,
            filename: "Empty.sfil",
            dataFork: Data(),
            hasSoundResource: false
        ) == .binaryFallback)
        #expect(QuickLookClassifier.refineCategory(
            initial: .sound,
            filename: "Chime.sfil",
            dataFork: Data(),
            hasSoundResource: true
        ) == .sound)

        // APPL is not probed for text
        #expect(!QuickLookClassifier.shouldProbeDataFork(
            name: "Scrapbook File",
            isDirectory: false,
            fileType: FourCharCode("APPL"),
            dataForkLength: 64
        ))
        #expect(QuickLookClassifier.shouldProbeDataFork(
            name: "Mystery",
            isDirectory: false,
            fileType: nil,
            dataForkLength: 64
        ))
    }

    // MARK: - Archive & Disk Image Summary Inspection

    @Test("Inspects MacBinary III, BinHex 4.0, Mac ZIP, and metadata-only disk image summaries")
    func archiveSummaryInspection() throws {
        let sampleFile = ClassicMacFile(
            filename: "Classic Note",
            fileType: FourCharCode("TEXT"),
            creator: FourCharCode("ttxt"),
            dataFork: Data("Hello MacBinary & BinHex!".utf8),
            resourceFork: Data([0x01, 0x02, 0x03, 0x04])
        )

        // MacBinary III
        let binData = MacBinary.encode(sampleFile, version: .v3)
        let binInspect = try #require(QuickLookClassifier.inspectArchiveSummary(
            data: binData,
            filename: "Classic Note.bin",
            formatHint: .macBinary
        ))
        #expect(binInspect.summary.format == .macBinary)
        #expect(binInspect.summary.formatLabel == "MacBinary III")
        #expect(binInspect.summary.itemCount == 1)
        #expect(binInspect.summary.topLevelEntries.first?.name == "Classic Note")
        #expect(binInspect.summary.detailSubtitle?.contains("TEXT") == true)
        #expect(!binInspect.summary.canOpenInBrowser)

        // BinHex 4.0
        let hqxData = BinHex4.encode(sampleFile)
        let hqxInspect = try #require(QuickLookClassifier.inspectArchiveSummary(
            data: hqxData,
            filename: "Classic Note.hqx",
            formatHint: .binHex
        ))
        #expect(hqxInspect.summary.format == .binHex)
        #expect(hqxInspect.summary.formatLabel == "BinHex 4.0 Archive")
        #expect(hqxInspect.summary.itemCount == 1)
        #expect(hqxInspect.summary.topLevelEntries.first?.name == "Classic Note")

        // Mac ZIP archive with folder + file entries
        let zipData = try MacZipArchive.encode([
            MacZipEntry(pathComponents: ["Docs"], isDirectory: true),
            MacZipEntry(pathComponents: ["Docs", "Guide.txt"], dataFork: Data("Guide".utf8)),
            MacZipEntry(pathComponents: ["ReadMe.txt"], dataFork: Data("Hello ZIP".utf8)),
        ])
        let zipInspect = try #require(QuickLookClassifier.inspectArchiveSummary(
            data: zipData,
            filename: "Bundle.zip",
            formatHint: .macZip
        ))
        #expect(zipInspect.summary.format == .macZip)
        #expect(zipInspect.summary.formatLabel == "Mac ZIP Archive")
        #expect(zipInspect.summary.itemCount == 3)
        #expect(zipInspect.summary.topLevelEntries.map(\.name) == ["Docs", "ReadMe.txt"])
        #expect(zipInspect.summary.topLevelEntries.first?.isDirectory == true)

        // Non-HFS ISO image fallback summary
        let isoInspect = try #require(QuickLookClassifier.inspectArchiveSummary(
            data: Data(repeating: 0, count: 2048),
            filename: "MacOS9.iso",
            formatHint: .diskImage
        ))
        #expect(isoInspect.summary.format == .diskImage)
        #expect(isoInspect.summary.formatLabel == "ISO 9660 Disc Image")
        #expect(isoInspect.volume == nil)

        // Metadata-only fallback for oversized disk image still advertises Open in Browser
        let bigMeta = QuickLookClassifier.metadataOnlyArchiveSummary(
            filename: "HardDrive.hda",
            format: .diskImage,
            fileSize: 100 * 1024 * 1024
        )
        #expect(bigMeta.isPartialMetadataOnly)
        #expect(bigMeta.canOpenInBrowser)
        #expect(bigMeta.formatLabel == "Hard Disk Image (.hda)")
    }

    // MARK: - Selection Stepping (Clamp & Wrap)

    @Test("Steps selection index cleanly in both clamp and wrap modes")
    func selectionSteppingClampAndWrap() {
        // Empty collection
        #expect(QuickLookSelectionStepper.steppedIndex(current: nil, count: 0, delta: 1, mode: .clamp) == nil)
        #expect(QuickLookSelectionStepper.steppedIndex(current: 0, count: 0, delta: -1, mode: .wrap) == nil)

        // No current selection defaults to first (forward) or last (backward)
        #expect(QuickLookSelectionStepper.steppedIndex(current: nil, count: 5, delta: 1, mode: .clamp) == 0)
        #expect(QuickLookSelectionStepper.steppedIndex(current: nil, count: 5, delta: -1, mode: .clamp) == 4)

        // Clamp mode stays within [0, count - 1]
        #expect(QuickLookSelectionStepper.steppedIndex(current: 0, count: 4, delta: -1, mode: .clamp) == 0)
        #expect(QuickLookSelectionStepper.steppedIndex(current: 1, count: 4, delta: 1, mode: .clamp) == 2)
        #expect(QuickLookSelectionStepper.steppedIndex(current: 3, count: 4, delta: 1, mode: .clamp) == 3)

        // A step of any size is fine
        #expect(QuickLookSelectionStepper.steppedIndex(current: 2, count: 4, delta: .max, mode: .clamp) == 3)
        #expect(QuickLookSelectionStepper.steppedIndex(current: 2, count: 4, delta: .min, mode: .clamp) == 0)
        #expect(QuickLookSelectionStepper.steppedIndex(current: 2, count: 4, delta: 41, mode: .wrap) == 3)

        // Wrap mode cycles across both ends
        #expect(QuickLookSelectionStepper.steppedIndex(current: 0, count: 4, delta: -1, mode: .wrap) == 3)
        #expect(QuickLookSelectionStepper.steppedIndex(current: 3, count: 4, delta: 1, mode: .wrap) == 0)
        #expect(QuickLookSelectionStepper.steppedIndex(current: 1, count: 4, delta: -3, mode: .wrap) == 2)
        #expect(QuickLookSelectionStepper.steppedIndex(current: 0, count: 1, delta: 1, mode: .wrap) == 0)
    }

    @Test("Computes stepped nodeIDs and header position metadata accurately")
    func steppedItemIDAndPosition() {
        let ids: [UInt32] = [10, 20, 30, 40]

        let next = QuickLookSelectionStepper.steppedItemID(
            orderedIDs: ids,
            selectedIDs: [20],
            delta: 1,
            mode: .clamp
        )
        #expect(next?.id == 30)
        #expect(next?.index == 2)

        let wrappedPrev = QuickLookSelectionStepper.steppedItemID(
            orderedIDs: ids,
            selectedIDs: [10],
            delta: -1,
            mode: .wrap
        )
        #expect(wrappedPrev?.id == 40)
        #expect(wrappedPrev?.index == 3)

        // Position at first item (clamp)
        let posFirst = QuickLookSelectionStepper.position(orderedIDs: ids, currentID: 10, mode: .clamp)
        #expect(posFirst == QuickLookPosition(index: 0, count: 4, canStepPrevious: false, canStepNext: true))
        #expect(posFirst?.displayLabel == "1 of 4")

        // Position at middle item (clamp)
        let posMid = QuickLookSelectionStepper.position(orderedIDs: ids, currentID: 30, mode: .clamp)
        #expect(posMid == QuickLookPosition(index: 2, count: 4, canStepPrevious: true, canStepNext: true))
        #expect(posMid?.displayLabel == "3 of 4")

        // Position at last item (clamp vs wrap)
        let posLastClamp = QuickLookSelectionStepper.position(orderedIDs: ids, currentID: 40, mode: .clamp)
        #expect(posLastClamp == QuickLookPosition(index: 3, count: 4, canStepPrevious: true, canStepNext: false))

        let posLastWrap = QuickLookSelectionStepper.position(orderedIDs: ids, currentID: 40, mode: .wrap)
        #expect(posLastWrap == QuickLookPosition(index: 3, count: 4, canStepPrevious: true, canStepNext: true))

        // Single-item list cannot step even in wrap mode
        let posSingle = QuickLookSelectionStepper.position(orderedIDs: [99 as UInt32], currentID: 99, mode: .wrap)
        #expect(posSingle == QuickLookPosition(index: 0, count: 1, canStepPrevious: false, canStepNext: false))
    }
}
